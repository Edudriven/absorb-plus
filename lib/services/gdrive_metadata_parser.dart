import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Metadata extracted from an audio file (.m4b, .m4a, .mp3, etc.).
class GDriveAudioMetadata {
  final double duration;
  final String? title;
  final String? album;
  final String? author;
  final String? narrator;
  final String? description;
  final String? publishedYear;
  final String? publisher;
  final String? series;
  final String? seriesPart;
  final List<String> genres;
  final String? asin;
  final List<Map<String, dynamic>> chapters;
  final Uint8List? coverBytes;
  final String? coverMimeType;
  final bool hasCover;
  final int? trackNumber;
  final int? discNumber;

  const GDriveAudioMetadata({
    this.duration = 0.0,
    this.title,
    this.album,
    this.author,
    this.narrator,
    this.description,
    this.publishedYear,
    this.publisher,
    this.series,
    this.seriesPart,
    this.genres = const [],
    this.asin,
    this.chapters = const [],
    this.coverBytes,
    this.coverMimeType,
    this.hasCover = false,
    this.trackNumber,
    this.discNumber,
  });
}

/// High-performance metadata and chapter parser for Google Drive audio files.
///
/// Uses HTTP Range requests to extract MP4 (M4B/M4A) and ID3v2 (MP3) metadata,
/// embedded chapters, and cover art by downloading only the container headers
/// (~10KB-1MB), without downloading the multi-gigabyte audio stream.
class GDriveMetadataParser {
  GDriveMetadataParser._();

  /// Parse metadata, chapters, and duration from an audio file URL.
  static Future<GDriveAudioMetadata?> parseMetadata({
    required String fileUrl,
    http.Client? client,
    bool extractCoverBytes = false,
  }) async {
    final httpClient = client ?? http.Client();
    final ownsClient = client == null;

    try {
      // 1. Fetch first 1024 bytes to inspect container format
      final fetchRes = await _fetchRangeWithLength(httpClient, fileUrl, 0, 1024);
      if (fetchRes == null || fetchRes.bytes.length < 8) return null;
      final head = fetchRes.bytes;
      final totalFileSize = fetchRes.totalLength;

      // Check for MP4 container (ftyp / moov)
      if (_isMp4(head)) {
        return await _parseMp4(
          httpClient,
          fileUrl,
          head,
          totalFileSize: totalFileSize,
          extractCoverBytes: extractCoverBytes,
        );
      }

      // Check for ID3v2 container (MP3)
      if (head.length >= 10 &&
          head[0] == 0x49 &&
          head[1] == 0x44 &&
          head[2] == 0x33) {
        return await _parseId3(
          httpClient,
          fileUrl,
          head,
          extractCoverBytes: extractCoverBytes,
        );
      }

      // Check for raw MPEG audio stream (MP3 without ID3v2 header)
      if (head.length >= 4 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) {
        final dur = _parseMpegAudioDuration(head, totalFileSize, 0);
        return GDriveAudioMetadata(
          title: null,
          album: null,
          author: null,
          duration: dur,
          chapters: const [],
        );
      }
    } catch (e) {
      debugPrint('[GDriveMetadataParser] Error parsing metadata for $fileUrl: $e');
    } finally {
      if (ownsClient) httpClient.close();
    }
    return null;
  }

  /// Extracts embedded cover art bytes from an audio file.
  static Future<Uint8List?> extractCover({
    required String fileUrl,
    http.Client? client,
  }) async {
    final meta = await parseMetadata(
      fileUrl: fileUrl,
      client: client,
      extractCoverBytes: true,
    );
    return meta?.coverBytes;
  }

  // ─── MP4 / M4B Parsing ─────────────────────────────────────────────

  static bool _isMp4(Uint8List head) {
    if (head.length < 8) return false;
    final tag = _readTag(head, 4);
    return tag == 'ftyp' || tag == 'moov' || tag == 'mdat';
  }

  static Future<GDriveAudioMetadata?> _parseMp4(
    http.Client client,
    String fileUrl,
    Uint8List head, {
    int totalFileSize = 0,
    bool extractCoverBytes = false,
  }) async {
    int? moovOffset;
    int? moovSize;

    // Scan top-level boxes in the first 1KB
    var p = 0;
    while (p <= head.length - 8) {
      final size = _readUint32(head, p);
      final tag = _readTag(head, p + 4);
      int boxSize = size;
      if (size == 1 && p + 16 <= head.length) {
        boxSize = _readUint64(head, p + 8);
      } else if (size == 0) {
        boxSize = head.length - p;
      }

      if (tag == 'moov') {
        moovOffset = p;
        moovSize = boxSize;
        break;
      } else if (tag == 'mdat') {
        // moov is located after mdat
        moovOffset = p + boxSize;
        break;
      }
      p += boxSize;
    }

    moovOffset ??= 32;

    // Fetch moov header (mvhd + first trak header or front udta)
    Uint8List? moovHead = await _fetchRange(
      client,
      fileUrl,
      moovOffset,
      moovOffset + 65536,
    );
    if ((moovHead == null || moovHead.length < 16) && totalFileSize > 65536) {
      final tailOffset = max(0, totalFileSize - 131072);
      moovHead = await _fetchRange(
        client,
        fileUrl,
        tailOffset,
        totalFileSize,
      );
      if (moovHead != null) {
        final moovIdx = _findSubatom(moovHead, 'moov');
        if (moovIdx != -1) {
          moovOffset = tailOffset + moovIdx;
          moovHead = Uint8List.sublistView(moovHead, moovIdx);
        }
      }
    }
    if (moovHead == null || moovHead.length < 16) return null;

    var moovData = moovHead;
    if (_readTag(moovHead, 4) == 'moov') {
      moovSize = _readUint32(moovHead, 0);
      moovOffset += 8;
      moovData = Uint8List.sublistView(moovHead, 8);
    }

    // Extract duration from mvhd
    double duration = 0.0;
    final mvhdIdx = _findSubatom(moovData, 'mvhd');
    if (mvhdIdx != -1) {
      final ver = moovData[mvhdIdx + 8];
      if (ver == 0 && mvhdIdx + 28 <= moovData.length) {
        final timescale = _readUint32(moovData, mvhdIdx + 20);
        final dur = _readUint32(moovData, mvhdIdx + 24);
        if (timescale > 0) duration = dur / timescale;
      } else if (ver == 1 && mvhdIdx + 40 <= moovData.length) {
        final timescale = _readUint32(moovData, mvhdIdx + 28);
        final dur = _readUint64(moovData, mvhdIdx + 32);
        if (timescale > 0) duration = dur / timescale;
      }
    }

    // Parse udta tags if already present in moovData
    final metaMap = _parseUdta(moovData, extractCoverBytes: extractCoverBytes);
    var chapters = await _parseMp4Chapters(client, fileUrl, moovData, duration);

    // Find audio trak to compute tail offset (skipping large sample tables)
    final audioTrakIdx = _findSubatom(moovData, 'trak');
    if (audioTrakIdx != -1) {
      var audioTrakSize = _readUint32(moovData, audioTrakIdx);
      if (audioTrakSize == 1 && audioTrakIdx + 16 <= moovData.length) {
        audioTrakSize = _readUint64(moovData, audioTrakIdx + 8);
      }
      final tailStart = moovOffset + audioTrakIdx + audioTrakSize;
      final totalMoovSize = moovSize ?? (audioTrakSize + 2 * 1024 * 1024);
      final tailLen = max(0, (moovOffset + totalMoovSize) - tailStart);
      final fetchLen = min(max(tailLen, 256 * 1024), 8 * 1024 * 1024);

      if (tailLen > 0) {
        final tailData = await _fetchRange(
          client,
          fileUrl,
          tailStart,
          tailStart + fetchLen,
        );
        if (tailData != null && tailData.isNotEmpty) {
          final tailMeta =
              _parseUdta(tailData, extractCoverBytes: extractCoverBytes);
          tailMeta.forEach((key, value) {
            metaMap[key] = value;
          });
          if (chapters.isEmpty) {
            chapters = await _parseMp4Chapters(
              client,
              fileUrl,
              tailData,
              duration,
            );
          }
        }
      }
    }

    return GDriveAudioMetadata(
      duration: duration,
      title: metaMap['title'] as String?,
      album: metaMap['album'] as String?,
      author: metaMap['author'] as String?,
      narrator: metaMap['narrator'] as String?,
      description: metaMap['description'] as String?,
      publishedYear: metaMap['year'] as String?,
      publisher: metaMap['publisher'] as String?,
      series: metaMap['series'] as String?,
      seriesPart: metaMap['seriesPart'] as String?,
      genres: (metaMap['genres'] as List<dynamic>?)?.cast<String>() ?? const [],
      asin: metaMap['asin'] as String?,
      chapters: chapters,
      coverBytes: metaMap['coverBytes'] as Uint8List?,
      coverMimeType: metaMap['coverMimeType'] as String?,
      hasCover: metaMap['hasCover'] as bool? ?? false,
      trackNumber: metaMap['trackNumber'] as int?,
      discNumber: metaMap['discNumber'] as int?,
    );
  }

