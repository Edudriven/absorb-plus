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

  static const _prefsPrefix = 'author_img_v2_';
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
  /// optionally requiring author-related keywords in `extract`/`title`.
  @visibleForTesting
  static String? parseSearchThumbnail(
    String body, {
    bool requireAuthorKeywords = false,
  }) {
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
        if (requireAuthorKeywords) {
          final extract = (page['extract'] as String?) ?? '';
          final title = (page['title'] as String?) ?? '';
          if (!_authorKeywordRe.hasMatch('$title $extract')) continue;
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

  /// Picks the best matching OpenLibrary author key from `search/authors.json`.
  @visibleForTesting
  static String? pickBestOpenLibraryAuthorKey(String body, String targetName) {
    try {
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) return null;
      final docs = (data['docs'] as List<dynamic>? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList();
      if (docs.isEmpty) return null;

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

      final best = docs.first;
      final bestName = normalizeAuthorName((best['name'] as String?) ?? '').toLowerCase();
      // Reject completely unrelated names unless one contains the other.
      if (bestName != lowTarget &&
          !bestName.contains(lowTarget) &&
          !lowTarget.contains(bestName)) {
        return null;
      }
      final key = (best['key'] as String?)?.trim();
      if (key == null || key.isEmpty) return null;
      return key.startsWith('/authors/') ? key.substring('/authors/'.length) : key;
    } catch (_) {
      return null;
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
      matchedName ??= ol.name;
      asin ??= ol.amazonAsin;
      description ??= ol.bio;
      if (ol.wikidataId != null) {
        final wd = await _fetchWikidataEntity(ol.wikidataId!);
        if (wd != null) {
          final info = _extractWikidataEntityInfo(wd);
          if (info.enwikiTitle != null) {
            final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
            imageUrl ??= summary.thumbnail;
            description ??= summary.extract;
          }
          imageUrl ??= info.commonsUrl;
        }
      }
      if (imageUrl == null && ol.isni != null) {
        imageUrl = await _lookupWikidataByIsni(ol.isni!);
      }
      if (imageUrl == null && ol.photoId != null) {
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
      if (ol != null) {
        if (ol.wikidataId != null) {
          final url = await _imageFromWikidataQid(ol.wikidataId!);
          if (url != null) return (url: url, hadNetworkError: false);
        }
        if (ol.isni != null) {
          final url = await _lookupWikidataByIsni(ol.isni!);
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

  Future<String?> _imageFromWikidataQid(String qid) async {
    final entity = await _fetchWikidataEntity(qid);
    if (entity == null) return null;
    final info = _extractWikidataEntityInfo(entity);
    if (info.enwikiTitle != null && info.enwikiTitle!.isNotEmpty) {
      final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
      if (summary.thumbnail != null) return summary.thumbnail;
    }
    return info.commonsUrl;
  }

  Future<String?> _lookupWikidataByIsni(String isni) async {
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
    return _imageFromWikidataQid(qid);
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
        final summary = await _fetchWikipediaSummary(info.enwikiTitle!);
        if (summary.thumbnail != null) return summary.thumbnail;
      }
      if (info.commonsUrl != null) return info.commonsUrl;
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
