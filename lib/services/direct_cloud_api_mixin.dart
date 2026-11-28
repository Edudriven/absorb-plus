import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_service.dart';
import 'author_image_service.dart';

/// Shared local/cloud implementations of [ApiService] endpoints for Direct Cloud
/// backends (Google Drive, MEGA, OneDrive) so calls never fall through to
/// Audiobookshelf HTTP URLs.
mixin DirectCloudApiMixin on ApiService {
  String get progressKeyPrefix;
  String get bookmarkKeyPrefix;

  @override
  Future<bool> removeItemFromContinueListening(String mediaProgressId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = await getItemProgress(mediaProgressId) ??
          <String, dynamic>{'libraryItemId': mediaProgressId};
      existing['hideFromContinueListening'] = true;
      existing['lastUpdate'] = DateTime.now().millisecondsSinceEpoch;
      await prefs.setString('$progressKeyPrefix$mediaProgressId', jsonEncode(existing));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> removeSeriesFromContinueListening(String seriesId) async => true;

  @override
  Future<bool> deleteMediaProgress(String progressId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$progressKeyPrefix$progressId');
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> updateLibraryItemsFinished(
    List<String> itemIds, {
    required bool isFinished,
  }) async {
    if (itemIds.isEmpty) return false;
    for (final itemId in itemIds) {
      final existing = await getItemProgress(itemId);
      final duration = (existing?['duration'] as num?)?.toDouble() ?? 0.0;
      if (isFinished) {
        await markFinished(itemId, duration);
      } else {
        await markNotFinished(itemId, currentTime: 0.0, duration: duration);
      }
    }
    return true;
  }

  @override
  Future<bool> updateProgressStartDate(String itemId, int startedAt) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? {'libraryItemId': itemId};
    existing['startedAt'] = startedAt;
    await prefs.setString('$progressKeyPrefix$itemId', jsonEncode(existing));
    return true;
  }

  @override
  Future<bool> updateProgressFinishedDate(String itemId, int finishedAt) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? {'libraryItemId': itemId};
    existing['finishedAt'] = finishedAt;
    existing['isFinished'] = true;
    await prefs.setString('$progressKeyPrefix$itemId', jsonEncode(existing));
    return true;
  }

  @override
  Future<void> closePlaybackSession(String sessionId) async {}

  @override
  Future<LocalSessionResult> syncLocalSession(Map<String, dynamic> session) async =>
      const LocalSessionResult(ok: true, serverTooOld: false);

  @override
  Future<LocalSessionResult> syncLocalSessionsAll(
    List<Map<String, dynamic>> sessions,
  ) async =>
      const LocalSessionResult(ok: true, serverTooOld: false);

  @override
  Future<bool> logReadingTime(
    String itemId, {
    required String sessionId,
    required DateTime startedAt,
    required int seconds,
    required double audioAt,
    required double audioDuration,
    String? title,
    double? ebookStart,
    double? ebookEnd,
  }) async =>
      true;

  @override
  Future<bool> createBookmark(
    String itemId, {
    required double time,
    required String title,
  }) async {
    lastBookmarkCreateStatus = null;
    lastBookmarkCreatedTime = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$bookmarkKeyPrefix$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final now = DateTime.now().millisecondsSinceEpoch;
      list.add({
        'id': 'bm_$now',
        'time': time,
        'title': title,
        'createdAt': now,
      });
      await prefs.setString(key, jsonEncode(list));
      lastBookmarkCreateStatus = 200;
      lastBookmarkCreatedTime = time;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> updateBookmark(
    String itemId, {
    required double time,
    required String title,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$bookmarkKeyPrefix$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final idx = list.indexWhere(
          (b) => (((b['time'] as num?)?.toDouble() ?? -999.0) - time).abs() < 0.5);
      if (idx >= 0) {
        list[idx]['title'] = title;
        await prefs.setString(key, jsonEncode(list));
        return true;
      }
    } catch (_) {}
    return false;
  }

  @override
  Future<bool> deleteBookmark(String itemId, {required double time}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$bookmarkKeyPrefix$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      list.removeWhere(
          (b) => (((b['time'] as num?)?.toDouble() ?? -999.0) - time).abs() < 0.5);
      await prefs.setString(key, jsonEncode(list));
      return true;
    } catch (_) {}
    return false;
  }

  @override
  Future<String?> addEbookBookmark(
    String itemId, {
    required String cfi,
    required String title,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '${progressKeyPrefix}ebook_bookmarks_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final id = 'ebm_${DateTime.now().millisecondsSinceEpoch}';
      list.add({
        'id': id,
        'cfi': cfi,
        'title': title,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
      });
      await prefs.setString(key, jsonEncode(list));
      return id;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> deleteEbookBookmark(String itemId, String bookmarkId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '${progressKeyPrefix}ebook_bookmarks_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      list.removeWhere((b) => b['id'] == bookmarkId);
      await prefs.setString(key, jsonEncode(list));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> addEbookHighlight(
    String itemId,
    String fileId, {
    required String cfi,
    required String text,
    required String color,
    String? note,
    String? chapter,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '${progressKeyPrefix}ebook_highlights_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final id = 'ehl_${DateTime.now().millisecondsSinceEpoch}';
      list.add({
        'id': id,
        'fileId': fileId,
        'cfi': cfi,
        'text': text,
        'color': color,
        if (note != null) 'note': note,
        if (chapter != null) 'chapter': chapter,
        'at': DateTime.now().millisecondsSinceEpoch,
      });
      await prefs.setString(key, jsonEncode(list));
      return id;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> updateEbookHighlight(
    String itemId,
    String highlightId, {
    required String color,
    String? note,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '${progressKeyPrefix}ebook_highlights_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final idx = list.indexWhere((h) => h['id'] == highlightId);
      if (idx >= 0) {
        list[idx]['color'] = color;
        if (note != null) list[idx]['note'] = note;
        await prefs.setString(key, jsonEncode(list));
        return true;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> deleteEbookHighlight(String itemId, String highlightId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '${progressKeyPrefix}ebook_highlights_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      list.removeWhere((h) => h['id'] == highlightId);
      await prefs.setString(key, jsonEncode(list));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<AuthorQuickMatchResult> quickMatchAuthor(
    String authorId, {
    String? q,
    String? asin,
    String region = 'us',
  }) async {
    final fallbackName = AuthorImageService.decodeAuthorId(authorId);
    final query = (q?.trim().isNotEmpty == true)
        ? q!.trim()
        : (asin?.trim().isNotEmpty == true ? asin!.trim() : fallbackName);
    if (query.isEmpty) return const AuthorQuickMatchResult(statusCode: 0);

    try {
      final matched = await AuthorImageService.instance.quickMatchAuthorDetails(
        query,
        region: region,
      );
      if (matched == null) {
        return const AuthorQuickMatchResult(statusCode: 404);
      }
      return AuthorQuickMatchResult(
        statusCode: 200,
        updated: true,
        author: matched,
      );
    } catch (_) {
      return const AuthorQuickMatchResult(statusCode: 0);
    }
  }

  @override
  Future<Map<String, dynamic>> updateAuthor(
    String authorId, {
    String? name,
    String? asin,
    String? description,
    String? imagePath,
  }) async {
    try {
      await AuthorImageService.instance.saveAuthorMetadataOverride(
        authorId,
        name: name,
        asin: asin,
        description: description,
      );
      if (imagePath != null && imagePath.trim().isNotEmpty) {
        final decodedName = AuthorImageService.decodeAuthorId(authorId);
        await AuthorImageService.instance.setCustomImage(
          (name != null && name.trim().isNotEmpty) ? name.trim() : decodedName,
          imagePath.trim(),
        );
      }
      return {'ok': true};
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
  }

  @override
  Future<bool> updateAuthorImageFromUrl(String authorId, String url) async {
    final name = AuthorImageService.decodeAuthorId(authorId);
    await AuthorImageService.instance.setCustomImage(name, url);
    return true;
  }

  @override
  Future<bool> deleteAuthorImage(String authorId) async {
    final name = AuthorImageService.decodeAuthorId(authorId);
    await AuthorImageService.instance.removeCustomImage(name);
    return true;
  }
}