  static String _cleanTitle(String raw) {
    if (raw.isEmpty) return raw;
    var title = raw.replaceAll('\uFEFF', '').replaceAll('\x00', '').trim();
    // Replace modifier letter colon (꞉ \uA789), fullwidth colon (\uFF1A), etc. with standard colon
    title = title.replaceAll('\uA789', ':').replaceAll('\uFF1A', ':');
    // Strip trailing bracketed tags like [Headphones], [Dolby Atmos], [Spatial Audio], [Stereo], etc.
    title = title.replaceAll(
      RegExp(r'\s*\[(Headphones|Dolby\s*Atmos|Spatial\s*Audio|Stereo|Lossless|Exclusive|Full-Cast)\]',
          caseSensitive: false),
      '',
    );
    // Strip leading track numbers like "01 - " or "01 " if followed by title words
    title = title.replaceAll(RegExp(r'^\d{1,3}\s*[-–—.]\s*'), '');
    return title.trim();
  }

  static String _cleanDescription(String raw) {
    if (raw.isEmpty) return raw;
    var text = raw;

    // 1. Replace literal "\r\n" or "\n" strings (backslash followed by n or r)
    text = text
        .replaceAll(r'\r\n', '\n')
        .replaceAll(r'\n', '\n')
        .replaceAll(r'\r', '\n');

    // 2. Unescape common HTML entities
    text = text
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ');

    // 3. Replace <br>, <p> with newlines, strip other HTML tags
    text = text.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    text = text.replaceAll(RegExp(r'</?p\s*>', caseSensitive: false), '\n');
    text = text.replaceAll(RegExp(r'<[^>]+>'), '');

    // 4. Collapse excessive blank lines (more than 2 -> 2)
    text = text.replaceAll(RegExp(r'\n\s*\n\s*\n+'), '\n\n');

    return text.trim();
  }

