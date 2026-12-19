import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

/// One result card from the AudiobookBay search listing page.
class AbbSearchResult {
  const AbbSearchResult({
    required this.title,
    required this.link,
    required this.coverUrl,
    required this.language,
    required this.postDate,
    required this.format,
    required this.bitrate,
    required this.fileSize,
    this.uploader,
    this.uploaderUrl,
    this.category,
  });

  final String title;

  /// Absolute URL of the book detail page.
  final String link;

  final String? coverUrl;
  final String language;
  final String postDate;
  final String format;
  final String bitrate;
  final String fileSize;
  final String? uploader;
  final String? uploaderUrl;
  final String? category;

  @override
  String toString() =>
      'AbbSearchResult(title: $title, link: $link, format: $format)';
}

/// Parsed details from an AudiobookBay book detail page.
class AbbMagnetDetails {
  const AbbMagnetDetails({
    required this.infoHash,
    required this.trackers,
    required this.magnetUri,
    this.author,
    this.narrators,
    this.uploader,
    this.uploaderUrl,
    this.abridged,
  });

  /// 40-character hex SHA-1 info hash.
  final String infoHash;

  /// All tracker URLs found (or the public fallback list).
  final List<String> trackers;

  /// Fully constructed `magnet:` URI.
  final String magnetUri;

  final String? author;
  final String? narrators;
  final String? uploader;
  final String? uploaderUrl;
  final String? abridged;

  @override
  String toString() => 'AbbMagnetDetails(infoHash: $infoHash)';
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Searches AudiobookBay and parses detail pages for magnet URIs.
///
/// The ABB hostname is persisted in [SharedPreferences] under
/// [_hostnameKey] and defaults to `audiobookbay.lu`.
class AudiobookBayService {
  AudiobookBayService({http.Client? httpClient})
      : _client = httpClient ?? http.Client();

  static const _hostnameKey = 'abb_hostname';
  static const _defaultHostname = 'audiobookbay.lu';
  static const _historyKey = 'internet_search_history_v1';
  static const int maxHistoryItems = 10;

  static const _headers = {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/115.0.0.0 Safari/537.36',
  };

  /// Public fallback tracker list (used when a detail page lists none).
  static const List<String> _fallbackTrackers = [
    'udp://tracker.openbittorrent.com:80',
    'udp://opentor.org:2710',
    'udp://tracker.ccc.de:80',
    'udp://tracker.blackunicorn.xyz:6969',
    'udp://tracker.coppersurfer.tk:6969',
    'udp://tracker.leechers-paradise.org:6969',
  ];

  final http.Client _client;

  // -------------------------------------------------------------------------
  // Hostname persistence
  // -------------------------------------------------------------------------

