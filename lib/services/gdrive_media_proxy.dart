import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gdrive_metadata_parser.dart';

/// Where the proxy gets a working Google Drive OAuth access token.
abstract class GDriveTokenSource {
  Future<String?> currentAccessToken();
  Future<String?> tokenAfterRejection();
}

/// Loopback HTTP proxy for Google Drive media streaming.
///
/// Google Drive requires an Authorization: Bearer <token> header and tokens
/// expire every 60 minutes. Players (ExoPlayer via just_audio) and image loaders
/// stream from standard HTTP URLs and cannot refresh OAuth headers.
/// This proxy listens on 127.0.0.1, injects the Bearer token, forwards HTTP Range
/// requests for seamless seeking, and handles token expiration automatically.
class GDriveMediaProxy {
  GDriveMediaProxy._();
  static final GDriveMediaProxy instance = GDriveMediaProxy._();

  static const _portKey = 'gdrive_proxy_port';
  static const _secretKey = 'gdrive_proxy_secret';

  HttpServer? _server;
  Future<void>? _starting;
  int _port = 0;
  String _secret = '';
  GDriveTokenSource? _source;
  HttpClient? _client;
  String? Function(String itemId)? coverUrlResolver;
  List<String> Function(String fileId)? siblingTracksResolver;

  bool get isReady => _port > 0 && _secret.isNotEmpty;

  void attach(GDriveTokenSource source) => _source = source;

  String get _prefix => 'http://127.0.0.1:$_port/$_secret';

  /// Proxy URL for streaming a Google Drive file by ID.
  String urlForFile(String fileId, {String? filename}) {
    if (filename != null && filename.isNotEmpty) {
      final safeName = filename.replaceAll('/', '_');
      return '$_prefix/files/$fileId/${Uri.encodeComponent(safeName)}';
    }
    return '$_prefix/files/$fileId';
  }

  /// Proxy URL for serving an embedded or extracted cover by audio file ID.
  String urlForCover(String audioFileId) {
    return '$_prefix/covers/$audioFileId';
  }

  bool owns(String url) => isReady && url.startsWith(_prefix);

  Future<void> ensureRunning() {
    return _starting ??= _ensure().whenComplete(() => _starting = null);
  }

  Future<void> _ensure() async {
    final server = _server;
    if (server != null) {
      if (await _portAnswers(_port, _secret)) return;
      debugPrint('[GDriveProxy] Not answering on $_port, rebinding');
      _server = null;
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    await _start();
  }

  Future<void> _start() async {
    final prefs = await SharedPreferences.getInstance();
    var secret = prefs.getString(_secretKey);
    if (secret == null || secret.length < 16) {
      final rng = Random.secure();
      secret = List.generate(24, (_) => rng.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      await prefs.setString(_secretKey, secret);
    }
    _secret = secret;

    final savedPort = prefs.getInt(_portKey) ?? 0;
    HttpServer? server;
    if (savedPort > 0) {
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, savedPort);
      } on SocketException catch (e) {
        if (await _portAnswers(savedPort, secret)) {
          _port = savedPort;
          debugPrint('[GDriveProxy] Port $savedPort already served');
          return;
        }
        debugPrint('[GDriveProxy] Port $savedPort busy ($e), picking another');
      }
    }
    server ??= await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (server.port != savedPort) await prefs.setInt(_portKey, server.port);
    _port = server.port;
    _server = server;
    server.listen(
      _handle,
      onError: (Object e) => debugPrint('[GDriveProxy] Server error: $e'),
      onDone: () {
        if (identical(_server, server)) _server = null;
        debugPrint('[GDriveProxy] Server closed');
      },
    );
    debugPrint('[GDriveProxy] Listening on 127.0.0.1:$_port');
  }

