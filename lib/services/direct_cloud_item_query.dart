import 'dart:convert';

/// Shared filtering and sorting engine for Direct Cloud backends (Google Drive,
/// MEGA, OneDrive) and on-device local libraries.
///
/// Mirrors Audiobookshelf's `filter` query syntax (`group.<base64>` and bare
/// flags like `abridged` / `explicit`) and `sort` keys (`addedAt`,
/// `media.metadata.title`, `media.metadata.authorName`,
/// `media.metadata.authorNameLF`, `media.metadata.publishedYear`,
/// `media.duration`, `size`, `updatedAt`, `mtimeMs`, `birthtimeMs`,
/// `progress`, `progress.createdAt`).
class DirectCloudItemQuery {
  DirectCloudItemQuery._();

  static List<Map<String, dynamic>> apply({
    required List<Map<String, dynamic>> items,
    String? filter,
    String sort = 'addedAt',
    int desc = 1,
    Map<String, Map<String, dynamic>> progressByItemId = const {},
  }) {
    var list = List<Map<String, dynamic>>.from(items);

    if (filter != null && filter.trim().isNotEmpty) {
      list = _applyFilter(list, filter.trim(), progressByItemId);
    }

    list.sort((a, b) => _compareItems(
          a,
          b,
          sort: sort,
          desc: desc == 1,
          progressByItemId: progressByItemId,
        ));

    return list;
  }

  static List<Map<String, dynamic>> _applyFilter(
    List<Map<String, dynamic>> items,
    String filter,
    Map<String, Map<String, dynamic>> progressByItemId,
  ) {
    final dotIdx = filter.indexOf('.');
    if (dotIdx == -1) {
      switch (filter) {
        case 'abridged':
          return items
              .where((it) => _meta(it)['abridged'] == true)
              .toList();
        case 'explicit':
          return items
              .where((it) => _meta(it)['explicit'] == true)
              .toList();
        default:
          return items;
      }
    }

    final filterType = filter.substring(0, dotIdx);
    final encodedVal = filter.substring(dotIdx + 1);
    final targetVal = _decodeFilterValue(encodedVal);
    final lowTarget = targetVal.toLowerCase().trim();

    switch (filterType) {
      case 'progress':
        return items.where((it) {
          final id = it['id'] as String? ?? '';
          final p = progressByItemId[id];
          final isFinished = p?['isFinished'] == true;
          final prog = (p?['progress'] as num?)?.toDouble() ??
              (p?['ebookProgress'] as num?)?.toDouble() ??
              0.0;
          final curTime = (p?['currentTime'] as num?)?.toDouble() ?? 0.0;
          final started = isFinished || prog > 0 || curTime > 0;
          return switch (lowTarget) {
            'finished' => isFinished,
            'not-finished' => !isFinished,
            'in-progress' => !isFinished && (prog > 0 || curTime > 0),
            'not-started' => !started,
            _ => true,
          };
        }).toList();

      case 'tracks':
        return items.where((it) {
          final count = _audioFileCount(it);
          return switch (lowTarget) {
            'none' => count == 0,
            'single' => count == 1,
            'multi' => count > 1,
            _ => true,
          };
        }).toList();

      case 'ebooks':
        return items.where((it) {
          final hasEb = _media(it)['ebookFile'] != null;
          final hasAu = _audioFileCount(it) > 0;
          return switch (lowTarget) {
            'ebook' => hasEb,
            'no-ebook' => !hasEb,
            'supplementary' => hasEb && hasAu,
            'no-supplementary' => !hasEb || !hasAu,
            _ => true,
          };
        }).toList();

      case 'authors':
        return items.where((it) {
          final authorStr = _meta(it)['authorName']?.toString() ?? '';
          return _splitNames(authorStr).any((a) => a.toLowerCase() == lowTarget);
        }).toList();

      case 'narrators':
        return items.where((it) {
          final narrStr = _meta(it)['narratorName']?.toString() ?? '';
          return _splitNames(narrStr).any((n) => n.toLowerCase() == lowTarget);
        }).toList();

      case 'series':
        return items.where((it) {
          final rawSeries = _meta(it)['series'];
          if (rawSeries is List) {
            return rawSeries.whereType<Map>().any((s) {
              final sName = (s['name']?.toString() ?? '').toLowerCase().trim();
              return sName == lowTarget ||
                  (sName.isNotEmpty &&
                      (sName.contains(lowTarget) || lowTarget.contains(sName)));
            });
          }
          final sName = (rawSeries?.toString() ?? '').toLowerCase().trim();
          return sName == lowTarget ||
              (sName.isNotEmpty &&
                  (sName.contains(lowTarget) || lowTarget.contains(sName)));
        }).toList();

      case 'genres':
        return items.where((it) {
          final genres = (_meta(it)['genres'] as List<dynamic>?) ?? const [];
          return genres.any((g) => g.toString().toLowerCase().trim() == lowTarget);
        }).toList();

      case 'tags':
        return items.where((it) {
          final tags = (_media(it)['tags'] as List<dynamic>?) ?? const [];
          return tags.any((t) => t.toString().toLowerCase().trim() == lowTarget);
        }).toList();

      case 'languages':
        return items.where((it) {
          final lang = (_meta(it)['language']?.toString() ?? '').toLowerCase().trim();
          return lang == lowTarget;
        }).toList();

      case 'publishers':
        return items.where((it) {
          final pub = (_meta(it)['publisher']?.toString() ?? '').toLowerCase().trim();
          return pub == lowTarget;
        }).toList();

      case 'publishedDecades':
        final decadeStart = int.tryParse(lowTarget);
        if (decadeStart == null) return items;
        return items.where((it) {
          final yr = int.tryParse(_meta(it)['publishedYear']?.toString().trim() ?? '');
          return yr != null && yr >= decadeStart && yr < decadeStart + 10;
        }).toList();

      case 'missing':
        return items.where((it) => _isMissingField(it, lowTarget)).toList();

      default:
        return items;
    }
  }