  static Map<String, dynamic> _parseUdta(
    Uint8List data, {
    bool extractCoverBytes = false,
  }) {
    final result = <String, dynamic>{};

    // Collect all ilst atoms
    final ilsts = <({int start, int size})>[];
    var searchIdx = 0;
    while (searchIdx <= data.length - 8) {
      final ilstIdx = _findSubatom(data, 'ilst', start: searchIdx);
      if (ilstIdx == -1) break;

      final ilstSize = _readUint32(data, ilstIdx);
      if (ilstSize > 8) {
        ilsts.add((start: ilstIdx, size: ilstSize));
      }
      searchIdx = ilstIdx + 8;
    }

    // Sort ilst atoms ascending by size so the main moov.udta.ilst runs last and wins
    ilsts.sort((a, b) => a.size.compareTo(b.size));

    for (final ilst in ilsts) {
      final ilstEnd = min(data.length, ilst.start + ilst.size);
      var p = ilst.start + 8;
      while (p <= ilstEnd - 8 && p <= data.length - 8) {
        final tagSize = _readUint32(data, p);
        if (tagSize <= 8 || p + tagSize > ilstEnd) break;
        final tag = _readTag(data, p + 4);

        if (tag == '----') {
          // Custom iTunes metadata box: mean / name / data
          final nameIdx =
              _findSubatom(data, 'name', start: p + 8, end: p + tagSize);
          final dataIdx =
              _findSubatom(data, 'data', start: p + 8, end: p + tagSize);
          if (nameIdx != -1 && dataIdx != -1) {
            final nSize = _readUint32(data, nameIdx);
            final dSize = _readUint32(data, dataIdx);
            if (nSize > 12 && dSize > 16 && dataIdx + dSize <= data.length) {
              final keyName = utf8
                  .decode(data.sublist(nameIdx + 12, nameIdx + nSize),
                      allowMalformed: true)
                  .trim();
              final val = utf8
                  .decode(data.sublist(dataIdx + 16, dataIdx + dSize),
                      allowMalformed: true)
                  .trim();
              final keyUpper = keyName.toUpperCase();
              if ((keyUpper == 'SERIES' ||
                      keyUpper == 'SERIES_NAME' ||
                      keyUpper == 'SERIES-NAME') &&
                  val.isNotEmpty) {
                result['series'] = val;
              } else if ((keyUpper == 'PART' ||
                      keyUpper == 'SERIES-PART' ||
                      keyUpper == 'SERIES_PART' ||
                      keyUpper == 'MOVEMENT' ||
                      keyUpper == 'SERIES-PART-NUMBER') &&
                  val.isNotEmpty) {
                result['seriesPart'] = val;
              } else if ((keyUpper == 'PUBLISHER' ||
                      keyUpper == 'ORGANIZATION') &&
                  val.isNotEmpty) {
                result['publisher'] = val;
              } else if ((keyUpper == 'AUDIBLE_ASIN' || keyUpper == 'ASIN') &&
                  val.isNotEmpty) {
                result['asin'] = val;
              } else if ((keyUpper == 'DESCRIPTION' ||
                      keyUpper == 'LONG_DESCRIPTION' ||
                      keyUpper == 'SYNOPSIS' ||
                      keyUpper == 'COMMENT') &&
                  val.isNotEmpty) {
                if (keyUpper == 'LONG_DESCRIPTION' ||
                    result['hasLongDesc'] != true) {
                  result['description'] = _cleanDescription(val);
                  if (keyUpper == 'LONG_DESCRIPTION') {
                    result['hasLongDesc'] = true;
                  }
                }
              }
            }
          }
        } else {
          final dataIdx =
              _findSubatom(data, 'data', start: p + 8, end: p + tagSize);
          if (dataIdx != -1) {
            final dSize = _readUint32(data, dataIdx);
            if (dSize > 16 && dataIdx + dSize <= data.length) {
              final contentOffset = dataIdx + 16;
              final contentLen = dSize - 16;

              if (tag == 'trkn') {
                if (contentLen >= 6) {
                  final track = (data[contentOffset + 2] << 8) | data[contentOffset + 3];
                  final total = (data[contentOffset + 4] << 8) | data[contentOffset + 5];
                  if (track > 0) result['trackNumber'] = track;
                  if (total > 0) result['totalTracks'] = total;
                  if (result['seriesPart'] == null && track > 0) {
                    result['seriesPart'] = track.toString();
                  }
                }
              } else if (tag == 'disk') {
                if (contentLen >= 6) {
                  final disc = (data[contentOffset + 2] << 8) | data[contentOffset + 3];
                  if (disc > 0) result['discNumber'] = disc;
                }
              } else if (tag == 'covr') {
                if (extractCoverBytes) {
                  final imgBytes = Uint8List.fromList(
                    data.sublist(contentOffset, contentOffset + contentLen),
                  );
                  result['coverBytes'] = imgBytes;
                  result['coverMimeType'] = imgBytes.length > 3 &&
                          imgBytes[0] == 0x89 &&
                          imgBytes[1] == 0x50
                      ? 'image/png'
                      : 'image/jpeg';
                }
                result['hasCover'] = true;
              } else {
                final text = utf8
                    .decode(
                      data.sublist(contentOffset, contentOffset + contentLen),
                      allowMalformed: true,
                    )
                    .trim();

                if (tag == '©nam' &&
                    text.isNotEmpty &&
                    text != 'Opening Credits') {
                  result['title'] = _cleanTitle(text);
                } else if (tag == '©alb' && text.isNotEmpty) {
                  result['album'] = _cleanTitle(text);
                  if (result['title'] == null) {
                    result['title'] = _cleanTitle(text);
                  }
                } else if ((tag == '©ART' || tag == 'aART') &&
                    text.isNotEmpty) {
                  result['author'] = text;
                } else if ((tag == '©nrt' || tag == '©wrt') &&
                    text.isNotEmpty) {
                  result['narrator'] = text;
                } else if (tag == 'ldes' && text.isNotEmpty) {
                  result['description'] = _cleanDescription(text);
                  result['hasLongDesc'] = true;
                } else if ((tag == '©lyr' || tag == '©des' || tag == 'desc') &&
                    text.isNotEmpty) {
                  if (result['hasLongDesc'] != true) {
                    result['description'] = _cleanDescription(text);
                    if (tag == '©lyr' && text.length > 150) {
                      result['hasLongDesc'] = true;
                    }
                  }
                } else if (tag == '©cmt' &&
                    text.isNotEmpty &&
                    text != 'Opening Credits' &&
                    result['description'] == null) {
                  result['description'] = _cleanDescription(text);
                } else if (tag == '©mvn' && text.isNotEmpty) {
                  result['series'] ??= text;
                } else if (tag == '©mvi' && text.isNotEmpty) {
                  result['seriesPart'] ??= text;
                } else if (tag == '©grp' && text.isNotEmpty) {
                  result['series'] ??= text;
                } else if (tag == '©day' && text.isNotEmpty) {
                  final yearMatch =
                      RegExp(r'\b(19\d\d|20\d\d)\b').firstMatch(text);
                  result['year'] =
                      yearMatch != null ? yearMatch.group(1) : text;
                } else if (tag == '©pub' && text.isNotEmpty) {
                  result['publisher'] = text;
                } else if ((tag == '©gen' || tag == 'gnre') &&
                    text.isNotEmpty) {
                  final genres = text
                      .split(RegExp(r'[,;/]'))
                      .map((g) => g.trim())
                      .where((g) => g.isNotEmpty)
                      .toList();
                  result['genres'] = genres;
                } else if ((tag == 'asin' ||
                        tag == 'CDEK' ||
                        tag == '©cde' ||
                        tag == '©CDE') &&
                    text.isNotEmpty) {
                  result['asin'] = text;
                }
              }
            }
          }
        }
        p += tagSize;
      }
    }

    // Infer series and seriesPart from title and track number
    final title = result['title'] as String? ?? '';

    if (result['series'] == null) {
      final match = RegExp(
        r'^(.*?)\s*[,:\-–—]?\s*(?:Book|Volume|Vol\.?|Part)\s*(\d+)',
        caseSensitive: false,
      ).firstMatch(title);
      if (match != null) {
        final sName = match.group(1)?.trim();
        final sPart = match.group(2)?.trim();
        if (sName != null && sName.isNotEmpty) {
          result['series'] = sName;
          result['seriesPart'] = sPart;
        }
      }
    }
    if (result['seriesPart'] == null && result['trackNumber'] != null) {
      result['seriesPart'] = result['trackNumber'].toString();
    }

    return result;
  }

