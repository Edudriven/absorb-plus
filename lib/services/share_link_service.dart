import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:share_plus/share_plus.dart';

import 'torrent_service.dart';

/// Builds and decrypts self-contained, AES-256-GCM encrypted share links
/// for Wishlist items, Podcast feeds, and individual Podcast episodes via
/// `https://absorb-share.pages.dev`.
class ShareLinkService {
  ShareLinkService._();

  static const String baseUrl = 'https://absorb-share.pages.dev';
  static const String offlineMessage =
      'You are offline — can\'t share without an internet connection.';
  static String? lastErrorMessage;
  static const String _shareKey = '0MZzWZBo30srvK4RTEDGC6AlElzZRvbAehtBBELMUQ0';
  static const MethodChannel _channel =
      MethodChannel('com.aksgon.myabsorb/share_crypto');

  /// Displays a standard OK dialog when sharing fails (e.g. offline mode).
  static Future<void> showShareErrorDialog(
    BuildContext context, {
    String title = 'Cannot share',
    String? message,
  }) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dCtx) => AlertDialog(
        icon: const Icon(Icons.cloud_off_rounded),
        title: Text(title),
        content: Text(message ?? lastErrorMessage ?? 'Could not create share link.'),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(dCtx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  static bool isWishlistShareUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    if (scheme == 'absorb' && host == 'wishlist') return true;
    if ((scheme == 'https' || scheme == 'http') &&
        host == 'absorb-share.pages.dev' &&
        (uri.path.startsWith('/wishlist') || uri.path.startsWith('/w/'))) {
      return true;
    }
    return false;
  }

  static bool isPodcastShareUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    if (scheme == 'absorb' && host == 'podcast') return true;
    if ((scheme == 'https' || scheme == 'http') &&
        host == 'absorb-share.pages.dev' &&
        (uri.path.startsWith('/podcast') || uri.path.startsWith('/p/'))) {
      return true;
    }
    return false;
  }

  static bool isEpisodeShareUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    if (scheme == 'absorb' && host == 'episode') return true;
    if ((scheme == 'https' || scheme == 'http') &&
        host == 'absorb-share.pages.dev' &&
        (uri.path.startsWith('/episode') || uri.path.startsWith('/e/'))) {
      return true;
    }
    return false;
  }

  static Future<String?> _shortenToken(String mode, String token) async {
    lastErrorMessage = null;
    try {
      final connectivity = await Connectivity().checkConnectivity();
      if (connectivity.length == 1 &&
          connectivity.first == ConnectivityResult.none) {
        lastErrorMessage = offlineMessage;
        return null;
      }
      final resp = await http
          .post(
            Uri.parse('$baseUrl/api/shorten'),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({'m': mode, 'd': token}),
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        lastErrorMessage = 'Could not create share link. Please try again.';
        return null;
      }
      final data = jsonDecode(resp.body);
      if (data is Map<String, dynamic>) {
        final url = data['url'] as String?;
        if (url != null && url.isNotEmpty) return url;
      }
      lastErrorMessage = 'Could not create share link. Please try again.';
    } on SocketException catch (e) {
      debugPrint('[ShareLink] shorten offline: $e');
      lastErrorMessage = offlineMessage;
    } on TimeoutException catch (e) {
      debugPrint('[ShareLink] shorten timeout: $e');
      lastErrorMessage = offlineMessage;
    } on http.ClientException catch (e) {
      debugPrint('[ShareLink] shorten client error: $e');
      lastErrorMessage = offlineMessage;
    } catch (e) {
      debugPrint('[ShareLink] shorten failed: $e');
      lastErrorMessage = 'Could not create share link. Please try again.';
    }
    return null;
  }

  static Future<String?> _resolveTokenFromUri(Uri uri) async {
    final direct = uri.queryParameters['d'];
    if (direct != null && direct.isNotEmpty) return direct;
    if ((uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.toLowerCase() == 'absorb-share.pages.dev') {
      final p = uri.path;
      final isShortLink = p.startsWith('/w/') ||
          p.startsWith('/wishlist/') ||
          p.startsWith('/p/') ||
          p.startsWith('/podcast/') ||
          p.startsWith('/e/') ||
          p.startsWith('/episode/');
      if (isShortLink) {
        try {
          final rawUri = Uri.parse('$baseUrl$p?raw=1');
          final resp =
              await http.get(rawUri).timeout(const Duration(seconds: 10));
          if (resp.statusCode != 200) return null;
          final data = jsonDecode(resp.body);
          if (data is Map<String, dynamic>) {
            final d = data['d'] as String?;
            if (d != null && d.isNotEmpty) return d;
          }
        } catch (e) {
          debugPrint('[ShareLink] fetch short link failed: $e');
        }
      }
    }
    return null;
  }

  static Future<String?> _encryptJson(Map<String, dynamic> payload) async {
    try {
      final rawJson = utf8.encode(jsonEncode(payload));
      final compressed = Uint8List.fromList(gzip.encode(rawJson));
      final encrypted = await _channel.invokeMethod<Uint8List>('encrypt', {
        'secret': _shareKey,
        'data': compressed,
      });
      if (encrypted == null || encrypted.isEmpty) return null;
      return base64UrlEncode(encrypted).replaceAll('=', '');
    } catch (e) {
      debugPrint('[ShareLink] encrypt failed: $e');
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _decryptToken(String token) async {
    if (token.trim().isEmpty) return null;
    try {
      var normalized = token.trim();
      final rem = normalized.length % 4;
      if (rem != 0) normalized += '=' * (4 - rem);
      final cipherBytes = base64Url.decode(normalized);
      final plainBytes = await _channel.invokeMethod<Uint8List>('decrypt', {
        'secret': _shareKey,
        'data': cipherBytes,
      });
      if (plainBytes == null || plainBytes.isEmpty) return null;
      final List<int> decodedBytes =
          (plainBytes.length >= 2 &&
                  plainBytes[0] == 0x1f &&
                  plainBytes[1] == 0x8b)
              ? gzip.decode(plainBytes)
              : plainBytes;
      final parsed = jsonDecode(utf8.decode(decodedBytes));
      return parsed is Map<String, dynamic> ? parsed : null;
    } catch (e) {
      debugPrint('[ShareLink] decrypt failed: $e');
      return null;
    }
  }

  static const String _abbOrigin = 'https://audiobookbay.lu';

  static String _compactDetailsLink(String link) {
    if (link.startsWith(_abbOrigin)) {
      return '@abb:${link.substring(_abbOrigin.length)}';
    }
    return link;
  }

  static String? _expandDetailsLink(String? link) {
    final trimmed = link?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    if (trimmed.startsWith('@abb:')) {
      return '$_abbOrigin${trimmed.substring(5)}';
    }
    return trimmed;
  }

  static String? _compactMagnet(String? magnet) {
    final trimmed = magnet?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final m = RegExp(r'xt=urn:btih:([a-zA-Z0-9]+)', caseSensitive: false)
        .firstMatch(trimmed);
    if (m != null) return 'magnet:?xt=urn:btih:${m.group(1)}';
    return trimmed;
  }

  static Future<String?> buildWishlistUrl(TorrentWishlistItem item) async {
    final hasDetails = item.detailsLink?.isNotEmpty ?? false;
    final payload = <String, dynamic>{
      't': 'w',
      'n': item.title,
      if (item.author?.isNotEmpty ?? false) 'a': item.author,
      if (item.coverUrl?.isNotEmpty ?? false) 'c': item.coverUrl,
      if (hasDetails) 'l': _compactDetailsLink(item.detailsLink!),
      if (!hasDetails && (item.magnetUri?.isNotEmpty ?? false))
        'm': _compactMagnet(item.magnetUri),
      if (item.infoHash?.isNotEmpty ?? false) 'h': item.infoHash,
      if (item.sizeLabel?.isNotEmpty ?? false) 's': item.sizeLabel,
    };
    final token = await _encryptJson(payload);
    if (token == null) return null;
    return await _shortenToken('w', token);
  }

  static Future<TorrentWishlistItem?> parseWishlistUri(Uri uri) async {
    final token = await _resolveTokenFromUri(uri);
    if (token == null || token.isEmpty) return null;
    final map = await _decryptToken(token);
    if (map == null) return null;
    final title = ((map['n'] ?? map['title']) as String? ?? '').trim();
    if (title.isEmpty) return null;
    final detailsLink =
        _expandDetailsLink((map['l'] ?? map['detailsLink']) as String?);
    final magnetUri = ((map['m'] ?? map['magnetUri']) as String?)?.trim();
    final infoHash = ((map['h'] ?? map['infoHash']) as String?)?.trim();
    final id = (detailsLink != null && detailsLink.isNotEmpty)
        ? detailsLink
        : (infoHash != null && infoHash.isNotEmpty)
            ? infoHash.toLowerCase()
            : (magnetUri != null && magnetUri.isNotEmpty)
                ? magnetUri
                : 'shared_${title.toLowerCase().hashCode.abs()}';
    return TorrentWishlistItem(
      id: id,
      title: title,
      author: ((map['a'] ?? map['author']) as String? ?? '').trim(),
      coverUrl: ((map['c'] ?? map['coverUrl']) as String?)?.trim(),
      detailsLink: detailsLink,
      magnetUri: magnetUri,
      infoHash: infoHash,
      sizeLabel: ((map['s'] ?? map['sizeLabel']) as String?)?.trim(),
      addedAt: DateTime.now(),
    );
  }

  static Future<String?> buildPodcastUrl({
    required String title,
    required String feedUrl,
    String author = '',
    String? coverUrl,
  }) async {
    final payload = <String, dynamic>{
      't': 'p',
      'n': title,
      'f': feedUrl,
      if (author.isNotEmpty) 'a': author,
      if (coverUrl != null && coverUrl.isNotEmpty) 'c': coverUrl,
    };
    final token = await _encryptJson(payload);
    if (token == null) return null;
    return await _shortenToken('p', token);
  }

  static Future<Map<String, String>?> parsePodcastUri(Uri uri) async {
    final token = await _resolveTokenFromUri(uri);
    if (token == null || token.isEmpty) return null;
    final map = await _decryptToken(token);
    if (map == null) return null;
    final feedUrl = ((map['f'] ?? map['feedUrl']) as String? ?? '').trim();
    final title = ((map['n'] ?? map['title']) as String? ?? '').trim();
    if (feedUrl.isEmpty || title.isEmpty) return null;
    return {
      'title': title,
      'feedUrl': feedUrl,
      'author': ((map['a'] ?? map['author']) as String? ?? '').trim(),
      'coverUrl': ((map['c'] ?? map['coverUrl']) as String? ?? '').trim(),
    };
  }

  static Future<String?> buildEpisodeUrl({
    required String podcastTitle,
    required String feedUrl,
    required String episodeTitle,
    String? episodeGuid,
    String? audioUrl,
    String? author,
    String? coverUrl,
  }) async {
    final payload = <String, dynamic>{
      't': 'e',
      'n': episodeTitle,
      's': podcastTitle,
      'f': feedUrl,
      if ((episodeGuid ?? '').trim().isNotEmpty) 'g': episodeGuid!.trim(),
      if ((audioUrl ?? '').trim().isNotEmpty) 'u': audioUrl!.trim(),
      if ((author ?? '').trim().isNotEmpty) 'a': author!.trim(),
      if ((coverUrl ?? '').trim().isNotEmpty) 'c': coverUrl!.trim(),
    };
    final token = await _encryptJson(payload);
    if (token == null) return null;
    return await _shortenToken('e', token);
  }

  static Future<Map<String, String>?> parseEpisodeUri(Uri uri) async {
    final token = await _resolveTokenFromUri(uri);
    if (token == null || token.isEmpty) return null;
    final map = await _decryptToken(token);
    if (map == null) return null;
    final feedUrl = ((map['f'] ?? map['feedUrl']) as String? ?? '').trim();
    final episodeTitle =
        ((map['n'] ?? map['title'] ?? map['episodeTitle']) as String? ?? '')
            .trim();
    if (feedUrl.isEmpty || episodeTitle.isEmpty) return null;
    return {
      'podcastTitle':
          ((map['s'] ?? map['podcastTitle'] ?? map['showTitle']) as String? ?? '')
              .trim(),
      'episodeTitle': episodeTitle,
      'feedUrl': feedUrl,
      'episodeGuid':
          ((map['g'] ?? map['episodeGuid'] ?? map['guid']) as String? ?? '')
              .trim(),
      'audioUrl':
          ((map['u'] ?? map['audioUrl']) as String? ?? '').trim(),
      'author': ((map['a'] ?? map['author']) as String? ?? '').trim(),
      'coverUrl': ((map['c'] ?? map['coverUrl']) as String? ?? '').trim(),
    };
  }

  static Future<bool> shareWishlistItem(TorrentWishlistItem item) async {
    final url = await buildWishlistUrl(item);
    if (url == null) return false;
    final author = item.author ?? '';
    final byLine = author.isNotEmpty ? ' by $author' : '';
    final sizeLabel = item.sizeLabel;
    final sizeLine =
        (sizeLabel != null && sizeLabel.isNotEmpty) ? ' ($sizeLabel)' : '';
    await Share.share(
      '${item.title}$byLine$sizeLine\nSave to your Absorb+ Wishlist:\n$url',
      subject: item.title,
    );
    return true;
  }

  static Future<bool> sharePodcast({
    required String title,
    required String feedUrl,
    String author = '',
    String? coverUrl,
  }) async {
    final url = await buildPodcastUrl(
      title: title,
      feedUrl: feedUrl,
      author: author,
      coverUrl: coverUrl,
    );
    if (url == null) return false;
    final byLine = author.isNotEmpty ? ' by $author' : '';
    await Share.share(
      '$title$byLine\nSubscribe in Absorb+:\n$url',
      subject: title,
    );
    return true;
  }

  static Future<bool> shareEpisode({
    required String podcastTitle,
    required String feedUrl,
    required String episodeTitle,
    String? episodeGuid,
    String? audioUrl,
    String? author,
    String? coverUrl,
  }) async {
    final url = await buildEpisodeUrl(
      podcastTitle: podcastTitle,
      feedUrl: feedUrl,
      episodeTitle: episodeTitle,
      episodeGuid: episodeGuid,
      audioUrl: audioUrl,
      author: author,
      coverUrl: coverUrl,
    );
    if (url == null) return false;
    final showLine =
        podcastTitle.isNotEmpty ? '\n$podcastTitle' : '';
    final byLine =
        (author ?? '').trim().isNotEmpty ? ' by ${author!.trim()}' : '';
    await Share.share(
      '$episodeTitle$showLine$byLine\nListen in Absorb+:\n$url',
      subject: episodeTitle,
    );
    return true;
  }
}