  static bool _isMissingField(Map<String, dynamic> it, String field) {
    final m = _meta(it);
    final media = _media(it);
    return switch (field) {
      'asin' => (m['asin']?.toString().trim() ?? '').isEmpty,
      'isbn' => (m['isbn']?.toString().trim() ?? '').isEmpty,
      'subtitle' => (m['subtitle']?.toString().trim() ?? '').isEmpty,
      'authors' => (m['authorName']?.toString().trim() ?? '').isEmpty ||
          m['authorName']?.toString().trim() == 'Unknown Author',
      'publishedyear' => (m['publishedYear']?.toString().trim() ?? '').isEmpty,
      'series' => (m['series'] is List)
          ? (m['series'] as List).isEmpty
          : (m['series']?.toString().trim() ?? '').isEmpty,
      'description' => (m['description']?.toString().trim() ?? '').isEmpty,
      'genres' => ((m['genres'] as List?) ?? const []).isEmpty,
      'tags' => ((media['tags'] as List?) ?? const []).isEmpty,
      'narrators' => (m['narratorName']?.toString().trim() ?? '').isEmpty,
      'publisher' => (m['publisher']?.toString().trim() ?? '').isEmpty,
      'language' => (m['language']?.toString().trim() ?? '').isEmpty,
      'cover' => (media['coverPath']?.toString().trim() ?? '').isEmpty &&
          (it['_localCoverUrl']?.toString().trim() ?? '').isEmpty,
      'chapters' => ((media['chapters'] as List?) ?? const []).isEmpty,
      _ => false,
    };
  }