  static Future<List<Map<String, dynamic>>> _parseMp4Chapters(
    http.Client client,
    String fileUrl,
    Uint8List data,
    double totalDuration,
  ) async {
    // 1. Try parsing Nero chpl atom inside udta
    final chplIdx = _findSubatom(data, 'chpl');
    if (chplIdx != -1) {
      final chplSize = _readUint32(data, chplIdx);
      if (chplIdx + chplSize <= data.length) {
        final chapters =
            _parseChplAtom(data, chplIdx, chplSize, totalDuration);
        if (chapters.isNotEmpty) return chapters;
      }
    }

    // 2. Try parsing chapter track (QuickTime text trak) across all trak atoms
    var trakIdx = _findSubatom(data, 'trak');
    while (trakIdx != -1) {
      var trakSize = _readUint32(data, trakIdx);
      if (trakSize == 1 && trakIdx + 16 <= data.length) {
        trakSize = _readUint64(data, trakIdx + 8);
      }
      if (trakSize < 8) break;
      final trakEnd = min(data.length, trakIdx + trakSize);
      final chapters = await _parseChapTrak(
        client,
        fileUrl,
        data,
        trakIdx,
        trakEnd,
        totalDuration,
      );
      if (chapters.isNotEmpty) return chapters;
      if (trakIdx + trakSize >= data.length) break;
      trakIdx = _findSubatom(data, 'trak', start: trakIdx + trakSize);
    }

    return const [];
  }

  static List<Map<String, dynamic>> _parseChplAtom(
    Uint8List data,
    int chplIdx,
    int chplSize,
    double totalDuration,
  ) {
    try {
      final chData = data.sublist(chplIdx + 8, chplIdx + chplSize);
      if (chData.length < 9) return const [];
      final count = chData[8];
      var p = 9;
      final rawChaps = <_RawChapter>[];

      for (var i = 0; i < count; i++) {
        if (p + 9 > chData.length) break;
        final ts = _readUint64(chData, p);
        final startSec = ts / 10000000.0;
        final tlen = chData[p + 8];
        p += 9;
        final titleEnd = min(chData.length, p + tlen);
        final title = utf8.decode(
          chData.sublist(p, titleEnd),
          allowMalformed: true,
        ).trim();
        p += tlen;
        rawChaps.add(_RawChapter(start: startSec, title: title));
      }

      return _buildChaptersList(rawChaps, totalDuration);
    } catch (e) {
      debugPrint('[GDriveMetadataParser] Error parsing chpl: $e');
      return const [];
    }
  }

  static Future<List<Map<String, dynamic>>> _parseChapTrak(
    http.Client client,
    String fileUrl,
    Uint8List data,
    int trakStart,
    int trakEnd,
    double totalDuration,
  ) async {
    try {
      // Find mdhd timescale
      final mdhdIdx = _findSubatom(data, 'mdhd', start: trakStart, end: trakEnd);
      if (mdhdIdx == -1) return const [];
      final ver = data[mdhdIdx + 8];
      final timescale = ver == 0
          ? _readUint32(data, mdhdIdx + 20)
          : _readUint32(data, mdhdIdx + 28);
      if (timescale <= 0) return const [];

      // Find stts (sample durations)
      final sttsIdx = _findSubatom(data, 'stts', start: trakStart, end: trakEnd);
      if (sttsIdx == -1) return const [];
      final sttsCount = _readUint32(data, sttsIdx + 12);
      final durations = <int>[];
      for (var i = 0; i < sttsCount; i++) {
        final off = sttsIdx + 16 + i * 8;
        if (off + 8 > data.length) break;
        final sCount = _readUint32(data, off);
        final sDur = _readUint32(data, off + 4);
        for (var j = 0; j < sCount; j++) {
          durations.add(sDur);
        }
      }

      // Find stsz (sample sizes)
      final stszIdx = _findSubatom(data, 'stsz', start: trakStart, end: trakEnd);
      if (stszIdx == -1) return const [];
      final defaultSz = _readUint32(data, stszIdx + 12);
      final sampleCount = _readUint32(data, stszIdx + 16);
      if (sampleCount <= 0) return const [];

      final sizes = <int>[];
      if (defaultSz != 0) {
        for (var i = 0; i < sampleCount; i++) {
          sizes.add(defaultSz);
        }
      } else {
        for (var i = 0; i < sampleCount; i++) {
          final off = stszIdx + 20 + i * 4;
          if (off + 4 > data.length) break;
          sizes.add(_readUint32(data, off));
        }
      }

      // Find stco or co64 (chunk offsets)
      final offsets = <int>[];
      final stcoIdx = _findSubatom(data, 'stco', start: trakStart, end: trakEnd);
      if (stcoIdx != -1) {
        final chunkCount = _readUint32(data, stcoIdx + 12);
        for (var i = 0; i < chunkCount; i++) {
          final off = stcoIdx + 16 + i * 4;
          if (off + 4 > data.length) break;
          offsets.add(_readUint32(data, off));
        }
      } else {
        final co64Idx = _findSubatom(data, 'co64', start: trakStart, end: trakEnd);
        if (co64Idx != -1) {
          final chunkCount = _readUint32(data, co64Idx + 12);
          for (var i = 0; i < chunkCount; i++) {
            final off = co64Idx + 16 + i * 8;
            if (off + 8 > data.length) break;
            offsets.add(_readUint64(data, off));
          }
        }
      }

      final count = min(offsets.length, min(sizes.length, durations.length));
      if (count == 0) return const [];

      // Extract chapter titles
      final titles = List<String>.filled(count, '');
      final minOff = offsets.reduce(min);
      final maxOff = offsets.reduce(max);
      final lastSize = sizes[offsets.indexOf(maxOff)];

      if (maxOff - minOff + lastSize <= 256 * 1024) {
        // Fetch contiguous range
        final txtRange = await _fetchRange(
          client,
          fileUrl,
          minOff,
          maxOff + lastSize,
        );
        if (txtRange != null) {
          for (var i = 0; i < count; i++) {
            final relOff = offsets[i] - minOff;
            final sz = sizes[i];
            if (relOff >= 0 && relOff + 2 <= txtRange.length) {
              final tlen = (txtRange[relOff] << 8) | txtRange[relOff + 1];
              final strStart = relOff + 2;
              final strEnd = min<int>(txtRange.length, strStart + min<int>(tlen, sz - 2));
              titles[i] = utf8.decode(
                txtRange.sublist(strStart, strEnd),
                allowMalformed: true,
              ).trim();
            }
          }
        }
      } else {
        // Concurrently fetch sample titles
        final futures = List.generate(count, (i) async {
          final o = offsets[i];
          final s = sizes[i];
          final sample = await _fetchRange(client, fileUrl, o, o + s - 1);
          if (sample != null && sample.length >= 2) {
            final tlen = (sample[0] << 8) | sample[1];
            final strEnd = min(sample.length, 2 + tlen);
            titles[i] = utf8.decode(
              sample.sublist(2, strEnd),
              allowMalformed: true,
            ).trim();
          }
        });
        await Future.wait(futures);
      }

      // Build chapter timestamps
      final rawChaps = <_RawChapter>[];
      var curSec = 0.0;
      for (var i = 0; i < count; i++) {
        final title = titles[i].isNotEmpty ? titles[i] : 'Chapter ${i + 1}';
        rawChaps.add(_RawChapter(start: curSec, title: title));
        curSec += durations[i] / timescale;
      }

      return _buildChaptersList(rawChaps, totalDuration > 0 ? totalDuration : curSec);
    } catch (e) {
      debugPrint('[GDriveMetadataParser] Error parsing chapter trak: $e');
      return const [];
    }
  }

