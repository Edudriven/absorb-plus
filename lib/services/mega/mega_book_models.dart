import 'dart:convert';
import '../metadata_override_service.dart';
import 'mega_stream_server.dart';

/// Represents a single audio track in a MEGA audiobook.
class MegaTrack {
  final String handle;
  final String filename;
  final String ext;
  final int size;
  final double duration;
  final int? trackNumber;
  final int? discNumber;
  final String? title;

  MegaTrack({
    required this.handle,
    required this.filename,
    required this.ext,
    required this.size,
    required this.duration,
    this.trackNumber,
    this.discNumber,
    this.title,
  });

  String get contentUrl => MegaStreamServer.instance.getStreamUrl(handle);

  MegaTrack copyWith({
    String? handle,
    String? filename,
    String? ext,
    int? size,
    double? duration,
    int? trackNumber,
    int? discNumber,
    String? title,
  }) {
    return MegaTrack(
      handle: handle ?? this.handle,
      filename: filename ?? this.filename,
      ext: ext ?? this.ext,
      size: size ?? this.size,
      duration: duration ?? this.duration,
      trackNumber: trackNumber ?? this.trackNumber,
      discNumber: discNumber ?? this.discNumber,
      title: title ?? this.title,
    );
  }

  Map<String, dynamic> toAbsAudioTrack({double startOffset = 0.0}) {
    return {
      'index': trackNumber ?? 1,
      'startOffset': startOffset,
      'duration': duration,
      'title': title ?? filename,
      'contentUrl': contentUrl,
      'mimeType': _mimeType,
      'metadata': {
        'filename': filename,
        'ext': '.$ext',
        'size': size,
      },
    };
  }

  String get _mimeType {
    final lower = ext.toLowerCase();
    if (lower == 'mp3') return 'audio/mpeg';
    if (lower == 'm4b' || lower == 'm4a') return 'audio/mp4';
    if (lower == 'flac') return 'audio/flac';
    if (lower == 'aac') return 'audio/aac';
    if (lower == 'ogg' || lower == 'opus') return 'audio/ogg';
    return 'application/octet-stream';
  }

  Map<String, dynamic> toJson() => {
        'handle': handle,
        'filename': filename,
        'ext': ext,
        'size': size,
        'duration': duration,
        'trackNumber': trackNumber,
        'discNumber': discNumber,
        'title': title,
      };

  factory MegaTrack.fromJson(Map<String, dynamic> json) => MegaTrack(
        handle: json['handle'] as String,
        filename: json['filename'] as String,
        ext: json['ext'] as String,
        size: (json['size'] as num?)?.toInt() ?? 0,
        duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
        trackNumber: json['trackNumber'] as int?,
        discNumber: json['discNumber'] as int?,
        title: json['title'] as String?,
      );
}

/// Represents an audiobook discovered in a MEGA Cloud library folder.
class MegaBook {
  final String id;
  final String folderHandle;
  final String? rootFolderHandle;
  final String title;
  final String author;
  final String? narrator;
  final String? description;
  final String? publishedYear;
  final String? publisher;
  final String? series;
  final String? seriesPart;
  final List<String> genres;
  final String? asin;
  final String? coverNodeHandle;
  final List<MegaTrack> tracks;
  final List<Map<String, dynamic>> chapters;
  final double duration;
  final DateTime addedAt;
  final Map<String, dynamic>? ebookFile;

  MegaBook({
    required this.id,
    required this.folderHandle,
    this.rootFolderHandle,
    required this.title,
    required this.author,
    this.narrator,
    this.description,
    this.publishedYear,
    this.publisher,
    this.series,
    this.seriesPart,
    this.genres = const [],
    this.asin,
    this.coverNodeHandle,
    required this.tracks,
    this.chapters = const [],
    this.duration = 0.0,
    required this.addedAt,
    this.ebookFile,
  });

  String? get coverUrl {
    final overrideCover = MetadataOverrideService().coverUrlFor(id);
    if (overrideCover != null && overrideCover.isNotEmpty) return overrideCover;
    if (coverNodeHandle != null && coverNodeHandle!.isNotEmpty) {
      return MegaStreamServer.instance.getStreamUrl(coverNodeHandle!);
    }
    if (tracks.isNotEmpty) {
      return MegaStreamServer.instance.getCoverUrl(tracks.first.handle);
    }
    return null;
  }

  MegaBook copyWith({
    String? id,
    String? folderHandle,
    String? rootFolderHandle,
    String? title,
    String? author,
    String? narrator,
    String? description,
    String? publishedYear,
    String? publisher,
    String? series,
    String? seriesPart,
    List<String>? genres,
    String? asin,
    String? coverNodeHandle,
    List<MegaTrack>? tracks,
    List<Map<String, dynamic>>? chapters,
    double? duration,
    DateTime? addedAt,
    Map<String, dynamic>? ebookFile,
  }) {
    return MegaBook(
      id: id ?? this.id,
      folderHandle: folderHandle ?? this.folderHandle,
      rootFolderHandle: rootFolderHandle ?? this.rootFolderHandle,
      title: title ?? this.title,
      author: author ?? this.author,
      narrator: narrator ?? this.narrator,
      description: description ?? this.description,
      publishedYear: publishedYear ?? this.publishedYear,
      publisher: publisher ?? this.publisher,
      series: series ?? this.series,
      seriesPart: seriesPart ?? this.seriesPart,
      genres: genres ?? this.genres,
      asin: asin ?? this.asin,
      coverNodeHandle: coverNodeHandle ?? this.coverNodeHandle,
      tracks: tracks ?? this.tracks,
      chapters: chapters ?? this.chapters,
      duration: duration ?? this.duration,
      addedAt: addedAt ?? this.addedAt,
      ebookFile: ebookFile ?? this.ebookFile,
    );
  }