  static int _compareItems(
    Map<String, dynamic> a,
    Map<String, dynamic> b, {
    required String sort,
    required bool desc,
    required Map<String, Map<String, dynamic>> progressByItemId,
  }) {
    int cmp = 0;
    switch (sort) {
      case 'title':
      case 'media.metadata.title':
        final ta = (_meta(a)['title']?.toString() ?? '').toLowerCase();
        final tb = (_meta(b)['title']?.toString() ?? '').toLowerCase();
        cmp = ta.compareTo(tb);
        break;

      case 'media.metadata.authorName':
      case 'media.metadata.author':
        final aa = (_meta(a)['authorName']?.toString() ?? '').toLowerCase();
        final ab = (_meta(b)['authorName']?.toString() ?? '').toLowerCase();
        cmp = aa.compareTo(ab);
        break;

      case 'media.metadata.authorNameLF':
        final la = _lastFirst(_meta(a)['authorName']?.toString() ?? '');
        final lb = _lastFirst(_meta(b)['authorName']?.toString() ?? '');
        cmp = la.compareTo(lb);
        break;

      case 'media.metadata.publishedYear':
        final ya = int.tryParse(_meta(a)['publishedYear']?.toString().trim() ?? '') ?? -1;
        final yb = int.tryParse(_meta(b)['publishedYear']?.toString().trim() ?? '') ?? -1;
        cmp = ya.compareTo(yb);
        break;

      case 'media.duration':
        final da = (_media(a)['duration'] as num?)?.toDouble() ?? 0.0;
        final db = (_media(b)['duration'] as num?)?.toDouble() ?? 0.0;
        cmp = da.compareTo(db);
        break;

      case 'size':
        final sa = (_media(a)['size'] as num?)?.toInt() ?? 0;
        final sb = (_media(b)['size'] as num?)?.toInt() ?? 0;
        cmp = sa.compareTo(sb);
        break;

      case 'progress':
        final pa = _itemProgressValue(a, progressByItemId);
        final pb = _itemProgressValue(b, progressByItemId);
        cmp = pa.compareTo(pb);
        break;

      case 'progress.createdAt':
        final ta = _itemProgressTimestamp(a, progressByItemId);
        final tb = _itemProgressTimestamp(b, progressByItemId);
        cmp = ta.compareTo(tb);
        break;

      case 'updatedAt':
      case 'mtimeMs':
      case 'birthtimeMs':
      case 'addedAt':
      default:
        final da = _itemTimestamp(a, sort);
        final db = _itemTimestamp(b, sort);
        cmp = da.compareTo(db);
        break;
    }

    if (cmp == 0) {
      final ta = (_meta(a)['title']?.toString() ?? '').toLowerCase();
      final tb = (_meta(b)['title']?.toString() ?? '').toLowerCase();
      cmp = ta.compareTo(tb);
    }
    return desc ? -cmp : cmp;
  }

  static double _itemProgressValue(
    Map<String, dynamic> item,
    Map<String, Map<String, dynamic>> progressByItemId,
  ) {
    final id = item['id'] as String? ?? '';
    final p = progressByItemId[id];
    if (p == null) return 0.0;
    if (p['isFinished'] == true) return 1.0;
    final audio = (p['progress'] as num?)?.toDouble() ?? 0.0;
    final ebook = (p['ebookProgress'] as num?)?.toDouble() ?? 0.0;
    return audio > 0 ? audio : ebook;
  }

  static int _itemProgressTimestamp(
    Map<String, dynamic> item,
    Map<String, Map<String, dynamic>> progressByItemId,
  ) {
    final id = item['id'] as String? ?? '';
    final p = progressByItemId[id];
    return (p?['startedAt'] as num?)?.toInt() ??
        (p?['lastUpdate'] as num?)?.toInt() ??
        0;
  }

  static int _itemTimestamp(Map<String, dynamic> item, String key) {
    final raw = item[key] ?? item['updatedAt'] ?? item['addedAt'];
    if (raw is num) return raw.toInt();
    if (raw is String) {
      final dt = DateTime.tryParse(raw);
      if (dt != null) return dt.millisecondsSinceEpoch;
    }
    return 0;
  }

  static String _lastFirst(String author) {
    final firstAuthor = author.split(',').first.trim().toLowerCase();
    final parts = firstAuthor.split(RegExp(r'\s+'));
    if (parts.length <= 1) return firstAuthor;
    return '${parts.last}, ${parts.sublist(0, parts.length - 1).join(' ')}';
  }

  static Map<String, dynamic> _media(Map<String, dynamic> it) =>
      (it['media'] as Map<String, dynamic>?) ?? const {};

  static Map<String, dynamic> _meta(Map<String, dynamic> it) =>
      (_media(it)['metadata'] as Map<String, dynamic>?) ?? const {};

  static int _audioFileCount(Map<String, dynamic> it) {
    final m = _media(it);
    final list = m['audioFiles'] as List<dynamic>?;
    if (list != null) return list.length;
    return (m['numAudioFiles'] as num?)?.toInt() ?? 0;
  }

  static List<String> _splitNames(String raw) {
    if (raw.trim().isEmpty) return const [];
    return raw
        .split(RegExp(r'[,;&]|\band\b', caseSensitive: false))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  static String _decodeFilterValue(String encodedVal) {
    try {
      return utf8.decode(base64Decode(encodedVal));
    } catch (_) {
      try {
        return utf8.decode(base64Url.decode(base64Url.normalize(encodedVal)));
      } catch (_) {
        return encodedVal;
      }
    }
  }
}