  // ─── ID3v2 (MP3) Parsing ──────────────────────────────────────────

  static Future<GDriveAudioMetadata?> _parseId3(
    http.Client client,
    String fileUrl,
    Uint8List head, {
    bool extractCoverBytes = false,
  }) async {
    final ver = head.length > 3 ? head[3] : 3;
    final tagSize = _readSyncsafe(head, 6);
    final totalSize = 10 + tagSize;
    final fetchRes = await _fetchRangeWithLength(client, fileUrl, 0, totalSize);
    if (fetchRes == null || fetchRes.bytes.length < 10) return null;
    final tagData = fetchRes.bytes;
    final totalFileSize = fetchRes.totalLength;

    final result = <String, dynamic>{};
    final chapters = <Map<String, dynamic>>[];
    var p = 10;

    while (p <= tagData.length - 10) {
      final frameId = _readTag(tagData, p);
      if (frameId.isEmpty || frameId.codeUnits.any((c) => c < 32 || c > 126)) {
        break;
      }
      final int frameSize;
      if (ver == 4) {
        frameSize = _readSyncsafe(tagData, p + 4);
      } else {
        frameSize = _readUint32(tagData, p + 4);
      }
      if (frameSize <= 0 || p + 10 + frameSize > tagData.length) break;

      final content = Uint8List.sublistView(tagData, p + 10, p + 10 + frameSize);
      if (frameId == 'TIT2') {
        result['title'] = _cleanTitle(_decodeId3Text(content));
      } else if (frameId == 'TALB') {
        result['album'] = _cleanTitle(_decodeId3Text(content));
        if (result['title'] == null) {
          result['title'] = _cleanTitle(_decodeId3Text(content));
        }
      } else if (frameId == 'TRCK') {
        final trck = _decodeId3Text(content);
        final match = RegExp(r'(\d+)').firstMatch(trck);
        if (match != null) {
          final trkNum = int.tryParse(match.group(1)!);
          if (trkNum != null) {
            result['trackNumber'] = trkNum;
            if (result['seriesPart'] == null) {
              result['seriesPart'] = trkNum.toString();
            }
          }
        }
      } else if (frameId == 'TPOS') {
        final tpos = _decodeId3Text(content);
        final match = RegExp(r'(\d+)').firstMatch(tpos);
        if (match != null) {
          final discNum = int.tryParse(match.group(1)!);
          if (discNum != null) {
            result['discNumber'] = discNum;
          }
        }
      } else if (frameId == 'TPE1') {
        result['author'] = _decodeId3Text(content);
      } else if (frameId == 'TPE3' || frameId == 'TEXT') {
        result['narrator'] = _decodeId3Text(content);
      } else if (frameId == 'COMM' || frameId == 'USLT') {
        final comm = _decodeId3Comment(content);
        if (comm.isNotEmpty) {
          result['description'] = _cleanDescription(comm);
        }
      } else if (frameId == 'TDRC' || frameId == 'TYER') {
        result['year'] = _decodeId3Text(content);
      } else if (frameId == 'TPUB') {
        result['publisher'] = _decodeId3Text(content);
      } else if (frameId == 'TCON') {
        final g = _decodeId3Text(content);
        if (g.isNotEmpty) {
          result['genres'] = g
              .split(RegExp(r'[,;/]'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
        }
      } else if (frameId == 'TLEN') {
        final ms = int.tryParse(_decodeId3Text(content));
        if (ms != null && ms > 0) result['duration'] = ms / 1000.0;
      } else if (frameId == 'TXXX') {
        final t = _decodeId3Txxx(content);
        final dUpper = t.desc.toUpperCase();
        if ((dUpper == 'ASIN' || dUpper == 'AUDIBLE_ASIN') &&
            t.value.isNotEmpty) {
          result['asin'] = t.value;
        } else if ((dUpper == 'SERIES' ||
                dUpper == 'SERIES_NAME' ||
                dUpper == 'SERIES-NAME') &&
            t.value.isNotEmpty) {
          result['series'] = t.value;
        } else if ((dUpper == 'PART' ||
                dUpper == 'SERIES-PART' ||
                dUpper == 'SERIES_PART') &&
            t.value.isNotEmpty) {
          result['seriesPart'] = t.value;
        }
      } else if (frameId == 'UFID') {
        final ufid = _decodeId3Ufid(content);
        if (ufid != null && ufid.isNotEmpty) {
          result['asin'] = ufid;
        }
      } else if (frameId == 'TSER' || frameId == 'MVNM') {
        result['series'] = _decodeId3Text(content);
      } else if (frameId == 'MVIN') {
        result['seriesPart'] = _decodeId3Text(content);
      } else if (frameId == 'APIC') {
        result['hasCover'] = true;
        if (extractCoverBytes) {
          final bytes = _extractApic(content);
          if (bytes != null && bytes.isNotEmpty) {
            result['coverBytes'] = bytes;
            result['coverMimeType'] = bytes.length > 3 &&
                    bytes[0] == 0x89 &&
                    bytes[1] == 0x50
                ? 'image/png'
                : 'image/jpeg';
          }
        }
      } else if (frameId == 'CHAP') {
        final chap = _parseChapFrame(content);
        if (chap != null) chapters.add(chap);
      }

      p += 10 + frameSize;
    }

    // Infer series and seriesPart from title and track number
    final title = (result['title'] as String?)?.isNotEmpty == true
        ? result['title'] as String
        : (result['album'] as String? ?? '');

    if (result['series'] == null) {
      final match = RegExp(
        r'^(.*?)\s*[,:\-–—]?\s*(?:Book|Volume|Vol\.?|Part)\s*(\d+)',
        caseSensitive: false,
      ).firstMatch(title);
      if (match != null) {
        final sName = match.group(1)?.trim();
        final sPart = match.group(2)?.trim();
        if (sName != null && sName.isNotEmpty) {
          result['series'] = sName;
          result['seriesPart'] = sPart;
        }
      }
    }
    if (result['seriesPart'] == null && result['trackNumber'] != null) {
      result['seriesPart'] = result['trackNumber'].toString();
    }

    var dur = (result['duration'] as num?)?.toDouble() ?? 0.0;
    if (dur <= 0) {
      dur = await _estimateMp3Duration(
        client,
        fileUrl,
        totalSize,
        totalFileSize,
      );
    }

    if (chapters.isNotEmpty) {
      // Sort strictly by chapter start time in ascending order to fix scrambled ID3 frames
      chapters.sort((a, b) {
        final aStart = (a['start'] as num?)?.toDouble() ?? 0.0;
        final bStart = (b['start'] as num?)?.toDouble() ?? 0.0;
        return aStart.compareTo(bStart);
      });

      for (var i = 0; i < chapters.length; i++) {
        chapters[i]['id'] = i;
        final curStart = (chapters[i]['start'] as num?)?.toDouble() ?? 0.0;
        var curEnd = (chapters[i]['end'] as num?)?.toDouble() ?? 0.0;
        if (curEnd <= curStart || curEnd >= 4000000) {
          final nextStart = i + 1 < chapters.length
              ? ((chapters[i + 1]['start'] as num?)?.toDouble() ?? dur)
              : dur;
          chapters[i]['end'] = max(curStart, nextStart);
        }
      }
    }

    return GDriveAudioMetadata(
      duration: dur,
      title: (result['title'] as String?)?.isNotEmpty == true
          ? result['title'] as String?
          : result['album'] as String?,
      album: result['album'] as String?,
      author: result['author'] as String?,
      narrator: result['narrator'] as String?,
      description: result['description'] as String?,
      publishedYear: result['year'] as String?,
      publisher: result['publisher'] as String?,
      series: result['series'] as String?,
      seriesPart: result['seriesPart'] as String?,
      genres: (result['genres'] as List<dynamic>?)?.cast<String>() ?? const [],
      asin: result['asin'] as String?,
      chapters: chapters,
      coverBytes: result['coverBytes'] as Uint8List?,
      coverMimeType: result['coverMimeType'] as String?,
      hasCover: result['hasCover'] as bool? ?? false,
      trackNumber: result['trackNumber'] as int?,
      discNumber: result['discNumber'] as int?,
    );
  }

  static ({String desc, String value}) _decodeId3Txxx(Uint8List data) {
    if (data.length < 2) return (desc: '', value: '');
    final enc = data[0];
    var p = 1;
    if (enc == 1 || enc == 2) {
      while (p + 1 < data.length && !(data[p] == 0 && data[p + 1] == 0)) {
        p += 2;
      }
      final desc = _decodeId3Bytes(enc, Uint8List.sublistView(data, 1, p));
      p += 2;
      final val = p < data.length
          ? _decodeId3Bytes(enc, Uint8List.sublistView(data, p))
          : '';
      return (desc: desc, value: val);
    } else {
      while (p < data.length && data[p] != 0) {
        p++;
      }
      final desc = _decodeId3Bytes(enc, Uint8List.sublistView(data, 1, p));
      p++;
      final val = p < data.length
          ? _decodeId3Bytes(enc, Uint8List.sublistView(data, p))
          : '';
      return (desc: desc, value: val);
    }
  }

  static String? _decodeId3Ufid(Uint8List data) {
    if (data.isEmpty) return null;
    var p = 0;
    while (p < data.length && data[p] != 0) {
      p++;
    }
    final owner = latin1.decode(data.sublist(0, p)).toLowerCase();
    p++;
    if (p < data.length &&
        (owner.contains('audible') || owner.contains('amazon'))) {
      return utf8.decode(data.sublist(p), allowMalformed: true).trim();
    }
    return null;
  }

  static String _decodeId3Text(Uint8List data) {
    if (data.isEmpty) return '';
    final enc = data[0];
    final bytes = data.sublist(1);
    return _decodeId3Bytes(enc, bytes);
  }

  static String _decodeId3Comment(Uint8List data) {
    if (data.length < 5) return '';
    final enc = data[0];
    var p = 4; // skip 3 language bytes
    if (enc == 1 || enc == 2) {
      while (p + 1 < data.length && !(data[p] == 0 && data[p + 1] == 0)) {
        p += 2;
      }
      p += 2;
    } else {
      while (p < data.length && data[p] != 0) {
        p++;
      }
      p++;
    }
    if (p < data.length) {
      final bytes = data.sublist(p);
      return _decodeId3Bytes(enc, bytes);
    }
    return '';
  }

  static String _decodeId3Bytes(int enc, Uint8List bytes) {
    if (bytes.isEmpty) return '';
    try {
      final hasBomLe =
          bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE;
      final hasBomBe =
          bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF;

      if (enc == 1 || enc == 2 || hasBomLe || hasBomBe) {
        bool isLE;
        int start = 0;
        if (hasBomLe) {
          isLE = true;
          start = 2;
        } else if (hasBomBe) {
          isLE = false;
          start = 2;
        } else {
          isLE = (enc != 2);
          start = 0;
        }
        final codeUnits = <int>[];
        for (int i = start; i + 1 < bytes.length; i += 2) {
          final code = isLE
              ? (bytes[i] | (bytes[i + 1] << 8))
              : ((bytes[i] << 8) | bytes[i + 1]);
          if (code == 0) break;
          codeUnits.add(code);
        }
        final str = String.fromCharCodes(codeUnits)
            .replaceAll('\uFEFF', '')
            .replaceAll('\x00', '')
            .trim();
        if (str.isNotEmpty) return str;
      }

      if (enc == 0) {
        // ID3v2.3 declares enc 0 as Latin-1, but many taggers actually write
        // UTF-8 into it - that's how Hindi/Devanagari titles arrive. Try
        // strict UTF-8 first; only when that fails do we decide between a
        // lenient UTF-8 decode and Latin-1.
        try {
          final asUtf8 = utf8.decode(bytes);
          if (asUtf8.runes.any((r) => r > 127)) {
            return asUtf8.replaceAll('\x00', '').trim();
          }
          return latin1.decode(bytes).replaceAll('\x00', '').trim();
        } catch (_) {
          // Not valid UTF-8. If the bytes contain well-formed multi-byte
          // sequences, the data is UTF-8 in spirit (e.g. a Devanagari title
          // with one stray bad byte); decoding it as Latin-1 would turn the
          // whole string into mojibake, so decode leniently instead and keep
          // the readable characters. Pure single-byte/Latin-1 data has no
          // such sequences and still goes to Latin-1.
          if (_hasUtf8MultibyteSequence(bytes)) {
            final lenient = utf8
                .decode(bytes, allowMalformed: true)
                .replaceAll('\x00', '')
                .trim();
            final replacements =
                lenient.runes.where((r) => r == 0xFFFD).length;
            final readable =
                lenient.runes.where((r) => r > 127 && r != 0xFFFD).length;
            if (readable > 0 && replacements <= readable) {
              return lenient;
            }
          }
          return latin1.decode(bytes).replaceAll('\x00', '').trim();
        }
      }

      return utf8
          .decode(bytes, allowMalformed: true)
          .replaceAll('\uFEFF', '')
          .replaceAll('\x00', '')
          .trim();
    } catch (_) {
      try {
        return latin1.decode(bytes).replaceAll('\x00', '').trim();
      } catch (_) {
        return '';
      }
    }
  }

  /// True if [bytes] contains at least one well-formed multi-byte UTF-8
  /// sequence (lead byte followed by the right number of continuation
  /// bytes). Used to tell "UTF-8 with a stray bad byte" (Hindi tag written
  /// as UTF-8) apart from genuine Latin-1 / single-byte data.
  static bool _hasUtf8MultibyteSequence(Uint8List bytes) {
    for (var i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      int len;
      if (b >= 0xC2 && b <= 0xDF) {
        len = 1;
      } else if (b >= 0xE0 && b <= 0xEF) {
        len = 2;
      } else if (b >= 0xF0 && b <= 0xF4) {
        len = 3;
      } else {
        continue;
      }
      if (i + len >= bytes.length) continue;
      var ok = true;
      for (var j = 1; j <= len; j++) {
        if (bytes[i + j] & 0xC0 != 0x80) ok = false;
      }
      if (ok) return true;
    }
    return false;
  }

  static Uint8List? _extractApic(Uint8List data) {
    if (data.length < 16) return null;
    // Fast path: search for standard image headers:
    // JPEG: 0xFF 0xD8 0xFF
    // PNG:  0x89 0x50 0x4E 0x47
    for (var i = 1; i < data.length - 4; i++) {
      if (data[i] == 0xFF && data[i + 1] == 0xD8 && data[i + 2] == 0xFF) {
        return Uint8List.fromList(data.sublist(i));
      }
      if (data[i] == 0x89 &&
          data[i + 1] == 0x50 &&
          data[i + 2] == 0x4E &&
          data[i + 3] == 0x47) {
        return Uint8List.fromList(data.sublist(i));
      }
    }

    // Fallback: skip encoding, MIME type, picture type, and description null terminator
    final enc = data[0];
    var p = 1; // skip encoding byte
    while (p < data.length && data[p] != 0) {
      p++;
    }
    p++; // skip null term of mime
    if (p >= data.length) return null;
    p++; // skip picture type
    if (enc == 1 || enc == 2) {
      while (p + 1 < data.length && !(data[p] == 0 && data[p + 1] == 0)) {
        p += 2;
      }
      p += 2;
    } else {
      while (p < data.length && data[p] != 0) {
        p++;
      }
      p++;
    }
    if (p < data.length) {
      return Uint8List.fromList(data.sublist(p));
    }
    return null;
  }

  static Future<double> _estimateMp3Duration(
    http.Client client,
    String fileUrl,
    int audioStartOffset,
    int totalFileSize,
  ) async {
    try {
      final audioHeadRes = await _fetchRangeWithLength(
        client,
        fileUrl,
        audioStartOffset,
        audioStartOffset + 32768,
      );
      if (audioHeadRes == null || audioHeadRes.bytes.length < 4) return 0.0;
      final actualTotal =
          totalFileSize > 0 ? totalFileSize : audioHeadRes.totalLength;
      return _parseMpegAudioDuration(
          audioHeadRes.bytes, actualTotal, audioStartOffset);
    } catch (e) {
      debugPrint('[GDriveMetadataParser] Error estimating MP3 duration: $e');
      return 0.0;
    }
  }

  static double _parseMpegAudioDuration(
    Uint8List audioHead,
    int totalFileSize,
    int audioStartOffset,
  ) {
    if (audioHead.length < 4) return 0.0;
    var p = 0;
    while (p <= audioHead.length - 4) {
      if (audioHead[p] == 0xFF && (audioHead[p + 1] & 0xE0) == 0xE0) {
        break;
      }
      p++;
    }
    if (p > audioHead.length - 4) return 0.0;

    final b1 = audioHead[p + 1];
    final b2 = audioHead[p + 2];
    final mpegVer = (b1 >> 3) & 0x03; // 0=2.5, 2=2, 3=1
    final layer = (b1 >> 1) & 0x03; // 1=III, 2=II, 3=I
    final brIdx = (b2 >> 4) & 0x0F;
    final srIdx = (b2 >> 2) & 0x03;

    const brMpeg1L3 = [
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0
    ];
    const brMpeg2L3 = [
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0
    ];

    final int bitrateKbps;
    if (mpegVer == 3 && layer == 1) {
      bitrateKbps = brMpeg1L3[brIdx];
    } else if ((mpegVer == 2 || mpegVer == 0) && layer == 1) {
      bitrateKbps = brMpeg2L3[brIdx];
    } else {
      bitrateKbps = brMpeg1L3[brIdx];
    }

    const srMpeg1 = [44100, 48000, 32000, 0];
    const srMpeg2 = [22050, 24000, 16000, 0];
    const srMpeg25 = [11025, 12000, 8000, 0];
    final int sampleRate;
    if (mpegVer == 3) {
      sampleRate = srMpeg1[srIdx];
    } else if (mpegVer == 2) {
      sampleRate = srMpeg2[srIdx];
    } else {
      sampleRate = srMpeg25[srIdx];
    }

    final xingIdx = _findPattern(audioHead, 'Xing', start: p);
    final infoIdx =
        xingIdx != -1 ? xingIdx : _findPattern(audioHead, 'Info', start: p);
    final vbriIdx =
        infoIdx != -1 ? -1 : _findPattern(audioHead, 'VBRI', start: p);

    if ((xingIdx != -1 || infoIdx != -1) && sampleRate > 0) {
      final vbrIdx = xingIdx != -1 ? xingIdx : infoIdx;
      if (vbrIdx + 12 <= audioHead.length) {
        final flags = _readUint32(audioHead, vbrIdx + 4);
        if ((flags & 0x01) != 0) {
          final frames = _readUint32(audioHead, vbrIdx + 8);
          final samplesPerFrame = (mpegVer == 3) ? 1152 : 576;
          final dur = (frames * samplesPerFrame) / sampleRate;
          // Sanity check: duration must make sense for the file size
          if (dur >= 10.0 || totalFileSize <= 100000) {
            return dur;
          }
        }
      }
    } else if (vbriIdx != -1 && sampleRate > 0) {
      if (vbriIdx + 18 <= audioHead.length) {
        final frames = _readUint32(audioHead, vbriIdx + 14);
        final samplesPerFrame = (mpegVer == 3) ? 1152 : 576;
        final dur = (frames * samplesPerFrame) / sampleRate;
        if (dur >= 10.0 || totalFileSize <= 100000) {
          return dur;
        }
      }
    }

    if (bitrateKbps > 0 && totalFileSize > audioStartOffset) {
      final audioBytes = totalFileSize - audioStartOffset;
      final dur = (audioBytes * 8.0) / (bitrateKbps * 1000.0);
      if (dur > 0) return dur;
    }

    if (totalFileSize > audioStartOffset) {
      return (totalFileSize - audioStartOffset) / 10000.0;
    }

    return 0.0;
  }

  static Map<String, dynamic>? _parseChapFrame(Uint8List data) {
    var p = 0;
    while (p < data.length && data[p] != 0) {
      p++;
    }
    p++; // skip element ID
    if (p + 16 > data.length) return null;
    final startMs = _readUint32(data, p);
    final endMs = _readUint32(data, p + 4);
    p += 16;

    String title = '';
    while (p <= data.length - 10) {
      final subId = _readTag(data, p);
      var subSz = _readSyncsafe(data, p + 4);
      if (subSz <= 0 || p + 10 + subSz > data.length) {
        subSz = _readUint32(data, p + 4);
      }
      if (subId == 'TIT2' && p + 10 + subSz <= data.length) {
        title = _cleanTitle(_decodeId3Text(data.sublist(p + 10, p + 10 + subSz)));
        break;
      }
      if (subSz <= 0) break;
      p += 10 + subSz;
    }

    return {
      'id': 0,
      'start': startMs / 1000.0,
      'end': endMs / 1000.0,
      'title': title,
    };
  }

  // ─── Helpers ────────────────────────────────────────────────────────

  static List<Map<String, dynamic>> _buildChaptersList(
    List<_RawChapter> raw,
    double totalDuration,
  ) {
    if (raw.isEmpty) return const [];
    // Sort raw chapters chronologically by start timestamp
    final sorted = List<_RawChapter>.from(raw)..sort((a, b) => a.start.compareTo(b.start));
    final list = <Map<String, dynamic>>[];
    for (var i = 0; i < sorted.length; i++) {
      final cur = sorted[i];
      final nextStart = i + 1 < sorted.length ? sorted[i + 1].start : totalDuration;
      list.add({
        'id': i,
        'start': cur.start,
        'end': max(cur.start, nextStart),
        'title': cur.title.isNotEmpty ? cur.title : 'Chapter ${i + 1}',
      });
    }
    return list;
  }

  static Future<Uint8List?> _fetchRange(
    http.Client client,
    String url,
    int start,
    int end,
  ) async {
    final res = await _fetchRangeWithLength(client, url, start, end);
    return res?.bytes;
  }

  static Future<_FetchResult?> _fetchRangeWithLength(
    http.Client client,
    String url,
    int start,
    int end,
  ) async {
    try {
      if (url.startsWith('/') || url.startsWith('file://')) {
        final path = url.startsWith('file://') ? Uri.parse(url).toFilePath() : url;
        final file = File(path);
        if (await file.exists()) {
          final total = await file.length();
          final raf = await file.open();
          try {
            await raf.setPosition(start);
            final readLen = (end >= total ? total - start : end - start).clamp(0, total);
            final bytes = await raf.read(readLen);
            return _FetchResult(bytes, total);
          } finally {
            await raf.close();
          }
        }
      }

      final uri = Uri.parse(url);
      final res = await client.get(
        uri,
        headers: {'Range': 'bytes=$start-$end'},
      ).timeout(const Duration(seconds: 15));
      if (res.statusCode == 200 || res.statusCode == 206) {
        int total = 0;
        final cr = res.headers['content-range'];
        if (cr != null) {
          final m = RegExp(r'/(\d+)').firstMatch(cr);
          if (m != null) total = int.tryParse(m.group(1)!) ?? 0;
        } else {
          total = int.tryParse(res.headers['content-length'] ?? '') ?? 0;
        }
        return _FetchResult(res.bodyBytes, total);
      }
    } catch (e) {
      debugPrint('[GDriveMetadataParser] fetchRange failed for $start-$end: $e');
    }
    return null;
  }

  static int _findSubatom(
    Uint8List data,
    String tag, {
    int start = 0,
    int? end,
  }) {
    final limit = (end ?? data.length) - 8;
    final bytes = ascii.encode(tag);
    for (var i = start; i <= limit; i++) {
      if (data[i + 4] == bytes[0] &&
          data[i + 5] == bytes[1] &&
          data[i + 6] == bytes[2] &&
          data[i + 7] == bytes[3]) {
        return i;
      }
    }
    return -1;
  }

  static int _findPattern(
    Uint8List data,
    String pattern, {
    int start = 0,
    int? end,
  }) {
    final bytes = ascii.encode(pattern);
    final limit = (end ?? data.length) - bytes.length;
    for (var i = start; i <= limit; i++) {
      var match = true;
      for (var j = 0; j < bytes.length; j++) {
        if (data[i + j] != bytes[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }

  static String _readTag(Uint8List data, int offset) {
    if (offset + 4 > data.length) return '';
    return latin1.decode(data.sublist(offset, offset + 4));
  }

  static int _readUint32(Uint8List data, int offset) {
    if (offset + 4 > data.length) return 0;
    return (data[offset] << 24) |
        (data[offset + 1] << 16) |
        (data[offset + 2] << 8) |
        data[offset + 3];
  }

  static int _readUint64(Uint8List data, int offset) {
    if (offset + 8 > data.length) return 0;
    return (data[offset] << 56) |
        (data[offset + 1] << 48) |
        (data[offset + 2] << 40) |
        (data[offset + 3] << 32) |
        (data[offset + 4] << 24) |
        (data[offset + 5] << 16) |
        (data[offset + 6] << 8) |
        data[offset + 7];
  }

  static int _readSyncsafe(Uint8List data, int offset) {
    if (offset + 4 > data.length) return 0;
    return ((data[offset] & 0x7F) << 21) |
        ((data[offset + 1] & 0x7F) << 14) |
        ((data[offset + 2] & 0x7F) << 7) |
        (data[offset + 3] & 0x7F);
  }
}

class _RawChapter {
  final double start;
  final String title;

  _RawChapter({required this.start, required this.title});
}

class _FetchResult {
  final Uint8List bytes;
  final int totalLength;

  _FetchResult(this.bytes, this.totalLength);
}