  Map<String, dynamic> toAbsItem(String libraryId) {
    final overrideCover = MetadataOverrideService().coverUrlFor(id);
    final totalSize = tracks.fold<int>(0, (sum, t) => sum + t.size);
    var cumulativeOffset = 0.0;
    final absTracks = <Map<String, dynamic>>[];
    for (final t in tracks) {
      absTracks.add(t.toAbsAudioTrack(startOffset: cumulativeOffset));
      cumulativeOffset += t.duration;
    }
    final effDuration = duration > 0 ? duration : cumulativeOffset;

    var effectiveChapters = List<Map<String, dynamic>>.from(chapters);
    if (effectiveChapters.isEmpty && tracks.length > 1) {
      var offset = 0.0;
      effectiveChapters = [];
      for (var i = 0; i < tracks.length; i++) {
        final t = tracks[i];
        effectiveChapters.add({
          'id': i,
          'start': offset,
          'end': offset + t.duration,
          'title': t.title ?? t.filename.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), ''),
        });
        offset += t.duration;
      }
    }

    final effectiveCover = coverUrl;

    final item = <String, dynamic>{
      'id': id,
      'ino': id,
      'libraryId': libraryId,
      'mediaType': 'book',
      'addedAt': addedAt.millisecondsSinceEpoch,
      'media': {
        'coverPath': effectiveCover,
        'metadata': {
          'title': title,
          'authorName': author,
          'authors': author.isNotEmpty
              ? author
                  .split(RegExp(r'\s*(?:,|;|&|\band\b)\s*', caseSensitive: false))
                  .map((s) => s.trim())
                  .where((s) => s.isNotEmpty)
                  .map((a) => {
                        'id': 'author_${base64Url.encode(utf8.encode(a))}',
                        'name': a,
                      })
                  .toList()
              : const [],
          'narratorName': narrator ?? '',
          'description': description ?? '',
          'publishedYear': publishedYear ?? '',
          'publisher': publisher ?? '',
          'asin': asin ?? '',
          'genres': genres,
          'series': (series != null && series!.isNotEmpty)
              ? [
                  {
                    'id': 'series_${base64Url.encode(utf8.encode(series!))}',
                    'name': series,
                    'sequence': seriesPart ?? '1',
                  }
                ]
              : const [],
        },
        'duration': effDuration,
        'numTracks': tracks.length,
        'numAudioFiles': tracks.length,
        'numChapters': effectiveChapters.length,
        'audioFiles': absTracks,
        'tracks': absTracks,
        'chapters': effectiveChapters,
        'size': totalSize,
        if (ebookFile != null) 'ebookFile': ebookFile,
      },
    };

    if (overrideCover != null && overrideCover.isNotEmpty) {
      item['_localCoverUrl'] = overrideCover;
    } else if (effectiveCover != null && effectiveCover.isNotEmpty) {
      item['_localCoverUrl'] = effectiveCover;
    }

    return item;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'folderHandle': folderHandle,
        if (rootFolderHandle != null) 'rootFolderHandle': rootFolderHandle,
        'title': title,
        'author': author,
        'narrator': narrator,
        'description': description,
        'publishedYear': publishedYear,
        'publisher': publisher,
        'series': series,
        'seriesPart': seriesPart,
        'genres': genres,
        'asin': asin,
        'coverNodeHandle': coverNodeHandle,
        'tracks': tracks.map((t) => t.toJson()).toList(),
        'chapters': chapters,
        'duration': duration,
        'addedAt': addedAt.millisecondsSinceEpoch,
        if (ebookFile != null) 'ebookFile': ebookFile,
      };

  factory MegaBook.fromJson(Map<String, dynamic> json) => MegaBook(
        id: json['id'] as String,
        folderHandle: json['folderHandle'] as String,
        rootFolderHandle: json['rootFolderHandle'] as String?,
        title: json['title'] as String? ?? 'Unknown Title',
        author: json['author'] as String? ?? 'Unknown Author',
        narrator: json['narrator'] as String?,
        description: json['description'] as String?,
        publishedYear: json['publishedYear'] as String?,
        publisher: json['publisher'] as String?,
        series: json['series'] as String?,
        seriesPart: json['seriesPart'] as String?,
        genres: (json['genres'] as List<dynamic>?)?.cast<String>() ?? const [],
        asin: json['asin'] as String?,
        coverNodeHandle: json['coverNodeHandle'] as String?,
        tracks: ((json['tracks'] as List<dynamic>?) ?? [])
            .map((t) => MegaTrack.fromJson(Map<String, dynamic>.from(t as Map)))
            .toList(),
        chapters: (json['chapters'] as List<dynamic>?)
                ?.map((c) => Map<String, dynamic>.from(c as Map))
                .toList() ??
            const [],
        duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
        addedAt: DateTime.fromMillisecondsSinceEpoch(
            (json['addedAt'] as num?)?.toInt() ??
                DateTime.now().millisecondsSinceEpoch),
        ebookFile: json['ebookFile'] != null
            ? Map<String, dynamic>.from(json['ebookFile'] as Map)
            : null,
      );
}
