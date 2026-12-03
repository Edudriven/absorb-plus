import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Resolves, disambiguates, and caches author portrait URLs and metadata
/// overrides for Direct Cloud backends (Google Drive, OneDrive, MEGA).
///
/// Lookup pipeline (prevents name-overlap mismatches with non-authors):
/// 1. Custom user override / explicit removal
/// 2. OpenLibrary Authors API (`search/authors.json` + `/authors/<OLID>.json`)
///    -> exact `wikidata` QID, `isni`, `amazon` ASIN, and `photos`
/// 3. Wikidata entity (`Special:EntityData/<QID>.json` or ISNI `P213` lookup)
///    -> Wikipedia `enwiki` summary thumbnail or Commons `P18` portrait
/// 4. OpenLibrary author photo (`covers.openlibrary.org/a/id/<id>-M.jpg`)
/// 5. Wikidata author-verified search (`wbsearchentities` + `wbgetentities`
///    filtered by author occupation `P106` or authority ID `P213`/`P648`/`P2963`)
/// 6. Wikipedia author-qualified search (`<name> author`) with extract/description
///    keyword verification
class AuthorImageService {
  AuthorImageService._({http.Client? client})
      : _client = client ?? http.Client();

  @visibleForTesting
  AuthorImageService.withClient(http.Client client) : _client = client;

  static final AuthorImageService instance = AuthorImageService._();

  static const _prefsPrefix = 'author_img_v4_';
  static const _overridePrefix = 'author_img_override_v1_';
  static const _metaOverridePrefix = 'author_meta_override_v1_';
  static const _removedSentinel = '__removed__';
  static const _negativePrefix = 'none|';
  static const _negativeTtlMs = 7 * 24 * 60 * 60 * 1000; // 7 days
  static const _headers = {
    'User-Agent': 'Absorb/1.0 (Audiobook Player; author portrait lookup)',
    'Accept': 'application/json',
  };

  static const _authorOccupationIds = {
    'Q36180', // writer
    'Q6625963', // novelist
    'Q482980', // author
    'Q49757', // poet
    'Q1930187', // journalist
    'Q28389', // screenwriter
    'Q201788', // historian
    'Q4853732', // children's writer
    'Q18814623', // autobiographer
    'Q214917', // playwright
    'Q11774202', // essayist
    'Q3621491', // biographer
    'Q1028181', // painter? No, keep strictly literary
    'Q15980158', // non-fiction writer
    'Q18844224', // science fiction writer
  };

  static final _authorKeywordRe = RegExp(
    r'\b(author|writer|novelist|poet|journalist|playwright|essayist|biographer|historian|wrote|books|audiobook|fiction|published|trilogy|series)\b',
    caseSensitive: false,
  );

  final http.Client _client;
  final Map<String, String?> _memCache = {};
  final Map<String, Future<String?>> _inFlight = {};

  /// Incremented whenever an author's custom image or metadata override changes
  /// so mounted avatar widgets refresh immediately.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Normalizes an author name for cache keys and lookups.
  static String normalizeAuthorName(String name) {
    return name.trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Decodes a Direct Cloud `author_<base64>` ID back to the author's name.
  static String decodeAuthorId(String authorId) {
    if (!authorId.startsWith('author_')) return authorId;
    final raw = authorId.substring('author_'.length);
    try {
      final decoded = utf8.decode(base64Url.decode(base64Url.normalize(raw)));
      if (decoded.isNotEmpty) return decoded;
    } catch (_) {}
    return authorId;
  }

  /// Extracts a thumbnail URL from Wikipedia REST `/page/summary/{title}` JSON.
  /// Returns `null` for disambiguation pages or pages without an image.
  @visibleForTesting
  static String? parseSummaryThumbnail(String body) {
    try {
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) return null;
      if (data['type'] == 'disambiguation') return null;
      final thumb = data['thumbnail'];
      if (thumb is Map && thumb['source'] is String) {
        final url = (thumb['source'] as String).trim();
        if (url.isNotEmpty) return url;
      }
      final orig = data['originalimage'];
      if (orig is Map && orig['source'] is String) {
        final url = (orig['source'] as String).trim();
        if (url.isNotEmpty) return url;
      }
    } catch (_) {}
    return null;
  }