  Future<bool> _portAnswers(int port, String secret) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final req = await client.get('127.0.0.1', port, '/$secret/__ping');
      final res = await req.close().timeout(const Duration(seconds: 1));
      await res.drain<void>();
      return res.statusCode == 204;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  HttpClient get _http {
    return _client ??= HttpClient()
      ..autoUncompress = false
      ..maxConnectionsPerHost = 40
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 30);
  }

  static const _forwardRequestHeaders = [
    HttpHeaders.rangeHeader,
    HttpHeaders.ifRangeHeader,
    HttpHeaders.ifNoneMatchHeader,
    HttpHeaders.ifModifiedSinceHeader,
    HttpHeaders.acceptHeader,
  ];

  static const _forwardResponseHeaders = [
    HttpHeaders.contentTypeHeader,
    HttpHeaders.contentLengthHeader,
    HttpHeaders.contentRangeHeader,
    HttpHeaders.acceptRangesHeader,
    HttpHeaders.etagHeader,
    HttpHeaders.lastModifiedHeader,
    HttpHeaders.cacheControlHeader,
    'content-disposition',
  ];

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final path = req.uri.path;
    if (!path.startsWith('/$_secret/')) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final relativePath = path.substring(_secret.length + 1);
    if (relativePath == '/__ping') {
      res.statusCode = HttpStatus.noContent;
      await res.close();
      return;
    }
    if (req.method != 'GET' && req.method != 'HEAD') {
      res.statusCode = HttpStatus.methodNotAllowed;
      await res.close();
      return;
    }
    final source = _source;
    if (source == null) {
      res.statusCode = HttpStatus.serviceUnavailable;
      await res.close();
      return;
    }

    // Route /covers/<audioFileId> to embedded cover handler
    if (relativePath.startsWith('/covers/')) {
      final fileId = relativePath.substring('/covers/'.length);
      await _handleCoverRequest(req, fileId);
      return;
    }

    // Route /items/<itemId>/cover to item cover resolver
    if (relativePath.startsWith('/items/') && relativePath.endsWith('/cover')) {
      final itemId = relativePath.substring(
        '/items/'.length,
        relativePath.length - '/cover'.length,
      );
      await _handleItemCoverRequest(req, itemId);
      return;
    }

    // Expecting /files/<fileId> or /files/<fileId>/<filename>
    if (!relativePath.startsWith('/files/')) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final afterFiles = relativePath.substring('/files/'.length);
    final slashIdx = afterFiles.indexOf('/');
    final fileId =
        slashIdx == -1 ? afterFiles : afterFiles.substring(0, slashIdx);
    final filename = slashIdx == -1
        ? null
        : Uri.decodeComponent(afterFiles.substring(slashIdx + 1));
    await _forwardFileRequest(req, fileId, filename: filename);
  }

  Future<void> _handleItemCoverRequest(HttpRequest req, String itemId) async {
    final resolver = coverUrlResolver;
    var resolvedUrl = resolver != null ? resolver(itemId) : null;

    if (resolvedUrl == null || resolvedUrl.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final libsRaw = prefs.getString('gdrive_saved_libraries');
        if (libsRaw != null) {
          final libs = jsonDecode(libsRaw) as List<dynamic>;
          for (final lib in libs) {
            final libId = lib['id'] as String;
            final booksJson = prefs.getString('gdrive_cached_books_$libId');
            if (booksJson != null) {
              final books = jsonDecode(booksJson) as List<dynamic>;
              for (final b in books) {
                if (b['id'] == itemId) {
                  final covId = b['coverFileId'] as String?;
                  if (covId != null && covId.isNotEmpty) {
                    resolvedUrl = urlForFile(covId);
                  } else {
                    final trks = b['tracks'] as List<dynamic>?;
                    if (trks != null && trks.isNotEmpty) {
                      final fId = trks.first['fileId'] as String?;
                      if (fId != null && fId.isNotEmpty) {
                        resolvedUrl = urlForCover(fId);
                      }
                    }
                  }
                  break;
                }
              }
            }
            if (resolvedUrl != null && resolvedUrl.isNotEmpty) break;
          }
        }
      } catch (_) {}
    }

    if (resolvedUrl == null || resolvedUrl.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final uri = Uri.parse(resolvedUrl);
    final segments = uri.pathSegments;
    if (segments.contains('covers')) {
      final coversIdx = segments.indexOf('covers');
      final audioFileId = coversIdx + 1 < segments.length ? segments[coversIdx + 1] : segments.last;
      await _handleCoverRequest(req, audioFileId);
    } else if (segments.contains('files')) {
      final filesIdx = segments.indexOf('files');
      final fileId = filesIdx + 1 < segments.length ? segments[filesIdx + 1] : segments.last;
      final filename = filesIdx + 2 < segments.length ? Uri.decodeComponent(segments[filesIdx + 2]) : null;
      await _forwardFileRequest(req, fileId, filename: filename);
    } else if (uri.scheme == 'http' || uri.scheme == 'https') {
      req.response.statusCode = HttpStatus.found;
      req.response.headers.set(HttpHeaders.locationHeader, resolvedUrl);
      await req.response.close();
    } else {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    }
  }

  Future<void> _forwardFileRequest(
    HttpRequest req,
    String fileId, {
    String? filename,
  }) async {
    final res = req.response;
    final source = _source;
    if (source == null) {
      res.statusCode = HttpStatus.serviceUnavailable;
      await res.close();
      return;
    }

    final upstreamUri = Uri.parse(
      'https://www.googleapis.com/drive/v3/files/$fileId?alt=media&supportsAllDrives=true&acknowledgeAbuse=true',
    );

    HttpClientRequest? upstreamReq;
    try {
      var token = await source.currentAccessToken();
      upstreamReq = await _open(req, upstreamUri, token);
      var upstreamRes = await upstreamReq.close();
      if (upstreamRes.statusCode == HttpStatus.unauthorized ||
          (upstreamRes.statusCode == HttpStatus.forbidden && token != null)) {
        await upstreamRes.drain<void>().catchError((_) {});
        token = await source.tokenAfterRejection();
        if (token != null) {
          upstreamReq = await _open(req, upstreamUri, token);
          upstreamRes = await upstreamReq.close();
        }
      }

      res.statusCode = upstreamRes.statusCode;
      for (final name in _forwardResponseHeaders) {
        final value = upstreamRes.headers.value(name);
        if (value != null) res.headers.set(name, value);
      }

      // If content-type is missing or generic octet-stream, infer from filename
      final curType = res.headers.value(HttpHeaders.contentTypeHeader);
      if (curType == null ||
          curType.isEmpty ||
          curType.contains('application/octet-stream') ||
          curType.contains('application/x-download')) {
        final fn = filename?.toLowerCase() ?? '';
        if (fn.endsWith('.mp3')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/mpeg');
        } else if (fn.endsWith('.m4b') ||
            fn.endsWith('.m4a') ||
            fn.endsWith('.mp4')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        } else if (fn.endsWith('.flac')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/flac');
        } else if (fn.endsWith('.opus') || fn.endsWith('.ogg')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/ogg');
        } else if (fn.endsWith('.aac')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/aac');
        } else if (fn.endsWith('.wav')) {
          res.headers.set(HttpHeaders.contentTypeHeader, 'audio/wav');
        }
      }

      // Ensure range requests report Accept-Ranges
      if (res.headers.value(HttpHeaders.acceptRangesHeader) == null) {
        res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      }

      if (upstreamRes.statusCode >= 400) {
        debugPrint(
            '[GDriveProxy] ${upstreamRes.statusCode} for file $fileId ($filename)');
      }
      if (req.method == 'HEAD') {
        await upstreamRes.drain<void>().catchError((_) {});
        await res.close();
        return;
      }
      try {
        await res.addStream(upstreamRes);
        await res.close();
      } catch (_) {
        // Player disconnected/seeked away
        try {
          (await upstreamRes.detachSocket()).destroy();
        } catch (_) {
          upstreamReq.abort();
        }
      }
    } catch (e) {
      debugPrint('[GDriveProxy] Upstream failed for file $fileId: $e');
      try {
        upstreamReq?.abort();
      } catch (_) {}
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _handleCoverRequest(HttpRequest req, String fileId) async {
    final res = req.response;
    try {
      final cacheDir = await getTemporaryDirectory();
      final coverDir = Directory('${cacheDir.path}/gdrive_covers');
      if (!coverDir.existsSync()) {
        await coverDir.create(recursive: true);
      }
      final cacheFile = File('${coverDir.path}/$fileId.jpg');
      if (await cacheFile.exists()) {
        res.statusCode = HttpStatus.ok;
        res.headers.set(HttpHeaders.contentTypeHeader, 'image/jpeg');
        res.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=604800');
        res.headers.set(HttpHeaders.contentLengthHeader, await cacheFile.length());
        if (req.method == 'HEAD') {
          await res.close();
          return;
        }
        await res.addStream(cacheFile.openRead());
        await res.close();
        return;
      }

      // Extract cover via GDriveMetadataParser
      final audioUrl = urlForFile(fileId);
      var meta = await GDriveMetadataParser.parseMetadata(
        fileUrl: audioUrl,
        extractCoverBytes: true,
      );

      var bytes = meta?.coverBytes;
      var mime = meta?.coverMimeType ?? 'image/jpeg';

      // If cover was not found on this fileId, check if it belongs to a multi-track book
      // and check the other tracks for an embedded APIC/covr tag
      if (bytes == null || bytes.isEmpty) {
        final resolver = siblingTracksResolver;
        final trackIds = resolver != null ? resolver(fileId) : const <String>[];
        for (final tId in trackIds) {
          if (tId != fileId) {
            final trackUrl = urlForFile(tId);
            final tMeta = await GDriveMetadataParser.parseMetadata(
              fileUrl: trackUrl,
              extractCoverBytes: true,
            );
            if (tMeta?.coverBytes != null && tMeta!.coverBytes!.isNotEmpty) {
              bytes = tMeta.coverBytes;
              mime = tMeta.coverMimeType ?? 'image/jpeg';
              break;
            }
          }
        }
      }

      if (bytes != null && bytes.isNotEmpty) {
        try {
          await cacheFile.writeAsBytes(bytes);
        } catch (e) {
          debugPrint('[GDriveProxy] Failed to write cover cache: $e');
        }

        res.statusCode = HttpStatus.ok;
        res.headers.set(HttpHeaders.contentTypeHeader, mime);
        res.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=604800');
        res.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
        if (req.method == 'HEAD') {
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
      debugPrint('[GDriveProxy] Cover error for $fileId: $e');
      try {
        res.statusCode = HttpStatus.internalServerError;
        await res.close();
      } catch (_) {}
    }
  }

  Future<HttpClientRequest> _open(
    HttpRequest clientReq,
    Uri upstream,
    String? token,
  ) async {
    final upstreamReq = await _http.openUrl(clientReq.method, upstream);
    if (token != null && token.isNotEmpty) {
      upstreamReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    // Ensure Google Drive sends raw uncompressed bytes since _http has autoUncompress = false.
    upstreamReq.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    for (final name in _forwardRequestHeaders) {
      final value = clientReq.headers.value(name);
      if (value != null) upstreamReq.headers.set(name, value);
    }
    return upstreamReq;
  }
}
