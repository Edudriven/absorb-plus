import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'onedrive_client.dart';

/// In-process local loopback HTTP streaming proxy for OneDrive audio files and covers.
/// Listens on `http://127.0.0.1:{port}/stream/{fileId}` and
/// `http://127.0.0.1:{port}/covers/{fileId}`.
class OneDriveStreamServer {
  static final OneDriveStreamServer instance = OneDriveStreamServer._();
  OneDriveStreamServer._();

  static const String _portKey = 'onedrive_proxy_port';

  HttpServer? _server;
  int _port = 0;
  OneDriveClient? _client;

  int get port => _port;
  bool get isRunning => _server != null && _port > 0;

  /// Starts the local HTTP streaming server if not already running.
  Future<int> start(OneDriveClient client) async {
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
        onError: (e) => debugPrint('[OneDriveStreamServer] Server error: $e'),
        onDone: () {
          if (identical(_server, server)) {
            _server = null;
          }
        },
      );
      debugPrint('[OneDriveStreamServer] Started local stream proxy on port $_port');
      return _port;
    } catch (e) {
      debugPrint('[OneDriveStreamServer] Failed to bind server: $e');
      return 0;
    }
  }

  /// Stops the local streaming server.
  Future<void> stop() async {
    final s = _server;
    _server = null;
    _port = 0;
    await s?.close(force: true);
    debugPrint('[OneDriveStreamServer] Stopped local stream proxy');
  }

  /// Returns the localhost streaming URL for a given OneDrive file ID.
  String getStreamUrl(String fileId) {
    return 'http://127.0.0.1:$_port/stream/$fileId';
  }

  /// Returns the localhost cover URL for a given OneDrive file ID.
  String getCoverUrl(String fileId) {
    return 'http://127.0.0.1:$_port/covers/$fileId';
  }

  /// Rewrites an older localhost streaming URL to point to the current server port.
  String rewriteStreamUrl(String url) {
    if (_port <= 0 || url.isEmpty) return url;
    return url.replaceAll(RegExp(r'http://127\.0\.0\.1:\d+'), 'http://127.0.0.1:$_port');
  }

  @visibleForTesting
  void setPortForTesting(int port) {
    _port = port;
  }

  Future<bool> _portAnswers(int p) async {
    if (p <= 0) return false;
    try {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, p,
          timeout: const Duration(milliseconds: 300));
      await s.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final uri = request.uri;
    final path = uri.path;

    if (path.startsWith('/stream/')) {
      final fileId = path.substring('/stream/'.length);
      await _streamAudio(request, fileId);
    } else if (path.startsWith('/covers/')) {
      final fileId = path.substring('/covers/'.length);
      await _serveCover(request, fileId);
    } else {
      request.response
        ..statusCode = HttpStatus.notFound
        ..write('Not found');
      await request.response.close();
    }
  }

  Future<void> _streamAudio(HttpRequest request, String fileId) async {
    final client = _client ?? OneDriveClient.instance;
    final token = client.accessToken;
    if (token == null || token.isEmpty) {
      request.response
        ..statusCode = HttpStatus.unauthorized
        ..write('Unauthorized');
      await request.response.close();
      return;
    }

    try {
      // Forward incoming Range headers for seeking support
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final node = await client.getNode(fileId);
      final downloadUrl = node?.downloadUrl;

      final targetUri = downloadUrl != null
          ? Uri.parse(downloadUrl)
          : Uri.parse('https://graph.microsoft.com/v1.0/me/drive/items/$fileId/content');

      final req = http.Request('GET', targetUri);
      if (downloadUrl == null) {
        req.headers['Authorization'] = 'Bearer $token';
      }
      if (rangeHeader != null) {
        req.headers[HttpHeaders.rangeHeader] = rangeHeader;
      }

      final streamedResponse = await req.send();

      request.response.statusCode = streamedResponse.statusCode;
      streamedResponse.headers.forEach((name, value) {
        final lower = name.toLowerCase();
        if (lower == 'content-type' ||
            lower == 'content-length' ||
            lower == 'content-range' ||
            lower == 'accept-ranges') {
          request.response.headers.set(name, value);
        }
      });
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

      await streamedResponse.stream.pipe(request.response);
    } catch (e) {
      debugPrint('[OneDriveStreamServer] Streaming error for $fileId: $e');
      try {
        request.response
          ..statusCode = HttpStatus.internalServerError
          ..write('Streaming error');
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _serveCover(HttpRequest request, String fileId) async {
    final client = _client ?? OneDriveClient.instance;
    try {
      final bytes = await client.downloadFile(fileId);
      if (bytes != null && bytes.isNotEmpty) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType('image', 'jpeg')
          ..headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=86400')
          ..add(bytes);
        await request.response.close();
        return;
      }
    } catch (e) {
      debugPrint('[OneDriveStreamServer] Error serving cover $fileId: $e');
    }

    request.response
      ..statusCode = HttpStatus.notFound
      ..write('Cover not found');
    await request.response.close();
  }
}