  /// Extracts the highest-ranked non-disambiguation thumbnail from Wikipedia
  /// `action=query&generator=search&prop=pageimages|pageprops|extracts` JSON,
  /// optionally requiring author-related keywords in `extract`/`title` and
  /// optionally verifying that the page title contains [authorName].
  @visibleForTesting
  static String? parseSearchThumbnail(
    String body, {
    bool requireAuthorKeywords = false,
    String? authorName,
  }) {
    final lowAuthor = authorName?.toLowerCase().trim();
    // Build a set of significant words from the author name (3+ chars) so that
    // "Stephen King" matches "Stephen Edwin King" but not "King James".
    final authorWords = lowAuthor
        ?.split(RegExp(r'\s+'))
        .where((w) => w.length >= 3)
        .toSet();

    try {
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) return null;
      final query = data['query'];
      if (query is! Map<String, dynamic>) return null;
      final pages = query['pages'];
      if (pages is! Map) return null;

      final entries = pages.values.whereType<Map<String, dynamic>>().toList()
        ..sort((a, b) =>
            ((a['index'] as num?) ?? 999).compareTo((b['index'] as num?) ?? 999));

      for (final page in entries) {
        final props = page['pageprops'];
        if (props is Map && props.containsKey('disambiguation')) continue;
        final title = (page['title'] as String?) ?? '';
        if (requireAuthorKeywords) {
          final extract = (page['extract'] as String?) ?? '';
          if (!_authorKeywordRe.hasMatch('$title $extract')) continue;
        }
        // Verify the page is about the right person: every significant word in
        // the author's name must appear in the page title (case-insensitive).
        // This prevents "Stephen King" from matching a page titled
        // "King James Bible" or "Larry King (TV host)" for a different King.
        if (authorWords != null && authorWords.isNotEmpty) {
          final lowTitle = title.toLowerCase();
          if (!authorWords.every((w) => lowTitle.contains(w))) continue;
        }
        final thumb = page['thumbnail'];
        if (thumb is Map && thumb['source'] is String) {
          final url = (thumb['source'] as String).trim();
          if (url.isNotEmpty) return url;
        }
      }
    } catch (_) {}
    return null;
  }

  /// Returns true if the OpenLibrary author `olName` is the same person as
  /// `targetName`. Accepts exact matches, partial containment (one name is a
  /// substring of the other), and mismatches in prefix ordering (e.g. "J.R.R.
  /// Tolkien" vs "Tolkien, J.R.R."). Rejects completely different names so
  /// that OL namesakes don't pollute Layers 1-3.
  static bool _olNameMatchesTarget(String? olName, String targetName) {
    if (olName == null || olName.trim().isEmpty) return true; // no data, don't block
    final a = normalizeAuthorName(olName).toLowerCase();
    final b = normalizeAuthorName(targetName).toLowerCase();
    if (a == b) return true;
    if (a.contains(b) || b.contains(a)) return true;
    // Allow if all significant words of either name appear in the other
    final aWords = a.split(RegExp(r'[\s,\.]+'))
        .where((w) => w.length >= 3)
        .toSet();
    final bWords = b.split(RegExp(r'[\s,\.]+'))
        .where((w) => w.length >= 3)
        .toSet();
    if (aWords.isEmpty || bWords.isEmpty) return true;
    final shared = aWords.intersection(bWords);
    // At least half of the smaller name's words must match
    final minLen = aWords.length < bWords.length ? aWords.length : bWords.length;
    return shared.length >= (minLen / 2).ceil();
  }

  /// Returns true when an enwiki article title is a plausible match for
  /// [authorName].
  ///
  /// Wikipedia sometimes stores an author's pen name or shortened form as the
  /// enwiki sitelink (e.g. Wikidata stores "Premchand" for Munshi Premchand,
  /// because that is the article title on English Wikipedia). We therefore
  /// check the relationship bidirectionally:
  ///   • All significant words of [authorName] appear in [enwikiTitle], OR
  ///   • All significant words of [enwikiTitle] appear in [authorName].
  ///
  /// The second condition catches "Munshi Premchand" vs enwikiTitle "Premchand".
  static bool _enwikiTitleMatchesAuthor(String enwikiTitle, String authorName) {
    final lowTitle = enwikiTitle.toLowerCase();
    final lowName = authorName.toLowerCase();
    final titleWords = lowTitle
        .split(RegExp(r'\s+'))
        .where((w) => w.length >= 3)
        .toList();
    final authorWords = lowName
        .split(RegExp(r'\s+'))
        .where((w) => w.length >= 3)
        .toList();
    if (authorWords.isEmpty || titleWords.isEmpty) return true;
    // All author words in title (strict original check).
    if (authorWords.every((w) => lowTitle.contains(w))) return true;
    // All title words in author name (handles redirect / pen-name titles).
    if (titleWords.every((w) => lowName.contains(w))) return true;
    return false;
  }

  /// Picks the best matching OpenLibrary author key from `search/authors.json`.
  @visibleForTesting
  static String? pickBestOpenLibraryAuthorKey(String body, String targetName) {
    final keys = pickBestOpenLibraryAuthorKeys(body, targetName);
    return keys.isEmpty ? null : keys.first;
  }

  /// Returns up to [limit] OpenLibrary author keys ordered by relevance.
  /// Callers should prefer the first key with authority IDs (Wikidata/ISNI).
  @visibleForTesting
  static List<String> pickBestOpenLibraryAuthorKeys(
      String body, String targetName,
      {int limit = 3}) {
    try {
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) return [];
      final docs = (data['docs'] as List<dynamic>? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList();
      if (docs.isEmpty) return [];

      final lowTarget = normalizeAuthorName(targetName).toLowerCase();
      docs.sort((a, b) {
        final aName = normalizeAuthorName((a['name'] as String?) ?? '').toLowerCase();
        final bName = normalizeAuthorName((b['name'] as String?) ?? '').toLowerCase();
        final aExact = aName == lowTarget ? 1 : 0;
        final bExact = bName == lowTarget ? 1 : 0;
        if (aExact != bExact) return bExact.compareTo(aExact);
        final aWorks = (a['work_count'] as num?)?.toInt() ?? 0;
        final bWorks = (b['work_count'] as num?)?.toInt() ?? 0;
        return bWorks.compareTo(aWorks);
      });

      final results = <String>[];
      for (final doc in docs) {
        if (results.length >= limit) break;
        final docName =
            normalizeAuthorName((doc['name'] as String?) ?? '').toLowerCase();
        // Reject completely unrelated names unless one contains the other.
        if (docName != lowTarget &&
            !docName.contains(lowTarget) &&
            !lowTarget.contains(docName)) {
          continue;
        }
        final key = (doc['key'] as String?)?.trim();
        if (key == null || key.isEmpty) continue;
        final cleaned =
            key.startsWith('/authors/') ? key.substring('/authors/'.length) : key;
        if (cleaned.isNotEmpty) results.add(cleaned);
      }
      return results;
    } catch (_) {
      return [];
    }
  }

  /// Extracts `P18` Wikimedia Commons image URL and `enwiki` title from a
  /// Wikidata entity map.
  static ({String? commonsUrl, String? enwikiTitle, String? description})
      _extractWikidataEntityInfo(Map<String, dynamic> entity) {
    String? commonsUrl;
    final claims = entity['claims'];
    if (claims is Map) {
      final p18 = claims['P18'];
      if (p18 is List && p18.isNotEmpty) {
        final first = p18.first;
        final fileName =
            first?['mainsnak']?['datavalue']?['value'] as String?;
        if (fileName != null && fileName.trim().isNotEmpty) {
          final encoded = Uri.encodeComponent(fileName.trim().replaceAll(' ', '_'));
          commonsUrl =
              'https://commons.wikimedia.org/wiki/Special:FilePath/$encoded?width=300';
        }
      }
    }

    String? enwikiTitle;
    final sitelinks = entity['sitelinks'];
    if (sitelinks is Map && sitelinks['enwiki'] is Map) {
      enwikiTitle = (sitelinks['enwiki']['title'] as String?)?.trim();
    }

    String? description;
    final descriptions = entity['descriptions'];
    if (descriptions is Map && descriptions['en'] is Map) {
      description = (descriptions['en']['value'] as String?)?.trim();
    }

    return (
      commonsUrl: commonsUrl,
      enwikiTitle: enwikiTitle,
      description: description,
    );
  }

  /// Checks whether a Wikidata entity represents an author/writer.
  @visibleForTesting
  static bool isWikidataAuthorEntity(Map<String, dynamic> entity) {
    final claims = entity['claims'];
    if (claims is Map) {
      if (claims.containsKey('P213') || // ISNI
          claims.containsKey('P648') || // OpenLibrary ID
          claims.containsKey('P2963') || // Goodreads author ID
          claims.containsKey('P214')) { // VIAF
        return true;
      }
      final p106 = claims['P106'];
      if (p106 is List) {
        for (final stmt in p106) {
          final qid = stmt?['mainsnak']?['datavalue']?['value']?['id'] as String?;
          if (qid != null && _authorOccupationIds.contains(qid)) {
            return true;
          }
        }
      }
    }
    final desc = entity['descriptions']?['en']?['value'] as String?;
    if (desc != null && _authorKeywordRe.hasMatch(desc)) {
      return true;
    }
    return false;
  }

  /// Saves a custom portrait URL override for [authorName].
  Future<void> setCustomImage(String authorName, String url) async {
    final clean = normalizeAuthorName(authorName);
    if (clean.isEmpty) return;
    final key = clean.toLowerCase();
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;

    _memCache[key] = trimmed;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_overridePrefix$key', trimmed);
    } catch (_) {}
    revision.value++;
  }

  /// Marks [authorName]'s portrait as explicitly removed so auto-lookup does
  /// not re-populate it.
  Future<void> removeCustomImage(String authorName) async {
    final clean = normalizeAuthorName(authorName);
    if (clean.isEmpty) return;
    final key = clean.toLowerCase();

    _memCache[key] = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_overridePrefix$key', _removedSentinel);
    } catch (_) {}
    revision.value++;
  }

  /// Reads saved custom author metadata overrides (`name`, `asin`, `description`)
  /// for Direct Cloud backends.
  Future<Map<String, String>?> getAuthorMetadataOverride(String authorNameOrId) async {
    final clean = normalizeAuthorName(decodeAuthorId(authorNameOrId));
    if (clean.isEmpty) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_metaOverridePrefix${clean.toLowerCase()}');
      if (raw == null || raw.isEmpty) return null;
      return Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  /// Saves custom author metadata overrides (`name`, `asin`, `description`)
  /// for Direct Cloud backends.
  Future<void> saveAuthorMetadataOverride(
    String authorNameOrId, {
    String? name,
    String? asin,
    String? description,
  }) async {
    final clean = normalizeAuthorName(decodeAuthorId(authorNameOrId));
    if (clean.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$_metaOverridePrefix${clean.toLowerCase()}';
      final existing = await getAuthorMetadataOverride(clean) ?? <String, String>{};
      if (name != null) existing['name'] = name.trim();
      if (asin != null) existing['asin'] = asin.trim();
      if (description != null) existing['description'] = description.trim();
      await prefs.setString(key, jsonEncode(existing));
      revision.value++;
    } catch (_) {}
  }

  /// Returns a cached or freshly resolved author portrait URL for [authorName],
  /// or `null` if none could be found.
  Future<String?> getImageUrl(String authorName) {
    final clean = normalizeAuthorName(authorName);
    if (clean.isEmpty ||
        clean.toLowerCase() == 'unknown' ||
        clean.toLowerCase() == 'unknown author') {
      return Future.value(null);
    }

    final cacheKey = clean.toLowerCase();
    if (_memCache.containsKey(cacheKey)) {
      return Future.value(_memCache[cacheKey]);
    }

    return _inFlight.putIfAbsent(cacheKey, () async {
      try {
        return await _resolveAndCache(clean, cacheKey);
      } finally {
        _inFlight.remove(cacheKey);
      }
    });
  }

  /// Performs a quick-match lookup across Audible (US/IN), OpenLibrary,
  /// Wikidata, and Wikipedia for `EditAuthorSheet` on Direct Cloud.
  Future<Map<String, dynamic>?> quickMatchAuthorDetails(
    String query, {
    String region = 'us',
  }) async {
    final clean = normalizeAuthorName(query);
    if (clean.isEmpty) return null;

    String? asin;
    String? description;
    String? matchedName;
    String? imageUrl;

    // 1. Audible catalog lookup for author ASIN (supports us, in, uk, etc.)
    final tld = switch (region) {
      'uk' => '.co.uk',
      'jp' => '.co.jp',
      'au' => '.com.au',
      'ca' => '.ca',
      'de' => '.de',
      'fr' => '.fr',
      'it' => '.it',
      'es' => '.es',
      'in' => '.in',
      _ => '.com',
    };
    try {
      final audUri = Uri.https('api.audible$tld', '/1.0/catalog/products', {
        'author': clean,
        'num_results': '1',
        'response_groups': 'contributors',
      });
      final resp = await _client
          .get(audUri, headers: _headers)
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final products = data['products'] as List<dynamic>? ?? [];
        if (products.isNotEmpty) {
          final authors = (products.first['authors'] as List<dynamic>? ?? [])
              .whereType<Map<String, dynamic>>();
          final exact = authors.where(
            (a) => normalizeAuthorName((a['name'] as String?) ?? '').toLowerCase() ==
                clean.toLowerCase(),
          );
          final picked = exact.isNotEmpty ? exact.first : authors.firstOrNull;
          if (picked != null) {
            asin = (picked['asin'] as String?)?.trim();
            matchedName = (picked['name'] as String?)?.trim();
          }
        }
      }
    } catch (_) {}

    // 2. OpenLibrary for bio, Amazon ASIN fallback, and Wikidata/photo IDs
    final ol = await _lookupOpenLibraryAuthor(clean);
    if (ol != null) {
      final olNameOk = _olNameMatchesTarget(ol.name, clean);
      if (olNameOk) {
        matchedName ??= ol.name;
        asin ??= ol.amazonAsin;
        description ??= ol.bio;
      }
      if (olNameOk && ol.wikidataId != null) {
        final wd = await _fetchWikidataEntity(ol.wikidataId!);
        if (wd != null) {
          final info = _extractWikidataEntityInfo(wd);
          if (info.enwikiTitle != null) {
            if (_enwikiTitleMatchesAuthor(info.enwikiTitle!, clean)) {
              final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
              imageUrl ??= summary.thumbnail;
              description ??= summary.extract;
              // The enwiki title is the right person: its Commons image is safe.
              imageUrl ??= info.commonsUrl;
            }
          } else {
            imageUrl ??= info.commonsUrl;
          }
        }
      }
      if (imageUrl == null && olNameOk && ol.isni != null) {
        imageUrl = await _lookupWikidataByIsni(ol.isni!, authorName: clean);
      }
      if (imageUrl == null && olNameOk && ol.photoId != null) {
        final candidate = 'https://covers.openlibrary.org/a/id/${ol.photoId}-M.jpg?default=false';
        if (await _urlExists(candidate)) imageUrl = candidate;
      }
    }

    // 3. Fallback portrait via multi-layer pipeline
    imageUrl ??= (await _resolveMultiLayer(clean)).url;

    if (asin == null && description == null && imageUrl == null && matchedName == null) {
      return null;
    }

    if (imageUrl != null) {
      await setCustomImage(matchedName ?? clean, imageUrl);
    }
    await saveAuthorMetadataOverride(
      matchedName ?? clean,
      name: matchedName ?? clean,
      asin: asin,
      description: description,
    );

    return {
      'name': matchedName ?? clean,
      if (asin != null && asin.isNotEmpty) 'asin': asin,
      if (description != null && description.isNotEmpty) 'description': description,
      if (imageUrl != null && imageUrl.isNotEmpty) 'imagePath': imageUrl,
    };
  }

  Future<String?> _resolveAndCache(String cleanName, String cacheKey) async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      // Layer 0: Custom override or explicit removal
      final override = prefs.getString('$_overridePrefix$cacheKey');
      if (override != null) {
        if (override == _removedSentinel) {
          _memCache[cacheKey] = null;
          return null;
        }
        if (override.isNotEmpty) {
          _memCache[cacheKey] = override;
          return override;
        }
      }

      final stored = prefs.getString('$_prefsPrefix$cacheKey');
      if (stored != null) {
        if (stored.startsWith(_negativePrefix)) {
          final ts = int.tryParse(stored.substring(_negativePrefix.length)) ?? 0;
          if (DateTime.now().millisecondsSinceEpoch - ts < _negativeTtlMs) {
            _memCache[cacheKey] = null;
            return null;
          }
        } else if (stored.isNotEmpty) {
          _memCache[cacheKey] = stored;
          return stored;
        }
      }
    } catch (_) {}

    final result = await _resolveMultiLayer(cleanName);
    if (result.hadNetworkError && result.url == null) {
      return null;
    }

    _memCache[cacheKey] = result.url;
    if (prefs != null) {
      try {
        if (result.url != null) {
          await prefs.setString('$_prefsPrefix$cacheKey', result.url!);
        } else {
          await prefs.setString(
            '$_prefsPrefix$cacheKey',
            '$_negativePrefix${DateTime.now().millisecondsSinceEpoch}',
          );
        }
      } catch (_) {}
    }
    return result.url;
  }

  Future<({String? url, bool hadNetworkError})> _resolveMultiLayer(
      String cleanName) async {
    bool networkError = false;

    // Layer 1 & 2 & 3: OpenLibrary -> Wikidata QID / ISNI -> OpenLibrary Photo
    try {
      final ol = await _lookupOpenLibraryAuthor(cleanName);
      // Guard: reject the OL result if the returned author name is not the
      // right person (e.g. a namesake with a different name entirely).
      final olNameOk = ol == null || _olNameMatchesTarget(ol.name, cleanName);
      if (ol != null && olNameOk) {
        if (ol.wikidataId != null) {
          final url = await _imageFromWikidataQid(ol.wikidataId!, authorName: cleanName);
          if (url != null) return (url: url, hadNetworkError: false);
        }
        if (ol.isni != null) {
          final url = await _lookupWikidataByIsni(ol.isni!, authorName: cleanName);
          if (url != null) return (url: url, hadNetworkError: false);
        }
        if (ol.photoId != null) {
          final candidate =
              'https://covers.openlibrary.org/a/id/${ol.photoId}-M.jpg?default=false';
          if (await _urlExists(candidate)) {
            return (url: candidate, hadNetworkError: false);
          }
        }
      }
    } catch (_) {
      networkError = true;
    }

    // Layer 4: Wikidata author-verified search (P106 occupation / authority IDs)
    try {
      final wdUrl = await _searchWikidataAuthorImage(cleanName);
      if (wdUrl != null) return (url: wdUrl, hadNetworkError: false);
    } catch (_) {
      networkError = true;
    }

    // Layer 5: Wikipedia author-qualified search with extract verification
    try {
      final searchUri = Uri.parse(
        'https://en.wikipedia.org/w/api.php?action=query&generator=search'
        '&gsrsearch=${Uri.encodeComponent('$cleanName author')}&gsrlimit=4'
        '&prop=pageimages|pageprops|extracts&exintro=1&explaintext=1&exchars=300'
        '&ppprop=disambiguation&pithumbsize=300&format=json',
      );
      final resp = await _client
          .get(searchUri, headers: _headers)
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200) {
        final thumb = parseSearchThumbnail(
          resp.body,
          requireAuthorKeywords: true,
          authorName: cleanName,
        );
        if (thumb != null) return (url: thumb, hadNetworkError: false);
      } else if (resp.statusCode >= 500) {
        networkError = true;
      }
    } catch (_) {
      networkError = true;
    }

    return (url: null, hadNetworkError: networkError);
  }

  Future<({
    String? name,
    String? wikidataId,
    String? isni,
    String? amazonAsin,
    int? photoId,
    String? bio,
  })?> _lookupOpenLibraryAuthor(String cleanName) async {
    final searchUri = Uri.https('openlibrary.org', '/search/authors.json', {
      'q': cleanName,
      'limit': '5',
    });
    final resp = await _client
        .get(searchUri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return null;
    final key = pickBestOpenLibraryAuthorKey(resp.body, cleanName);
    if (key == null) return null;

    final detailUri = Uri.https('openlibrary.org', '/authors/$key.json');
    final detailResp = await _client
        .get(detailUri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (detailResp.statusCode != 200) return null;
    final detail = jsonDecode(detailResp.body);
    if (detail is! Map<String, dynamic>) return null;

    final remoteIds = detail['remote_ids'];
    String? wikidataId;
    String? isni;
    String? amazonAsin;
    if (remoteIds is Map) {
      wikidataId = (remoteIds['wikidata'] as String?)?.trim();
      isni = (remoteIds['isni'] as String?)?.trim();
      amazonAsin = (remoteIds['amazon'] as String?)?.trim();
    }

    int? photoId;
    final photos = detail['photos'];
    if (photos is List) {
      for (final p in photos) {
        if (p is num && p.toInt() > 0) {
          photoId = p.toInt();
          break;
        }
      }
    }

    String? bio;
    final rawBio = detail['bio'];
    if (rawBio is String && rawBio.trim().isNotEmpty) {
      bio = rawBio.trim();
    } else if (rawBio is Map && rawBio['value'] is String) {
      final v = (rawBio['value'] as String).trim();
      if (v.isNotEmpty) bio = v;
    }

    return (
      name: (detail['name'] as String?)?.trim(),
      wikidataId: wikidataId,
      isni: isni,
      amazonAsin: amazonAsin,
      photoId: photoId,
      bio: bio,
    );
  }

  Future<Map<String, dynamic>?> _fetchWikidataEntity(String qid) async {
    final uri = Uri.parse(
        'https://www.wikidata.org/wiki/Special:EntityData/${Uri.encodeComponent(qid)}.json');
    final resp = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(resp.body);
    if (data is! Map<String, dynamic>) return null;
    final entities = data['entities'];
    if (entities is! Map || entities[qid] is! Map) return null;
    return Map<String, dynamic>.from(entities[qid] as Map);
  }

  Future<String?> _imageFromWikidataQid(String qid, {String? authorName}) async {
    final entity = await _fetchWikidataEntity(qid);
    if (entity == null) return null;
    final info = _extractWikidataEntityInfo(entity);
    if (info.enwikiTitle != null && info.enwikiTitle!.isNotEmpty) {
      // If we know the author name, verify the Wikipedia article is the right person.
      if (authorName != null && authorName.isNotEmpty) {
        if (_enwikiTitleMatchesAuthor(info.enwikiTitle!, authorName)) {
          final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
          if (summary.thumbnail != null) return summary.thumbnail;
        }
        // enwikiTitle doesn't match — do not fall through to commonsUrl.
        return null;
      }
      final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
      if (summary.thumbnail != null) return summary.thumbnail;
    }
    return info.commonsUrl;
  }

  Future<String?> _lookupWikidataByIsni(String isni, {String? authorName}) async {
    final cleanIsni = isni.replaceAll(RegExp(r'\s+'), '');
    if (cleanIsni.isEmpty) return null;
    final uri = Uri.https('www.wikidata.org', '/w/api.php', {
      'action': 'query',
      'list': 'search',
      'srsearch': 'haswbstatement:P213=$cleanIsni',
      'srlimit': '1',
      'format': 'json',
    });
    final resp = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(resp.body);
    final results = data?['query']?['search'] as List<dynamic>? ?? [];
    if (results.isEmpty) return null;
    final qid = (results.first['title'] as String?)?.trim();
    if (qid == null || qid.isEmpty) return null;
    return _imageFromWikidataQid(qid, authorName: authorName);
  }

  Future<String?> _searchWikidataAuthorImage(String cleanName) async {
    final searchUri = Uri.https('www.wikidata.org', '/w/api.php', {
      'action': 'wbsearchentities',
      'search': cleanName,
      'language': 'en',
      'limit': '5',
      'format': 'json',
    });
    final resp = await _client
        .get(searchUri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(resp.body);
    final items = (data?['search'] as List<dynamic>? ?? [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final ids = items
        .map((e) => (e['id'] as String?)?.trim())
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toList();
    if (ids.isEmpty) return null;

    final entitiesUri = Uri.https('www.wikidata.org', '/w/api.php', {
      'action': 'wbgetentities',
      'ids': ids.join('|'),
      'props': 'claims|sitelinks|descriptions',
      'format': 'json',
    });
    final entResp = await _client
        .get(entitiesUri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (entResp.statusCode != 200) return null;
    final entData = jsonDecode(entResp.body);
    final entities = entData?['entities'];
    if (entities is! Map) return null;

    for (final qid in ids) {
      final raw = entities[qid];
      if (raw is! Map) continue;
      final entity = Map<String, dynamic>.from(raw);
      if (!isWikidataAuthorEntity(entity)) continue;
      final info = _extractWikidataEntityInfo(entity);
      if (info.enwikiTitle != null && info.enwikiTitle!.isNotEmpty) {
        // Verify the Wikipedia article title is about the right person.
        // Wikidata labels can match non-author entities with the same name;
        // the enwiki title is the most reliable identity signal we have here.
        if (_enwikiTitleMatchesAuthor(info.enwikiTitle!, cleanName)) {
          final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
          if (summary.thumbnail != null) return summary.thumbnail;
        }
        // The enwiki title does NOT match the searched author name, so this
        // entity is a namesake — never fall through to its Commons image.
        continue;
      }
      // No enwiki sitelink at all: only trust the Commons image if the
      // entity's own description clearly names the author.
      final desc = info.description?.toLowerCase() ?? '';
      final lowName = cleanName.toLowerCase();
      if (info.commonsUrl != null && desc.contains(lowName)) {
        return info.commonsUrl;
      }
    }
    return null;
  }

  Future<({String? thumbnail, String? extract})> _fetchWikipediaSummary(
      String title) async {
    final wikiTitle = Uri.encodeComponent(title.replaceAll(' ', '_'));
    final summaryUri = Uri.parse(
        'https://en.wikipedia.org/api/rest_v1/page/summary/$wikiTitle');
    final resp = await _client
        .get(summaryUri, headers: _headers)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) return (thumbnail: null, extract: null);
    final thumb = parseSummaryThumbnail(resp.body);
    String? extract;
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map && decoded['extract'] is String) {
        final e = (decoded['extract'] as String).trim();
        if (e.isNotEmpty) extract = e;
      }
    } catch (_) {}
    return (thumbnail: thumb, extract: extract);
  }

  Future<bool> _urlExists(String url) async {
    try {
      final resp = await _client
          .head(Uri.parse(url), headers: _headers)
          .timeout(const Duration(seconds: 4));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }
}
