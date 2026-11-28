import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../gdrive_metadata_parser.dart';
import 'mega_client.dart';
import 'mega_crypto.dart';

/// In-process local loopback HTTP streaming proxy for MEGA files and covers.
/// Listens on `http://127.0.0.1:{port}/stream/{nodeHandle}` and
/// `http://127.0.0.1:{port}/covers/{audioHandle}`.
///
/// When an audio player requests playback or seeks (via HTTP Range headers),
/// this proxy downloads the requested byte range from MEGA's storage node,
/// decrypts the AES-128-CTR stream on-the-fly, and feeds plaintext audio chunks
/// back to the player with HTTP 206 Partial Content.
class MegaStreamServer {
  static final MegaStreamServer instance = MegaStreamServer._();
  MegaStreamServer._();

  static const String _portKey = 'mega_proxy_port';

  HttpServer? _server;
  int _port = 0;
  MegaClient? _client;

  String? Function(String itemId)? coverUrlResolver;
  List<String> Function(String handle)? siblingTracksResolver;

  // Cached GFS download URLs with timestamps (valid for ~90 minutes)
  final Map<String, (String url, DateTime fetchedAt)> _downloadUrlCache = {};

  int get port => _port;
  bool get isRunning => _server != null && _port > 0;

  /// Starts the local HTTP streaming server if not already running.
  Future<int> start(MegaClient client) async {
    _client = client;
    if (_server != null) {
      if (await _portAnswers(_port)) return _port;
      await stop();
    }

    final prefs = await SharedPreferences.getInstance();
    final savedPort = prefs.getInt(_portKey) ?? 0;

    HttpServer? server;
    if (savedPort > 0) {
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, savedPort);
      } on SocketException catch (_) {
        if (await _portAnswers(savedPort)) {
          _port = savedPort;
          return _port;
        }
      }
    }

    try {
      server ??= await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      _port = server.port;
      if (_port != savedPort) {
        await prefs.setInt(_portKey, _port);
      }
      _server!.listen(
        _handleRequest,
        onError: (e) => debugPrint('[MegaStreamServer] Server error: $e'),
        onDone: () {
          if (identical(_server, server)) {
            _server = null;
          }
        },
      );
      debugPrint('[MegaStreamServer] Started local stream proxy on port $_port');
      return _port;
    } catch (e) {
      debugPrint('[MegaStreamServer] Failed to bind local server: $e');
      return 0;
    }
  }

  Future<bool> _portAnswers(int port) async {
    if (port <= 0) return false;
    final testClient = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final req = await testClient.get('127.0.0.1', port, '/__ping');
      final res = await req.close().timeout(const Duration(seconds: 1));
      await res.drain<void>();
      return res.statusCode == HttpStatus.noContent;
    } catch (_) {
      return false;
    } finally {
      testClient.close(force: true);
    }
  }

  /// Stops the local HTTP streaming server.
  Future<void> stop() async {
    final s = _server;
    _server = null;
    _port = 0;
    await s?.close(force: true);
    _downloadUrlCache.clear();
  }

  /// Returns the streamable HTTP URL for a given MEGA file node.
  String getStreamUrl(String nodeHandle) {
    return 'http://127.0.0.1:$_port/stream/$nodeHandle';
  }

  /// Returns the streamable HTTP URL for an extracted cover by audio file handle.
  String getCoverUrl(String audioHandle) {
    return 'http://127.0.0.1:$_port/covers/$audioHandle';
  }

  /// Rewrites an existing stream URL to use the currently active server port.
  String rewriteStreamUrl(String url) {
    if (_port <= 0 || url.isEmpty) return url;
    return url.replaceAll(RegExp(r'http://127\.0\.0\.1:\d+'), 'http://127.0.0.1:$_port');
  }

  // ─── Request Handler ──────────────────────────────────────────────

  Future<void> _handleRequest(HttpRequest request) async {
    final path = request.uri.path;

    if (path == '/__ping') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    if (request.method != 'GET' && request.method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }

    // Route /covers/<audioHandle>
    if (path.startsWith('/covers/')) {
      final audioHandle = path.substring('/covers/'.length);
      await _handleCoverRequest(request, audioHandle);
      return;
    }

    // Route /items/<itemId>/cover
    if (path.startsWith('/items/') && path.endsWith('/cover')) {
      final itemId = path.substring('/items/'.length, path.length - '/cover'.length);
      await _handleItemCoverRequest(request, itemId);
      return;
    }

    // Route /stream/<nodeHandle>
    if (!path.startsWith('/stream/')) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final handle = path.substring('/stream/'.length);
    final client = _client;
    if (client == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    var node = client.nodes[handle];
    if (node == null && client.isLoggedIn) {
      try {
        await client.fetchNodes();
        node = client.nodes[handle];
      } catch (_) {}
    }

    if (node == null || !node.isFile) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    // Resolve or refresh GFS download URL
    var gfsUrl = await _resolveDownloadUrl(client, handle);
    if (gfsUrl == null) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }

    final totalSize = node.size;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);

    int start = 0;
    int end = totalSize > 0 ? totalSize - 1 : 0;
    bool isRange = false;

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      isRange = true;
      final rawRange = rangeHeader.substring(6).trim();
      final dashIdx = rawRange.indexOf('-');
      if (dashIdx != -1) {
        final startStr = rawRange.substring(0, dashIdx).trim();
        final endStr = rawRange.substring(dashIdx + 1).trim();
        if (startStr.isNotEmpty) {
          start = int.tryParse(startStr) ?? 0;
          if (endStr.isNotEmpty) {
            end = int.tryParse(endStr) ?? (totalSize - 1);
          } else {
            end = totalSize > 0 ? totalSize - 1 : 0;
          }
        } else if (endStr.isNotEmpty) {
          final suffixLen = int.tryParse(endStr) ?? 0;
          start = max(0, totalSize - suffixLen);
          end = totalSize > 0 ? totalSize - 1 : 0;
        }
      }
    }

    if (end >= totalSize && totalSize > 0) {
      end = totalSize - 1;
    }

    if (start >= totalSize && totalSize > 0) {
      request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
      await request.response.close();
      return;
    }

    final contentLength = totalSize > 0 ? max(0, end - start + 1) : 0;
    final mimeType = _resolveMimeType(node.name);

    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    request.response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    request.response.headers.set(HttpHeaders.contentLengthHeader, contentLength.toString());

    if (isRange) {
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalSize',
      );
    } else {
      request.response.statusCode = HttpStatus.ok;
    }

    if (request.method == 'HEAD' || contentLength == 0) {
      await request.response.close();
      return;
    }

    try {
      // Request the range from MEGA GFS server
      var gfsReq = http.Request('GET', Uri.parse(gfsUrl));
      gfsReq.headers['Range'] = 'bytes=$start-$end';
      var gfsStream = await gfsReq.send();

      // If GFS URL expired or returned error, refresh URL and retry once
      if (gfsStream.statusCode >= 400) {
        _downloadUrlCache.remove(handle);
        final freshUrl = await client.getDownloadUrl(handle);
        if (freshUrl != null) {
          gfsUrl = freshUrl;
          _downloadUrlCache[handle] = (freshUrl, DateTime.now());
          gfsReq = http.Request('GET', Uri.parse(gfsUrl));
          gfsReq.headers['Range'] = 'bytes=$start-$end';
          gfsStream = await gfsReq.send();
        }
      }

      final isGfsPartial = gfsStream.statusCode == HttpStatus.partialContent;
      var currentByteOffset = isGfsPartial ? start : 0;

      await for (final chunk in gfsStream.stream) {
        final chunkStart = currentByteOffset;
        final chunkEnd = currentByteOffset + chunk.length - 1;
        currentByteOffset += chunk.length;

        if (chunkEnd < start) continue;
        if (chunkStart > end) break;

        final sliceStart = max(0, start - chunkStart);
        final sliceEnd = min(chunk.length, end - chunkStart + 1);
        final actualChunk = (sliceStart > 0 || sliceEnd < chunk.length)
            ? chunk.sublist(sliceStart, sliceEnd)
            : chunk;

        final decryptedChunk = MegaCrypto.decryptCtrChunk(
          ciphertext: Uint8List.fromList(actualChunk),
          key: node.key,
          baseIv: node.iv,
          byteOffset: chunkStart + sliceStart,
        );
        request.response.add(decryptedChunk);
      }
      await request.response.close();
    } catch (e) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _handleCoverRequest(HttpRequest request, String audioHandle) async {
    final res = request.response;
    try {
      final cacheDir = await getTemporaryDirectory();
      final coverDir = Directory('${cacheDir.path}/mega_covers');
      if (!coverDir.existsSync()) {
        await coverDir.create(recursive: true);
      }
      final cacheFile = File('${coverDir.path}/$audioHandle.jpg');
      if (await cacheFile.exists()) {
        final len = await cacheFile.length();
        res.statusCode = HttpStatus.ok;
        res.headers.set(HttpHeaders.contentTypeHeader, 'image/jpeg');
        res.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=604800');
        res.headers.set(HttpHeaders.contentLengthHeader, len.toString());
        if (request.method == 'HEAD') {
          await res.close();
          return;
        }
        await res.addStream(cacheFile.openRead());
        await res.close();
        return;
      }

      // Extract cover via GDriveMetadataParser
      final audioUrl = getStreamUrl(audioHandle);
      var meta = await GDriveMetadataParser.parseMetadata(
        fileUrl: audioUrl,
        extractCoverBytes: true,
      );

      var bytes = meta?.coverBytes;
      var mime = meta?.coverMimeType ?? 'image/jpeg';

      // If cover was not found on this file, check sibling tracks if available
      if (bytes == null || bytes.isEmpty) {
        final resolver = siblingTracksResolver;
        final siblings = resolver != null ? resolver(audioHandle) : const <String>[];
        for (final sId in siblings) {
          if (sId != audioHandle) {
            final sibUrl = getStreamUrl(sId);
            final sMeta = await GDriveMetadataParser.parseMetadata(
              fileUrl: sibUrl,
              extractCoverBytes: true,
            );
            if (sMeta?.coverBytes != null && sMeta!.coverBytes!.isNotEmpty) {
              bytes = sMeta.coverBytes;
              mime = sMeta.coverMimeType ?? 'image/jpeg';
              break;
            }
          }
        }
      }

      if (bytes != null && bytes.isNotEmpty) {
        await cacheFile.writeAsBytes(bytes);
        res.statusCode = HttpStatus.ok;
        res.headers.set(HttpHeaders.contentTypeHeader, mime);
        res.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=604800');
        res.headers.set(HttpHeaders.contentLengthHeader, bytes.length.toString());
        if (request.method == 'HEAD') {
          await res.close();
          return;
        }
        res.add(bytes);
        await res.close();
        return;
      }

      res.statusCode = HttpStatus.notFound;
      await res.close();
    } catch (e) {
      debugPrint('[MegaStreamServer] Error serving cover for $audioHandle: $e');
      try {
        res.statusCode = HttpStatus.notFound;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _handleItemCoverRequest(HttpRequest request, String itemId) async {
    final resolver = coverUrlResolver;
    final resolvedUrl = resolver != null ? resolver(itemId) : null;
    if (resolvedUrl != null && resolvedUrl.isNotEmpty) {
      if (resolvedUrl.startsWith('http://') || resolvedUrl.startsWith('https://')) {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(HttpHeaders.locationHeader, resolvedUrl);
        await request.response.close();
        return;
      }
    }
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<String?> _resolveDownloadUrl(MegaClient client, String handle) async {
    final cached = _downloadUrlCache[handle];
    if (cached != null) {
      final age = DateTime.now().difference(cached.$2);
      if (age.inMinutes < 80) {
        return cached.$1;
      }
    }
    final fresh = await client.getDownloadUrl(handle);
    if (fresh != null) {
      _downloadUrlCache[handle] = (fresh, DateTime.now());
    }
    return fresh;
  }

  String _resolveMimeType(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.m4b') || lower.endsWith('.m4a') || lower.endsWith('.mp4')) {
      return 'audio/mp4';
    }
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.ogg') || lower.endsWith('.opus')) return 'audio/ogg';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'application/octet-stream';
  }
}