  /// Returns the saved hostname or the default.
  static Future<String> getHostname() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_hostnameKey)?.trim();
    return (saved != null && saved.isNotEmpty) ? saved : _defaultHostname;
  }

  /// Returns the user-overridden hostname, or `null` when using the default.
  static Future<String?> getCustomHostname() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_hostnameKey)?.trim();
    return (saved != null && saved.isNotEmpty) ? saved : null;
  }

  /// Persists [hostname] so all future calls use it (empty clears override).
  static Future<void> setHostname(String hostname) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = hostname.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_hostnameKey);
    } else {
      await prefs.setString(_hostnameKey, trimmed);
    }
  }

  // -------------------------------------------------------------------------
  // Search history (max 10)
  // -------------------------------------------------------------------------

  static Future<List<String>> getSearchHistory() async {
    final prefs = await SharedPreferences.getInstance();
    return List<String>.from(prefs.getStringList(_historyKey) ?? const []);
  }

  static Future<List<String>> addSearchHistory(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return getSearchHistory();
    final prefs = await SharedPreferences.getInstance();
    final list = List<String>.from(prefs.getStringList(_historyKey) ?? const []);
    list.removeWhere((q) => q.toLowerCase() == trimmed.toLowerCase());
    list.insert(0, trimmed);
    if (list.length > maxHistoryItems) {
      list.removeRange(maxHistoryItems, list.length);
    }
    await prefs.setStringList(_historyKey, list);
    return list;
  }

  static Future<List<String>> removeSearchHistoryItem(String query) async {
    final prefs = await SharedPreferences.getInstance();
    final list = List<String>.from(prefs.getStringList(_historyKey) ?? const []);
    list.removeWhere((q) => q.toLowerCase() == query.trim().toLowerCase());
    await prefs.setStringList(_historyKey, list);
    return list;
  }

  static Future<void> clearSearchHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_historyKey);
  }

  // -------------------------------------------------------------------------
  // Search
  // -------------------------------------------------------------------------

  /// Fetches one page of search results for [query].
  ///
  /// [page] is 1-based (default 1). Returns an empty list when the page
  /// contains no post cards.
  Future<List<AbbSearchResult>> search(
    String query, {
    int page = 1,
  }) async {
    final hostname = await getHostname();
    final encoded = Uri.encodeQueryComponent(query.toLowerCase());
    final url = Uri.parse(
      'https://$hostname/page/$page/?s=${encoded.replaceAll('+', '+')}',
    );

    final response = await _client.get(url, headers: _headers);
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Search returned HTTP ${response.statusCode}',
      );
    }

    return _parseSearchPage(response.body, hostname);
  }

  /// Converts a search/detail exception into a user-friendly message without
  /// exposing internal hostnames or raw exception class names.
  static String friendlyError(Object error) {
    final msg = error.toString();
    final httpMatch = RegExp(r'HTTP\s+(\d{3})').firstMatch(msg);
    if (httpMatch != null) {
      final code = int.tryParse(httpMatch.group(1) ?? '') ?? 0;
      if (code >= 500) {
        return 'Search service is temporarily unavailable (HTTP $code). Please try again later or configure a mirror host.';
      }
      return 'Search request failed (HTTP $code). Please try again.';
    }
    if (msg.contains('SocketException') ||
        msg.contains('TimeoutException') ||
        msg.contains('HandshakeException') ||
        msg.contains('Failed host lookup')) {
      return 'Could not reach search service. Check your connection or configure a mirror host.';
    }
    return 'Search failed. Please try again.';
  }

  // -------------------------------------------------------------------------
  // Detail / magnet extraction
  // -------------------------------------------------------------------------

  /// Fetches [detailsUrl] and returns the parsed magnet details.
  ///
  /// Throws [http.ClientException] when the page cannot be fetched, and
  /// [FormatException] when the info hash is not found on the page.
  Future<AbbMagnetDetails> extractMagnetDetails(String detailsUrl) async {
    final url = Uri.parse(detailsUrl);
    final response = await _client.get(url, headers: _headers);
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Detail page returned HTTP ${response.statusCode}',
      );
    }
    return parseDetailPage(response.body, hostname: url.host);
  }

  // -------------------------------------------------------------------------
  // Parsing helpers (package-private so the unit tests can call them directly
  // without network access)
  // -------------------------------------------------------------------------

  /// Parses a raw ABB search-results HTML page into a list of results.
  List<AbbSearchResult> _parseSearchPage(String html, String hostname) {
    final document = html_parser.parse(html);
    final posts = document.querySelectorAll('.post');
    final results = <AbbSearchResult>[];

    for (final post in posts) {
      try {
        final titleAnchor = post.querySelector('.postTitle > h2 > a');
        if (titleAnchor == null) continue;

        final title = titleAnchor.text.trim();
        final href = titleAnchor.attributes['href'] ?? '';
        final link = href.startsWith('http')
            ? href
            : 'https://$hostname$href';

        final imgEl = post.querySelector('img');
        final coverUrl = imgEl?.attributes['src'];

        final postInfoEl = post.querySelector('.postInfo');
        final postInfoText = postInfoEl?.text ?? '';

        final langMatch =
            RegExp(r'Language:\s*(.*?)(?:\s*Keywords:|$)', dotAll: true)
                .firstMatch(postInfoText);
        final language = langMatch?.group(1)?.trim() ?? 'N/A';

        final catMatch =
            RegExp(r'Category:\s*(.*?)(?:\s*Language:|$)', dotAll: true)
                .firstMatch(postInfoText);
        final category = catMatch?.group(1)?.replaceAll(RegExp(r'\s+'), ' ').trim();

        // Parse "Shared by:<a href="...">Uploader</a>" if present.
        String? uploader;
        String? uploaderUrl;
        for (final p in post.querySelectorAll('.postContent p')) {
          if (p.text.contains('Shared by:')) {
            final a = p.querySelector('a');
            if (a != null && a.text.trim().isNotEmpty) {
              uploader = a.text.trim();
              final uHref = a.attributes['href'] ?? '';
              if (uHref.isNotEmpty) {
                uploaderUrl = uHref.startsWith('http')
                    ? uHref
                    : 'https://$hostname$uHref';
              }
            }
            break;
          }
        }

        final detailsP = post.querySelector(
          ".postContent p[style*='text-align:center']",
        );

        String postDate = 'N/A';
        String format = 'N/A';
        String bitrate = 'N/A';
        String fileSize = 'N/A';

        if (detailsP != null) {
          final detailsHtml = detailsP.outerHtml;

          final dateMatch =
              RegExp(r'Posted:\s*([^\n\r<]+)').firstMatch(detailsHtml);
          postDate = dateMatch?.group(1)?.trim() ?? 'N/A';

          final formatMatch =
              RegExp(r'Format:\s*<span[^>]*>([^<]+)</span>')
                  .firstMatch(detailsHtml);
          format = formatMatch?.group(1)?.trim() ?? 'N/A';

          final bitrateMatch =
              RegExp(r'Bitrate:\s*<span[^>]*>([^<]+)</span>')
                  .firstMatch(detailsHtml);
          bitrate = bitrateMatch?.group(1)?.trim() ?? 'N/A';

          final fileSizeMatch = RegExp(
            r'File Size:\s*<span[^>]*>([^<]+)</span>\s*([^<]+)',
          ).firstMatch(detailsHtml);
          if (fileSizeMatch != null) {
            fileSize =
                '${fileSizeMatch.group(1)!.trim()} ${fileSizeMatch.group(2)!.trim()}';
          }
        }

        results.add(AbbSearchResult(
          title: title,
          link: link,
          coverUrl: coverUrl,
          language: language,
          postDate: postDate,
          format: format,
          bitrate: bitrate,
          fileSize: fileSize,
          uploader: uploader,
          uploaderUrl: uploaderUrl,
          category: (category != null && category.isNotEmpty) ? category : null,
        ));
      } catch (_) {
        // Skip malformed posts, mirroring the Python reference.
        continue;
      }
    }

    return results;
  }

  /// Parses a raw ABB detail-page HTML string.
  ///
  /// Exposed as a non-private static so unit tests can pass fixture HTML
  /// without hitting the network.
  static AbbMagnetDetails parseDetailPage(String html, {String? hostname}) {
    final document = html_parser.parse(html);

    // --- Info Hash ---
    // The page renders a table with a <td> whose text is "Info Hash:" (or
    // "Info Hash") and the next sibling <td> holds the hash value.
    Element? infoHashLabel;
    for (final td in document.querySelectorAll('td')) {
      final normalized = td.text.replaceAll(':', '').trim().toLowerCase();
      if (normalized == 'info hash') {
        infoHashLabel = td;
        break;
      }
    }
    if (infoHashLabel == null) {
      throw const FormatException('Info Hash not found on the detail page');
    }

    // Find the next sibling <td> in the same <tr>.
    final infoHash = _nextSiblingTd(infoHashLabel)?.text.trim() ?? '';
    if (infoHash.isEmpty) {
      throw const FormatException('Info Hash cell is empty');
    }

    // --- Rich Metadata (Author, Narrators, Abridged, Uploader) ---
    final author = document
        .querySelectorAll('span.author')
        .map((e) => e.text.trim())
        .where((s) => s.isNotEmpty)
        .join(', ');
    final narrators = document
        .querySelectorAll('span.narrator')
        .map((e) => e.text.trim())
        .where((s) => s.isNotEmpty)
        .join(', ');
    final abridged = document.querySelector('span.is_abridged')?.text.trim();

    String? uploader;
    String? uploaderUrl;
    for (final p in document.querySelectorAll('p')) {
      if (p.text.contains('Shared by:')) {
        final a = p.querySelector('a');
        if (a != null && a.text.trim().isNotEmpty) {
          uploader = a.text.trim();
          final uHref = a.attributes['href'] ?? '';
          if (uHref.isNotEmpty) {
            uploaderUrl = uHref.startsWith('http')
                ? uHref
                : (hostname != null ? 'https://$hostname$uHref' : uHref);
          }
        }
        break;
      }
    }

    // --- Trackers ---
    final trackers = <String>[];
    for (final td in document.querySelectorAll('td')) {
      final text = td.text.trim();
      if (text.startsWith('udp://') || text.startsWith('http://')) {
        trackers.add(text);
      }
    }

    final effectiveTrackers =
        trackers.isNotEmpty ? trackers : List<String>.from(_fallbackTrackers);

    // --- Magnet URI ---
    final trParts = effectiveTrackers
        .map((t) => 'tr=${Uri.encodeComponent(t)}')
        .join('&');
    final magnetUri = 'magnet:?xt=urn:btih:$infoHash&$trParts';

    return AbbMagnetDetails(
      infoHash: infoHash,
      trackers: effectiveTrackers,
      magnetUri: magnetUri,
      author: author.isNotEmpty ? author : null,
      narrators: narrators.isNotEmpty ? narrators : null,
      uploader: uploader,
      uploaderUrl: uploaderUrl,
      abridged: (abridged != null && abridged.isNotEmpty) ? abridged : null,
    );
  }

  // -------------------------------------------------------------------------
  // Utilities
  // -------------------------------------------------------------------------

  /// Returns the first <td> sibling that follows [td] in its parent <tr>.
  static Element? _nextSiblingTd(Element td) {
    final parent = td.parent;
    if (parent == null) return null;
    bool found = false;
    for (final child in parent.children) {
      if (found && child.localName == 'td') return child;
      if (child == td) found = true;
    }
    return null;
  }

  void dispose() => _client.close();
}
