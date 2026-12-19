import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart' as xml;
import 'firebase_sync_service.dart';
import 'gdrive_api_service.dart';
import 'gdrive_metadata_parser.dart';
import 'mega/mega_client.dart';
import 'mega/mega_sync_service.dart';
import 'onedrive/onedrive_client.dart';
import 'onedrive/onedrive_sync_service.dart';

/// Manages local device audiobook & ebook/PDF libraries shared across all
/// Direct Cloud platforms (Google Drive, MEGA, OneDrive).
///
/// Local library definitions stay strictly on-device (never synced to cloud),
/// while playback progress for local items (`local_*`) is synced hybridly
/// across all logged-in cloud platforms (Firebase, MEGA, OneDrive).
class LocalLibraryService {
  LocalLibraryService._();
  static final LocalLibraryService instance = LocalLibraryService._();

  static const String _libsKey = 'local_device_libraries_v1';
  static const String _booksKeyPrefix = 'local_device_books_';
  static const String _progressPrefix = 'local_progress_';

  static final Map<String, List<Map<String, dynamic>>> _cachedBooks = {};
  static VoidCallback? onLocalLibrariesUpdated;

  static bool isLocalLibrary(String? libraryId) =>
      libraryId != null && libraryId.startsWith('local_lib_');

  static bool isLocalItem(String? itemId) =>
      itemId != null && itemId.startsWith('local_');

  /// Returns the local cover file path (or file:// URL) for [itemId] if one
  /// was stored during scanning.  Checks both the top-level `_localCoverUrl`
  /// key and `media.coverPath`.
  String? getLocalCoverPath(String itemId) {
    for (final list in _cachedBooks.values) {
      for (final item in list) {
        if (item['id'] == itemId) {
          final localUrl = item['_localCoverUrl'] as String?;
          if (localUrl != null && localUrl.isNotEmpty) return localUrl;
          return (item['media'] as Map?)?['coverPath'] as String?;
        }
      }
    }
    return null;
  }

  static bool isAudioName(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.mp3') ||
        l.endsWith('.m4b') ||
        l.endsWith('.m4a') ||
        l.endsWith('.aac') ||
        l.endsWith('.flac') ||
        l.endsWith('.opus') ||
        l.endsWith('.ogg') ||
        l.endsWith('.wav') ||
        l.endsWith('.wma');
  }

  static bool isEbookName(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.epub') ||
        l.endsWith('.pdf') ||
        l.endsWith('.cbz') ||
        l.endsWith('.mobi') ||
        l.endsWith('.azw3') ||
        l.endsWith('.azw') ||
        l.endsWith('.fb2') ||
        l.endsWith('.kepub');
  }

  static bool isCoverName(String name) {
    final l = name.toLowerCase();
    return l == 'cover.jpg' ||
        l == 'cover.jpeg' ||
        l == 'cover.png' ||
        l == 'folder.jpg';
  }

  /// Computes item count, total size, duration, and audio track count for a
  /// local library so Server Admin stats stay accurate.
  Future<Map<String, dynamic>> getLibraryStats(String libraryId) async {
    final books = await getLocalBooks(libraryId);
    int totalBytes = 0;
    double totalDur = 0.0;
    int numAudioFiles = 0;
    for (final item in books) {
      final media = item['media'] as Map<String, dynamic>? ?? {};
      totalDur += (media['duration'] as num?)?.toDouble() ?? 0.0;
      final tracks = media['tracks'] as List<dynamic>? ?? const [];
      numAudioFiles += tracks.length;
      for (final t in tracks) {
        if (t is Map) {
          final meta = t['metadata'] as Map?;
          final sz = (meta?['size'] as num?)?.toInt() ??
              (t['size'] as num?)?.toInt() ??
              0;
          if (sz > 0) totalBytes += sz;
        }
      }
      final ebook = media['ebookFile'] as Map?;
      if (ebook != null) {
        final eMeta = ebook['metadata'] as Map?;
        final esz = (eMeta?['size'] as num?)?.toInt() ??
            (ebook['size'] as num?)?.toInt() ??
            0;
        if (esz > 0) totalBytes += esz;
      }
    }
    return {
      'totalItems': books.length,
      'totalSize': totalBytes,
      'totalDuration': totalDur,
      'numAudioFiles': numAudioFiles,
    };
  }

  Future<List<Map<String, dynamic>>> getLocalLibraries() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_libsKey);
    final list = <Map<String, dynamic>>[];
    if (raw != null) {
      try {
        final decoded = (jsonDecode(raw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        list.addAll(decoded);
      } catch (_) {}
    }

    // One-time migration from legacy gdrive_saved_libraries local entries
    final gdriveRaw = prefs.getString('gdrive_saved_libraries');
    if (gdriveRaw != null) {
      try {
        final gLibs = (jsonDecode(gdriveRaw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        final legacyLocals = gLibs
            .where((l) =>
                l['type'] == 'local' ||
                (l['id'] as String? ?? '').startsWith('local_lib_'))
            .toList();
        if (legacyLocals.isNotEmpty) {
          final existingIds = list.map((e) => e['id']).toSet();
          var changed = false;
          for (final leg in legacyLocals) {
            if (existingIds.add(leg['id'])) {
              list.add(leg);
              changed = true;
            }
          }
          if (changed) {
            await prefs.setString(_libsKey, jsonEncode(list));
          }
          gLibs.removeWhere((l) =>
              l['type'] == 'local' ||
              (l['id'] as String? ?? '').startsWith('local_lib_'));
          await prefs.setString('gdrive_saved_libraries', jsonEncode(gLibs));
        }
      } catch (_) {}
    }

    return list;
  }

  /// Restores previously removed local books by clearing their IDs from
  /// [local_removed_books] and rescanning [libraryId].
  Future<void> restoreRemovedBooks(String libraryId, List<String> bookIds) async {
    if (bookIds.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final removed = (prefs.getStringList(_removedBooksKey) ?? []).toSet();
    removed.removeAll(bookIds);
    await prefs.setStringList(_removedBooksKey, removed.toList());
    await scanLocalLibrary(libraryId);
  }

  /// Clears any [local_removed_books] IDs belonging to [folderPath] or files
  /// directly inside it, so explicitly re-adding or re-downloading a folder
  /// restores it to the library.
  Future<void> _unmarkRemovedUnderFolder(String folderPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final removed = (prefs.getStringList(_removedBooksKey) ?? []).toSet();
      if (removed.isEmpty) return;

      var changed = removed.remove('local_book_${folderPath.hashCode.abs()}');
      final dir = Directory(folderPath);
      if (await dir.exists()) {
        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is Directory) {
            if (removed.remove('local_book_${entity.path.hashCode.abs()}')) {
              changed = true;
            }
          } else if (entity is File) {
            if (removed.remove('local_${entity.path.hashCode.abs()}')) {
              changed = true;
            }
          }
        }
      }
      if (changed) {
        await prefs.setStringList(_removedBooksKey, removed.toList());
      }
    } catch (_) {}
  }

  Future<void> _saveLocalLibraries(List<Map<String, dynamic>> libs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_libsKey, jsonEncode(libs));
  }

  Future<Map<String, dynamic>> addLocalFolder({
    required String name,
    required String folderPath,
    String? libraryId,
  }) async {
    final libs = await getLocalLibraries();
    if (libraryId != null) {
      final idx = libs.indexWhere((l) => l['id'] == libraryId);
      if (idx != -1) {
        final lib = Map<String, dynamic>.from(libs[idx]);
        final rawFolders = (lib['folders'] as List<dynamic>?) ?? [];
        final folders =
            rawFolders.map((f) => Map<String, dynamic>.from(f as Map)).toList();
        if (!folders.any((f) => f['id'] == folderPath || f['path'] == folderPath)) {
          folders.add({'id': folderPath, 'name': name, 'path': folderPath});
        }
        lib['folders'] = folders;
        libs[idx] = lib;
        await _saveLocalLibraries(libs);
        await _unmarkRemovedUnderFolder(folderPath);
        await scanLocalLibrary(libraryId);
        return lib;
      }
    }

    final id = 'local_lib_${folderPath.hashCode.abs()}';
    libs.removeWhere((l) => l['id'] == id || l['folderId'] == folderPath);
    final newLib = {
      'id': id,
      'name': name,
      'folderId': folderPath,
      'type': 'local',
      'mediaType': 'book',
      'folders': [
        {'id': folderPath, 'name': name, 'path': folderPath}
      ],
      'filePaths': <String>[],
    };
    libs.add(newLib);
    await _saveLocalLibraries(libs);
    await scanLocalLibrary(id);
    return newLib;
  }

  Future<Map<String, dynamic>> addLocalFiles({
    required List<String> filePaths,
    String? libraryId,
    String? libraryName,
  }) async {
    final libs = await getLocalLibraries();
    Map<String, dynamic>? targetLib;
    if (libraryId != null) {
      targetLib = libs.where((l) => l['id'] == libraryId).firstOrNull;
    }
    targetLib ??= libs.firstOrNull;

    final id = targetLib != null ? (targetLib['id'] as String) : 'local_lib_device';
    if (targetLib == null) {
      targetLib = {
        'id': id,
        'name': libraryName ?? 'Local Books',
        'folderId': 'local_storage',
        'type': 'local',
        'mediaType': 'book',
        'folders': <Map<String, dynamic>>[],
        'filePaths': <String>[],
      };
      libs.add(targetLib);
    }

    final rawFiles =
        ((targetLib['filePaths'] as List<dynamic>?) ?? []).cast<String>().toSet();

    // Deduplicate by (basename, fileSize) against books already in the library
    // AND against paths already listed in filePaths.  This prevents a double
    // entry when the same file arrives both via folder/file picker and via
    // Android ACTION_VIEW (which copies to filesDir/local_imports/<name>).
    final existingBooks = await getLocalBooks(id);
    // Build a set of (basename, size) signatures from already-known books.
    final existingSignatures = <String>{};
    for (final book in existingBooks) {
      final media = book['media'] as Map?;
      final tracks = media?['tracks'] as List?;
      if (tracks != null) {
        for (final t in tracks) {
          if (t is Map) {
            final meta = t['metadata'] as Map?;
            final fname = meta?['filename'] as String?;
            final size = meta?['size'];
            if (fname != null && size != null) {
              existingSignatures.add('$fname:$size');
            }
          }
        }
      }
      final ebookFile = media?['ebookFile'] as Map?;
      if (ebookFile != null) {
        final meta = ebookFile['metadata'] as Map?;
        final fname = meta?['filename'] as String?;
        final size = meta?['size'];
        if (fname != null && size != null) {
          existingSignatures.add('$fname:$size');
        }
      }
    }
    // Also add signatures from paths already in rawFiles so two simultaneous
    // ACTION_VIEW calls for the same file don't both get written.
    for (final existing in rawFiles) {
      final f = File(existing);
      try {
        if (await f.exists()) {
          final fname = existing.split(Platform.pathSeparator).last;
          final sz = await f.length();
          existingSignatures.add('$fname:$sz');
        }
      } catch (_) {}
    }

    for (final path in filePaths) {
      final f = File(path);
      try {
        final fname = path.split(Platform.pathSeparator).last;
        final sz = await f.length();
        final sig = '$fname:$sz';
        if (!existingSignatures.contains(sig)) {
          rawFiles.add(path);
          existingSignatures.add(sig); // prevent duplicates within this batch
        }
      } catch (_) {
        // If stat fails, add the path anyway so we don't silently lose it.
        rawFiles.add(path);
      }
    }

    targetLib['filePaths'] = rawFiles.toList();
    await _saveLocalLibraries(libs);

    // If any of the newly added paths correspond to items the user previously
    // deleted, remove those ids from the removal list so the books reappear.
    final prefs0 = await SharedPreferences.getInstance();
    final removedList = (prefs0.getStringList(_removedBooksKey) ?? []).toSet();
    if (removedList.isNotEmpty) {
      for (final path in filePaths) {
        final candidateId = 'local_${path.hashCode.abs()}';
        removedList.remove(candidateId);
      }
      await prefs0.setStringList(_removedBooksKey, removedList.toList());
    }

    await scanLocalLibrary(id);
    return targetLib;
  }

  // ── Removal of individual local books ────────────────────────────────────

  static const String _removedBooksKey = 'local_removed_books';

  /// Permanently hides [itemId] from the local library.
  ///
  /// - Removes the entry from the in-memory cache and SharedPreferences.
  /// - Removes a matching path from `filePaths` (if the book came from a
  ///   single-file pick rather than a folder scan).
  /// - Persists the id in a `local_removed_books` list so folder-scanned
  ///   books stay hidden after the next scan.
  /// - Fires [onLocalLibrariesUpdated].
  /// Returns true if [itemId] was imported by the built-in torrent downloader
  /// (stored under app-managed `local_books/`).
  Future<bool> isTorrentBook(String itemId) async {
    final appSupport = await getApplicationSupportDirectory();
    final torrentBooksDir =
        '${appSupport.path}${Platform.pathSeparator}local_books${Platform.pathSeparator}';
    for (final list in _cachedBooks.values) {
      for (final b in list) {
        if (b['id'] != itemId) continue;
        final p = _extractBookFolderOrFilePath(b);
        if (p != null && p.startsWith(torrentBooksDir)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Synchronous check for whether [itemId] (or [item]) is a torrent book
  /// stored under the app-managed `local_books` directory.
  bool isTorrentBookSync(String itemId, [Map<String, dynamic>? item]) {
    final sep = Platform.pathSeparator;
    final marker = '${sep}local_books$sep';
    if (item != null) {
      final p = _extractBookFolderOrFilePath(item);
      if (p != null && (p.contains(marker) || p.contains('/local_books/'))) {
        return true;
      }
    }
    for (final list in _cachedBooks.values) {
      for (final b in list) {
        if (b['id'] != itemId) continue;
        final p = _extractBookFolderOrFilePath(b);
        if (p != null && (p.contains(marker) || p.contains('/local_books/'))) {
          return true;
        }
      }
    }
    return false;
  }

  static String? _extractBookFolderOrFilePath(Map<String, dynamic> book) {
    final path = book['path'] as String?;
    if (path != null && path.isNotEmpty) return path;
    final media = book['media'] as Map?;
    final audio = media?['audioFiles'] as List?;
    if (audio != null && audio.isNotEmpty && audio.first is Map) {
      final first = audio.first as Map;
      final lp = first['localPath'] as String?;
      if (lp != null && lp.isNotEmpty) return lp;
      final p = (first['metadata'] as Map?)?['path'] as String?;
      if (p != null && p.isNotEmpty) return p;
    }
    final tracks = media?['tracks'] as List?;
    if (tracks != null && tracks.isNotEmpty && tracks.first is Map) {
      final lp = (tracks.first as Map)['localPath'] as String?;
      if (lp != null && lp.isNotEmpty) return lp;
    }
    final ebook = media?['ebookFile'] as Map?;
    final elp = ebook?['localPath'] as String?;
    if (elp != null && elp.isNotEmpty) return elp;
    final ep = (ebook?['metadata'] as Map?)?['path'] as String?;
    if (ep != null && ep.isNotEmpty) return ep;
    final cover = book['_localCoverUrl'] as String?;
    if (cover != null && cover.isNotEmpty) return cover;
    return null;
  }

  /// Updates the chapters list for a local book item and persists it.
  Future<bool> updateLocalChapters(
    String itemId,
    List<Map<String, dynamic>> chapters,
  ) async {
    final libs = await getLocalLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String?;
      if (libId == null) continue;
      final list = await getLocalBooks(libId);
      final idx = list.indexWhere((b) => b['id'] == itemId);
      if (idx == -1) continue;

      final book = Map<String, dynamic>.from(list[idx]);
      final media = Map<String, dynamic>.from((book['media'] as Map?) ?? {});
      media['chapters'] = chapters;
      double maxEnd = (media['duration'] as num?)?.toDouble() ?? 0.0;
      for (final c in chapters) {
        final end = (c['end'] as num?)?.toDouble() ?? 0.0;
        if (end > maxEnd) maxEnd = end;
      }
      if (maxEnd > 0) {
        media['duration'] = maxEnd;
        book['duration'] = maxEnd;
      }
      book['media'] = media;
      list[idx] = book;
      _cachedBooks[libId] = list;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_booksKeyPrefix$libId', jsonEncode(list));
      onLocalLibrariesUpdated?.call();
      return true;
    }
    return false;
  }

  Future<bool> removeLocalBook(String itemId, {bool deleteFiles = false}) async {
    final prefs = await SharedPreferences.getInstance();
    bool foundInCache = false;
    final pathsToDelete = <String>{};
    String? bookFolderPath;

    // 1. Collect file/folder paths before removing from in-memory cache.
    for (final entry in Map.of(_cachedBooks).entries) {
      final libId = entry.key;
      final list = entry.value;
      for (final b in list) {
        if (b['id'] != itemId) continue;
        final p = b['path'] as String?;
        if (p != null && p.isNotEmpty) bookFolderPath = p;
        final media = b['media'] as Map?;
        final audio = media?['audioFiles'] as List?;
        if (audio != null) {
          for (final a in audio) {
            if (a is Map) {
              final lp = a['localPath'] as String?;
              if (lp != null && lp.isNotEmpty) pathsToDelete.add(lp);
              final ap = (a['metadata'] as Map?)?['path'] as String?;
              if (ap != null && ap.isNotEmpty) pathsToDelete.add(ap);
            }
          }
        }
        final tracks = media?['tracks'] as List?;
        if (tracks != null) {
          for (final t in tracks) {
            if (t is Map) {
              final lp = t['localPath'] as String?;
              if (lp != null && lp.isNotEmpty) pathsToDelete.add(lp);
            }
          }
        }
        final ebook = media?['ebookFile'] as Map?;
        final elp = ebook?['localPath'] as String?;
        if (elp != null && elp.isNotEmpty) pathsToDelete.add(elp);
        final ep = (ebook?['metadata'] as Map?)?['path'] as String?;
        if (ep != null && ep.isNotEmpty) pathsToDelete.add(ep);
      }
      final before = list.length;
      list.removeWhere((b) => b['id'] == itemId);
      if (list.length != before) {
        foundInCache = true;
        _cachedBooks[libId] = list;
        await prefs.setString('$_booksKeyPrefix$libId', jsonEncode(list));
      }
    }

    // 2. Delete files on disk when requested (e.g. "Delete Permanently").
    if (deleteFiles) {
      final appSupport = await getApplicationSupportDirectory();
      final managedBooks = '${appSupport.path}${Platform.pathSeparator}local_books';
      final managedImports = '${appSupport.path}${Platform.pathSeparator}local_imports';

      // If any file lives inside app-managed local_books/<Title>/, treat that
      // <Title> directory as the bookFolderPath so the whole folder is removed.
      if (bookFolderPath == null) {
        final prefix = '$managedBooks${Platform.pathSeparator}';
        for (final fp in pathsToDelete) {
          if (fp.startsWith(prefix)) {
            final rel = fp.substring(prefix.length);
            final topDir = rel.split(Platform.pathSeparator).first;
            if (topDir.isNotEmpty) {
              bookFolderPath = '$prefix$topDir';
              break;
            }
          }
        }
      }

      // If this book lives in its own app-managed folder (local_books/<Title>/),
      // remove the entire folder cleanly (including cover.jpg).
      if (bookFolderPath != null &&
          bookFolderPath.startsWith('$managedBooks${Platform.pathSeparator}')) {
        try {
          final dir = Directory(bookFolderPath);
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (e) {
          debugPrint('[LocalLibrary] delete folder failed: $e');
        }
      } else {
        for (final fp in pathsToDelete) {
          try {
            final f = File(fp);
            if (await f.exists()) await f.delete();
          } catch (e) {
            debugPrint('[LocalLibrary] delete file $fp failed: $e');
          }
        }
        if (bookFolderPath != null && !bookFolderPath.startsWith(managedImports)) {
          try {
            final dir = Directory(bookFolderPath);
            if (await dir.exists() && await dir.list().isEmpty) {
              await dir.delete();
            }
          } catch (_) {}
        }
      }
    }

    // 3. When keeping files on disk (!deleteFiles), persist the id so folder
    //    scans skip it on future runs. When deleting permanently (deleteFiles),
    //    do NOT keep it in removedBooks — otherwise re-downloading the same
    //    book to the same path would be hidden forever.
    final removedList = (prefs.getStringList(_removedBooksKey) ?? []).toSet();
    final bool changedRemoved;
    if (deleteFiles) {
      changedRemoved = removedList.remove(itemId);
    } else {
      changedRemoved = removedList.add(itemId);
    }
    if (changedRemoved) {
      await prefs.setStringList(_removedBooksKey, removedList.toList());
    }
    final addedToRemoved = !deleteFiles && changedRemoved;

    // 4. Remove matching filePaths and folder entries from every library definition.
    final libs = await getLocalLibraries();
    var foundInLibs = false;
    for (var i = 0; i < libs.length; i++) {
      final lib = Map<String, dynamic>.from(libs[i]);
      final rawPaths = ((lib['filePaths'] as List<dynamic>?) ?? []).cast<String>();
      final filteredPaths = rawPaths.where((p) {
        final candidateId = 'local_${p.hashCode.abs()}';
        return candidateId != itemId && !pathsToDelete.contains(p);
      }).toList();
      if (filteredPaths.length != rawPaths.length) {
        lib['filePaths'] = filteredPaths;
        foundInLibs = true;
      }
      if (deleteFiles && bookFolderPath != null) {
        final rawFolders = (lib['folders'] as List<dynamic>?) ?? [];
        final filteredFolders = rawFolders.where((f) {
          if (f is! Map) return true;
          return f['path'] != bookFolderPath && f['id'] != bookFolderPath;
        }).toList();
        if (filteredFolders.length != rawFolders.length) {
          lib['folders'] = filteredFolders;
          foundInLibs = true;
        }
      }
      if (foundInLibs) libs[i] = lib;
    }
    if (foundInLibs) {
      await _saveLocalLibraries(libs);
    }

    final success = foundInCache || foundInLibs || addedToRemoved || changedRemoved;
    if (success) {
      onLocalLibrariesUpdated?.call();
    }
    return success;
  }

  /// Finds the author matching [authorId] (by id or name) across local books.
  ///
  /// Searches [libraryId] if provided, otherwise all local libraries.
  /// Each book's `media["metadata"]["authors"]` list is inspected; an entry
  /// matches when `a["id"] == authorId || a["name"] == authorId`.
  /// Returns `{"id": authorId, "name": matchedName, "libraryItems": [...]}`,
  /// or `null` if no match is found.
  Future<Map<String, dynamic>?> getLocalAuthorById(
    String authorId, {
    String? libraryId,
  }) async {
    List<Map<String, dynamic>> books;
    if (libraryId != null) {
      books = await getLocalBooks(libraryId);
    } else {
      final libs = await getLocalLibraries();
      books = [];
      for (final lib in libs) {
        final id = lib['id'] as String?;
        if (id == null) continue;
        books.addAll(await getLocalBooks(id));
      }
    }

    String? matchedName;
    final matchingBooks = <Map<String, dynamic>>[];

    for (final book in books) {
      final meta = (book['media'] as Map?)?['metadata'] as Map? ?? {};
      final authors = meta['authors'] as List?;
      bool matched = false;

      if (authors != null) {
        for (final a in authors) {
          if (a is! Map) continue;
          final aId = a['id'] as String? ?? '';
          final aName = a['name'] as String? ?? '';
          if (aId == authorId || aName == authorId) {
            matchedName ??= aName.isNotEmpty ? aName : authorId;
            matched = true;
            break;
          }
        }
      }

      // Fall back to authorName string match (covers items without an
      // explicit authors list).
      if (!matched) {
        final authorName = meta['authorName'] as String? ?? '';
        if (_splitAuthorNames(authorName)
            .any((n) => n == authorId || 'author_${n.hashCode.abs()}' == authorId)) {
          matchedName ??= authorName;
          matched = true;
        }
      }

      if (matched) matchingBooks.add(book);
    }

    if (matchedName == null) return null;

    return {
      'id': authorId,
      'name': matchedName,
      'libraryItems': matchingBooks,
    };
  }

  /// Searches [libraryId] by [query] across title, author, narrator, and
  /// series name. Returns a map shaped like GDriveApiService.searchLibrary:
  /// `{"book": [...], "series": [...], "authors": [...]}`.
  Future<Map<String, dynamic>> searchLocalLibrary(
    String libraryId,
    String query, {
    int limit = 25,
  }) async {
    final books = await getLocalBooks(libraryId);
    final q = query.toLowerCase().trim();
    if (q.isEmpty) {
      return {'book': [], 'series': [], 'authors': []};
    }

    final bookMatches = <Map<String, dynamic>>[];
    final authorMap = <String, List<Map<String, dynamic>>>{};
    final seriesMap = <String, List<Map<String, dynamic>>>{};

    for (final book in books) {
      final meta = (book['media'] as Map?)?['metadata'] as Map? ?? {};
      final title = (meta['title'] as String? ?? '').toLowerCase();
      final authorName = (meta['authorName'] as String? ?? '').toLowerCase();

      final narratorsList = meta['narrators'] as List?;
      final narratorName = narratorsList != null
          ? narratorsList
              .map((n) =>
                  n is String ? n : (n as Map?)?['name'] as String? ?? '')
              .join(', ')
              .toLowerCase()
          : (meta['narratorName'] as String? ?? '').toLowerCase();

      final rawSeries = meta['series'];
      String seriesName = '';
      if (rawSeries is List && rawSeries.isNotEmpty) {
        final first = rawSeries.first;
        seriesName =
            (first is Map ? first['name'] as String? : first?.toString()) ?? '';
      } else if (rawSeries is String) {
        seriesName = rawSeries;
      }
      final seriesNameLow = seriesName.toLowerCase();

      final titleMatch = title.contains(q);
      final authorMatch = authorName.contains(q);
      final narratorMatch = narratorName.contains(q);
      final seriesMatch = seriesNameLow.contains(q);

      if (titleMatch || authorMatch || narratorMatch || seriesMatch) {
        bookMatches.add({'libraryItem': book});
      }

      // Collect author hits.
      if (authorMatch) {
        for (final a in _splitAuthorNames(meta['authorName'] as String? ?? '')) {
          if (a.toLowerCase().contains(q)) {
            authorMap.putIfAbsent(a, () => []).add(book);
          }
        }
      }

      // Collect series hits.
      if (seriesMatch && seriesName.isNotEmpty) {
        seriesMap.putIfAbsent(seriesName, () => []).add(book);
      }
    }

    final authorResults = authorMap.entries.take(limit).map((e) {
      final aId = 'author_${e.key.hashCode.abs()}';
      return {
        'author': {
          'id': aId,
          'name': e.key,
          'numBooks': e.value.length,
        },
      };
    }).toList();

    final seriesResults = seriesMap.entries.take(limit).map((e) {
      final sId = 'series_${e.key.hashCode.abs()}';
      return {
        'series': {
          'id': sId,
          'name': e.key,
          'numBooks': e.value.length,
        },
        'books': e.value.map((b) => {'libraryItem': b}).toList(),
      };
    }).toList();

    return {
      'book': bookMatches.take(limit).toList(),
      'series': seriesResults,
      'authors': authorResults,
    };
  }

  // ── Filter / Authors / Series helpers ────────────────────────────────────

  static List<String> _splitAuthorNames(String raw) {
    if (raw.isEmpty) return const [];
    return raw
        .split(RegExp(r'\s*(?:,|;|&|\band\b)\s*', caseSensitive: false))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s.toLowerCase() != 'local device')
        .toList();
  }

  /// Returns filter metadata aggregated from all books in [libraryId].
  Future<Map<String, dynamic>> getLocalFilterData(String libraryId) async {
    final books = await getLocalBooks(libraryId);
    final authors = <String>{};
    final genres = <String>{};
    final narrators = <String>{};
    final series = <String>{};

    for (final item in books) {
      final meta = (item['media'] as Map?)?['metadata'] as Map? ?? {};
      final authorName = meta['authorName'] as String? ?? '';
      for (final a in _splitAuthorNames(authorName)) {
        authors.add(a);
      }
      final narratorName = meta['narratorName'] as String? ?? '';
      final narratorsList = meta['narrators'] as List?;
      if (narratorsList != null) {
        for (final n in narratorsList) {
          final ns = n is String ? n : (n as Map?)?['name'] as String? ?? '';
          if (ns.isNotEmpty) narrators.add(ns);
        }
      } else {
        for (final n in _splitAuthorNames(narratorName)) {
          narrators.add(n);
        }
      }
      final rawSeries = meta['series'];
      if (rawSeries is List) {
        for (final s in rawSeries) {
          final sName = s is Map ? (s['name'] as String? ?? '') : s.toString();
          if (sName.isNotEmpty) series.add(sName);
        }
      } else if (rawSeries is String && rawSeries.isNotEmpty) {
        series.add(rawSeries);
      }
      final rawGenres = meta['genres'];
      if (rawGenres is List) {
        for (final g in rawGenres) {
          final gs = g.toString().trim();
          if (gs.isNotEmpty) genres.add(gs);
        }
      }
    }

    return {
      'authors': authors.map((a) => {'id': a, 'name': a}).toList(),
      'genres': genres.map((g) => {'id': g, 'name': g}).toList(),
      'tags': const <dynamic>[],
      'series': series.map((s) => {'id': s, 'name': s}).toList(),
      'narrators': narrators.map((n) => {'id': n, 'name': n}).toList(),
    };
  }

  /// Returns a paginated series list for [libraryId].
  Future<Map<String, dynamic>> getLocalSeries(
    String libraryId, {
    int page = 0,
    int limit = 100,
  }) async {
    final books = await getLocalBooks(libraryId);
    final seriesMap = <String, List<Map<String, dynamic>>>{};
    final seriesDuration = <String, double>{};
    final seriesAdded = <String, int>{};

    for (final item in books) {
      final meta = (item['media'] as Map?)?['metadata'] as Map? ?? {};
      final rawSeries = meta['series'];
      String? sName;
      String? sSeq;
      if (rawSeries is List && rawSeries.isNotEmpty) {
        final first = rawSeries.first;
        if (first is Map) {
          sName = first['name'] as String?;
          sSeq = first['sequence']?.toString();
        }
      } else if (rawSeries is String && rawSeries.isNotEmpty) {
        sName = rawSeries;
      }
      if (sName == null || sName.isEmpty) continue;

      final dur = ((item['media'] as Map?)?['duration'] as num?)?.toDouble() ?? 0.0;
      final addedAt = (item['addedAt'] as num?)?.toInt() ?? 0;
      final key = sName.trim();
      seriesMap.putIfAbsent(key, () => []);
      final bookEntry = Map<String, dynamic>.from(item);
      if (sSeq != null) bookEntry['seriesSequence'] = sSeq;
      seriesMap[key]!.add(bookEntry);
      seriesDuration[key] = (seriesDuration[key] ?? 0.0) + dur;
      if ((seriesAdded[key] ?? 0) < addedAt) seriesAdded[key] = addedAt;
    }

    final results = seriesMap.entries.map((e) {
      final sName = e.key;
      final sId = 'series_${sName.hashCode.abs()}';
      return <String, dynamic>{
        'id': sId,
        'name': sName,
        'nameIgnorePrefix': sName,
        'books': e.value,
        'totalDuration': seriesDuration[sName] ?? 0.0,
        'addedAt': seriesAdded[sName] ?? 0,
      };
    }).toList();

    results.sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));

    final total = results.length;
    final start = (page * limit).clamp(0, total);
    final end = (start + limit).clamp(0, total);
    return {
      'results': results.sublist(start, end),
      'total': total,
    };
  }

  /// Returns a list of author maps `{id, name, numBooks}` for [libraryId].
  ///
  /// The `id` field is set to the author name itself so that
  /// [getLocalAuthorById] can resolve an author by passing either the name
  /// or the generated `author_<hash>` id.
  Future<List<dynamic>> getLocalAuthors(String libraryId) async {
    final books = await getLocalBooks(libraryId);
    final authorMap = <String, int>{};
    for (final item in books) {
      final meta = (item['media'] as Map?)?['metadata'] as Map? ?? {};
      final authorName = meta['authorName'] as String? ?? '';
      for (final a in _splitAuthorNames(authorName)) {
        authorMap[a] = (authorMap[a] ?? 0) + 1;
      }
    }
    // Use the author name as id so lookups by name resolve without decoding.
    final list = authorMap.entries.map((e) => <String, dynamic>{
          'id': e.key,
          'name': e.key,
          'numBooks': e.value,
        }).toList();
    list.sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
    return list;
  }

  Future<void> removeLocalFolder(String libraryId, String folderId) async {
    final libs = await getLocalLibraries();
    final idx = libs.indexWhere((l) => l['id'] == libraryId);
    if (idx == -1) return;
    final lib = Map<String, dynamic>.from(libs[idx]);
    final folders = ((lib['folders'] as List<dynamic>?) ?? [])
        .map((f) => Map<String, dynamic>.from(f as Map))
        .where((f) => f['id'] != folderId && f['path'] != folderId)
        .toList();
    final files = ((lib['filePaths'] as List<dynamic>?) ?? []).cast<String>();
    if (folders.isEmpty && files.isEmpty) {
      await removeLocalLibrary(libraryId);
      return;
    }
    lib['folders'] = folders;
    libs[idx] = lib;
    await _saveLocalLibraries(libs);
    await scanLocalLibrary(libraryId);
  }

  Future<void> removeLocalLibrary(String libraryId) async {
    final libs = await getLocalLibraries();
    libs.removeWhere((l) => l['id'] == libraryId);
    await _saveLocalLibraries(libs);
    _cachedBooks.remove(libraryId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_booksKeyPrefix$libraryId');
    onLocalLibrariesUpdated?.call();
  }

  Future<int> getLocalLibraryBooksCount(String libraryId) async {
    final books = await getLocalBooks(libraryId);
    return books.length;
  }

  Future<List<Map<String, dynamic>>> getLocalBooks(String libraryId) async {
    final cached = _cachedBooks[libraryId];
    if (cached != null) return cached;

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_booksKeyPrefix$libraryId');
    if (raw != null) {
      try {
        final list = (jsonDecode(raw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        // Coerce any stale String series values to List<Map> so BookDetailSheet
        // can safely cast metadata["series"] as List<dynamic>.
        for (final item in list) {
          final media = item['media'];
          if (media is Map) {
            final meta = media['metadata'];
            if (meta is Map) {
              final s = meta['series'];
              if (s is String && s.isNotEmpty) {
                meta['series'] = [
                  {'id': 'series_${s.hashCode.abs()}', 'name': s}
                ];
              }
            }
          }
        }
        _cachedBooks[libraryId] = list;
        return list;
      } catch (_) {}
    }
    return scanLocalLibrary(libraryId);
  }

  Future<List<Map<String, dynamic>>> scanLocalLibrary(String libraryId) async {
    final libs = await getLocalLibraries();
    final lib = libs.where((l) => l['id'] == libraryId).firstOrNull;
    if (lib == null) return const [];

    // Load the persistent removal set so folder-scanned books that were
    // explicitly deleted by the user stay gone after a rescan.
    final prefs0 = await SharedPreferences.getInstance();
    final removedSet = (prefs0.getStringList(_removedBooksKey) ?? []).toSet();

    final books = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    // Tracks (basename, fileSize) signatures to avoid adding a filePaths entry
    // that is a copy of a file already represented by a folder scan (e.g. the
    // local_imports copy created by Android ACTION_VIEW vs the original in a
    // scanned folder).
    final seenSignatures = <String>{};

    // Consolidate any legacy per-book `.../local_books/<Title>` folder entries
    // into the single `.../local_books` root folder.
    final appSupport = await getApplicationSupportDirectory();
    final torrentBooksRoot =
        '${appSupport.path}${Platform.pathSeparator}local_books';
    final torrentBooksPrefix = '$torrentBooksRoot${Platform.pathSeparator}';
    final rawFolders = (lib['folders'] as List<dynamic>? ?? [])
        .whereType<Map>()
        .map((f) => Map<String, dynamic>.from(f))
        .toList();
    if (rawFolders.any((f) {
      final p = (f['path'] ?? f['id'])?.toString() ?? '';
      return p.startsWith(torrentBooksPrefix);
    })) {
      rawFolders.removeWhere((f) {
        final p = (f['path'] ?? f['id'])?.toString() ?? '';
        return p.startsWith(torrentBooksPrefix);
      });
      if (!rawFolders.any(
          (f) => (f['path'] ?? f['id'])?.toString() == torrentBooksRoot)) {
        rawFolders.add({
          'id': torrentBooksRoot,
          'name': (lib['name'] as String?) ?? 'Local Books',
          'path': torrentBooksRoot,
        });
      }
      final libIdx = libs.indexWhere((l) => l['id'] == libraryId);
      if (libIdx != -1) {
        final updatedLib = Map<String, dynamic>.from(libs[libIdx]);
        updatedLib['folders'] = rawFolders;
        libs[libIdx] = updatedLib;
        await _saveLocalLibraries(libs);
      }
    }

    // 1. Scan folders
    for (final rf in rawFolders) {
      final path = (rf['path'] ?? rf['id'])?.toString() ?? '';
      if (path.isEmpty) continue;
      final rootDir = Directory(path);
      if (!await rootDir.exists()) continue;

      await _scanDir(rootDir, libraryId, books, seenIds, isRoot: true);
    }

    // Record (basename, size) signatures from everything added by folder scans.
    for (final book in books) {
      final media = book['media'] as Map?;
      final tracks = media?['tracks'] as List?;
      if (tracks != null) {
        for (final t in tracks) {
          if (t is Map) {
            final meta = t['metadata'] as Map?;
            final fname = meta?['filename'] as String?;
            final size = meta?['size'];
            if (fname != null && size != null) seenSignatures.add('$fname:$size');
          }
        }
      }
      final ebookFile = media?['ebookFile'] as Map?;
      if (ebookFile != null) {
        final meta = ebookFile['metadata'] as Map?;
        final fname = meta?['filename'] as String?;
        final size = meta?['size'];
        if (fname != null && size != null) seenSignatures.add('$fname:$size');
      }
    }

    // 2. Scan individual picked filePaths
    final filePaths = ((lib['filePaths'] as List<dynamic>?) ?? []).cast<String>();
    for (final path in filePaths) {
      final f = File(path);
      if (!await f.exists()) continue;
      // Skip if a file with the same basename and size was already added from
      // a folder scan (deduplicates ACTION_VIEW copies vs picker originals).
      try {
        final fname = path.split(Platform.pathSeparator).last;
        final sz = await f.length();
        final sig = '$fname:$sz';
        if (!seenSignatures.add(sig)) continue;
      } catch (_) {}
      final item = await _itemFromSingleFile(f, libraryId);
      if (item != null && seenIds.add(item['id'] as String)) {
        books.add(item);
      }
    }

    // Filter out books the user has explicitly removed, and surface any that
    // still exist on disk as "rediscovered" so the user can restore them.
    final rediscovered = <Map<String, dynamic>>[];
    if (removedSet.isNotEmpty) {
      books.removeWhere((b) {
        final isRemoved = removedSet.contains(b['id'] as String? ?? '');
        if (isRemoved) rediscovered.add(b);
        return isRemoved;
      });
    }
    GDriveApiService.setLocalRediscoveredBooks(libraryId, rediscovered);

    _cachedBooks[libraryId] = books;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_booksKeyPrefix$libraryId', jsonEncode(books));
    onLocalLibrariesUpdated?.call();
    scheduleEnrichment();
    return books;
  }

  Future<void> _scanDir(
    Directory dir,
    String libraryId,
    List<Map<String, dynamic>> out,
    Set<String> seenIds, {
    bool isRoot = false,
  }) async {
    List<FileSystemEntity> entities;
    try {
      entities = await dir.list(followLinks: false).toList();
    } catch (_) {
      return;
    }

    final audioFiles = <File>[];
    final ebookFiles = <File>[];
    final subdirs = <Directory>[];
    File? coverFile;

    for (final e in entities) {
      if (e is Directory) {
        subdirs.add(e);
      } else if (e is File) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (isCoverName(name)) {
          coverFile ??= e;
        } else if (isAudioName(name)) {
          audioFiles.add(e);
        } else if (isEbookName(name)) {
          ebookFiles.add(e);
        }
      }
    }

    if (!isRoot && audioFiles.isNotEmpty) {
      audioFiles.sort((a, b) => a.path.compareTo(b.path));
      final folderName = dir.path.split(Platform.pathSeparator).last;
      final parentName = dir.parent.path.split(Platform.pathSeparator).last;
      final id = 'local_book_${dir.path.hashCode.abs()}';

      // Parse full metadata from the first audio file for the folder book
      var folderTitle = folderName;
      var folderAuthor = parentName.isNotEmpty ? parentName : 'Local Device';
      String? folderDescription;
      List<String>? folderNarrators;
      String? folderSeries;
      String? folderSeriesSequence;
      List<String>? folderGenres;
      String? folderPublisher;
      String? folderPublishedYear;
      String? resolvedCoverPath = coverFile?.path;

      var folderChapters = <Map<String, dynamic>>[];
      try {
        final meta = await GDriveMetadataParser.parseMetadata(
          fileUrl: Uri.file(audioFiles.first.path).toString(),
          extractCoverBytes: resolvedCoverPath == null,
        ).timeout(const Duration(seconds: 3), onTimeout: () => null);
        if (meta != null) {
          if (meta.chapters.isNotEmpty) {
            folderChapters = meta.chapters
                .map((c) => Map<String, dynamic>.from(c))
                .toList();
          }
          // Prefer metadata from embedded tags over folder/parent name
          if ((meta.album ?? meta.title ?? '').isNotEmpty) {
            folderTitle = (meta.album ?? meta.title)!;
          }
          if ((meta.author ?? '').isNotEmpty) folderAuthor = meta.author!;
          if ((meta.description ?? '').isNotEmpty) {
            folderDescription = meta.description;
          }
          if ((meta.narrator ?? '').isNotEmpty) {
            folderNarrators = meta.narrator!
                .split(RegExp(r'\s*[,;]\s*'))
                .map((n) => n.trim())
                .where((n) => n.isNotEmpty)
                .toList();
          }
          if ((meta.series ?? '').isNotEmpty) folderSeries = meta.series;
          if ((meta.seriesPart ?? '').isNotEmpty) {
            folderSeriesSequence = meta.seriesPart;
          }
          if (meta.genres.isNotEmpty) folderGenres = meta.genres;
          if ((meta.publisher ?? '').isNotEmpty) folderPublisher = meta.publisher;
          if ((meta.publishedYear ?? '').isNotEmpty) {
            folderPublishedYear = meta.publishedYear;
          }
          // Save embedded cover bytes to disk if no cover file found
          if (resolvedCoverPath == null &&
              meta.coverBytes != null &&
              meta.coverBytes!.isNotEmpty) {
            try {
              final appSupport = await getApplicationSupportDirectory();
              final coversDir = Directory('${appSupport.path}/local_covers');
              if (!await coversDir.exists()) {
                await coversDir.create(recursive: true);
              }
              final imgExt =
                  (meta.coverMimeType ?? '').contains('png') ? 'png' : 'jpg';
              final savedCover = File('${coversDir.path}/$id.$imgExt');
              await savedCover.writeAsBytes(meta.coverBytes!);
              resolvedCoverPath = savedCover.path;
            } catch (_) {}
          }
        }
      } catch (_) {}

      final tracks = <Map<String, dynamic>>[];
      var offset = 0.0;
      var totalSize = 0;
      for (var i = 0; i < audioFiles.length; i++) {
        final f = audioFiles[i];
        final len = await f.length();
        totalSize += len;
        final estDur = len > 0 ? (len / 16000.0) : 0.0;
        final fname = f.path.split(Platform.pathSeparator).last;
        final ext = fname.contains('.') ? fname.split('.').last.toLowerCase() : 'mp3';
        tracks.add({
          'index': i + 1,
          'startOffset': offset,
          'duration': estDur,
          'title': fname.replaceAll(RegExp(r'\.[^.]+$'), ''),
          'contentUrl': Uri.file(f.path).toString(),
          'mimeType': _mimeForAudioExt(ext),
          'localPath': f.path,
          'metadata': {'filename': fname, 'ext': '.$ext', 'size': len},
        });
        offset += estDur;
      }

      if (tracks.length == 1) {
        try {
          final meta = await GDriveMetadataParser.parseMetadata(
            fileUrl: Uri.file(audioFiles.first.path).toString(),
          ).timeout(const Duration(seconds: 3), onTimeout: () => null);
          if (meta != null && meta.duration > 0) {
            offset = meta.duration;
            tracks[0]['duration'] = meta.duration;
          }
          if (folderChapters.isEmpty && meta != null && meta.chapters.isNotEmpty) {
            folderChapters = meta.chapters
                .map((c) => Map<String, dynamic>.from(c))
                .toList();
          }
        } catch (_) {}
      }
      if (folderChapters.isEmpty && tracks.length > 1) {
        folderChapters = [
          for (var i = 0; i < tracks.length; i++)
            {
              'id': i,
              'start': (tracks[i]['startOffset'] as num?)?.toDouble() ?? 0.0,
              'end': ((tracks[i]['startOffset'] as num?)?.toDouble() ?? 0.0) +
                  ((tracks[i]['duration'] as num?)?.toDouble() ?? 0.0),
              'title': (tracks[i]['title'] as String?) ?? 'Chapter ${i + 1}',
            },
        ];
      }

      final ebookMap = ebookFiles.isNotEmpty
          ? _ebookMapForFile(ebookFiles.first, await ebookFiles.first.length())
          : null;

      if (seenIds.add(id)) {
        out.add(_buildAbsItem(
          id: id,
          libraryId: libraryId,
          title: folderTitle,
          author: folderAuthor,
          coverPath: resolvedCoverPath,
          tracks: tracks,
          chapters: folderChapters,
          duration: offset,
          size: totalSize,
          ebookFile: ebookMap,
          description: folderDescription,
          narrators: folderNarrators,
          series: folderSeries,
          seriesSequence: folderSeriesSequence,
          genres: folderGenres,
          publisher: folderPublisher,
          publishedYear: folderPublishedYear,
        ));
      }
    } else {
      for (final af in audioFiles) {
        final item = await _itemFromSingleFile(af, libraryId, coverFile: coverFile);
        if (item != null && seenIds.add(item['id'] as String)) {
          out.add(item);
        }
      }
      for (final ef in ebookFiles) {
        final item = await _itemFromSingleFile(ef, libraryId, coverFile: coverFile);
        if (item != null && seenIds.add(item['id'] as String)) {
          out.add(item);
        }
      }
    }

    for (final sub in subdirs) {
      await _scanDir(sub, libraryId, out, seenIds, isRoot: false);
    }
  }

  Future<Map<String, dynamic>?> _itemFromSingleFile(
    File f,
    String libraryId, {
    File? coverFile,
  }) async {
    final fname = f.path.split(Platform.pathSeparator).last;
    final cleanTitle = fname.replaceAll(RegExp(r'\.[^.]+$'), '');
    final len = await f.length();
    final id = 'local_${f.path.hashCode.abs()}';

    if (isAudioName(fname)) {
      final ext = fname.contains('.') ? fname.split('.').last.toLowerCase() : 'mp3';
      var dur = len > 0 ? (len / 16000.0) : 0.0;
      var title = cleanTitle;
      var author = 'Local Device';
      String? description;
      List<String>? narrators;
      String? series;
      String? seriesSequence;
      List<String>? genres;
      String? publisher;
      String? publishedYear;
      String? resolvedCoverPath = coverFile?.path;
      var chapters = <Map<String, dynamic>>[];
      try {
        final meta = await GDriveMetadataParser.parseMetadata(
          fileUrl: Uri.file(f.path).toString(),
          extractCoverBytes: resolvedCoverPath == null,
        ).timeout(const Duration(seconds: 3), onTimeout: () => null);
        if (meta != null) {
          if (meta.duration > 0) dur = meta.duration;
          if (meta.chapters.isNotEmpty) {
            chapters = meta.chapters
                .map((c) => Map<String, dynamic>.from(c))
                .toList();
          }
          if ((meta.title ?? '').isNotEmpty) title = meta.title!;
          if ((meta.author ?? '').isNotEmpty) author = meta.author!;
          if ((meta.description ?? '').isNotEmpty) description = meta.description;
          if ((meta.narrator ?? '').isNotEmpty) {
            narrators = meta.narrator!
                .split(RegExp(r'\s*[,;]\s*'))
                .map((n) => n.trim())
                .where((n) => n.isNotEmpty)
                .toList();
          }
          if ((meta.series ?? '').isNotEmpty) series = meta.series;
          if ((meta.seriesPart ?? '').isNotEmpty) seriesSequence = meta.seriesPart;
          if (meta.genres.isNotEmpty) genres = meta.genres;
          if ((meta.publisher ?? '').isNotEmpty) publisher = meta.publisher;
          if ((meta.publishedYear ?? '').isNotEmpty) publishedYear = meta.publishedYear;
          // Save embedded cover bytes to disk
          if (resolvedCoverPath == null &&
              meta.coverBytes != null &&
              meta.coverBytes!.isNotEmpty) {
            try {
              final appSupport = await getApplicationSupportDirectory();
              final coversDir =
                  Directory('${appSupport.path}/local_covers');
              if (!await coversDir.exists()) {
                await coversDir.create(recursive: true);
              }
              final imgExt = (meta.coverMimeType ?? '').contains('png')
                  ? 'png'
                  : 'jpg';
              final coverFile2 =
                  File('${coversDir.path}/$id.$imgExt');
              await coverFile2.writeAsBytes(meta.coverBytes!);
              resolvedCoverPath = coverFile2.path;
            } catch (_) {}
          }
        }
      } catch (_) {}
      final tracks = [
        {
          'index': 1,
          'startOffset': 0.0,
          'duration': dur,
          'title': title,
          'contentUrl': Uri.file(f.path).toString(),
          'mimeType': _mimeForAudioExt(ext),
          'localPath': f.path,
          'metadata': {'filename': fname, 'ext': '.$ext', 'size': len},
        }
      ];
      return _buildAbsItem(
        id: id,
        libraryId: libraryId,
        title: title,
        author: author,
        coverPath: resolvedCoverPath,
        tracks: tracks,
        chapters: chapters,
        duration: dur,
        size: len,
        description: description,
        narrators: narrators,
        series: series,
        seriesSequence: seriesSequence,
        genres: genres,
        publisher: publisher,
        publishedYear: publishedYear,
      );
    }

    if (isEbookName(fname)) {
      String epubTitle = cleanTitle;
      String epubAuthor = 'Local Device';
      String? epubDescription;
      String? epubPublisher;
      String? epubYear;
      String? epubCoverPath = coverFile?.path;
      String? epubLanguage;
      String? epubSeries;
      String? epubSeriesSequence;

      if (fname.toLowerCase().endsWith('.epub')) {
        try {
          final extracted = await _extractEpubMetadata(f, id);
          if ((extracted['title'] ?? '').isNotEmpty) {
            epubTitle = extracted['title']!;
          }
          if ((extracted['author'] ?? '').isNotEmpty) {
            epubAuthor = extracted['author']!;
          }
          if ((extracted['description'] ?? '').isNotEmpty) {
            epubDescription = extracted['description'];
          }
          if ((extracted['publisher'] ?? '').isNotEmpty) {
            epubPublisher = extracted['publisher'];
          }
          if ((extracted['publishedYear'] ?? '').isNotEmpty) {
            epubYear = extracted['publishedYear'];
          }
          if (epubCoverPath == null &&
              (extracted['coverPath'] ?? '').isNotEmpty) {
            epubCoverPath = extracted['coverPath'];
          }
          if ((extracted['language'] ?? '').isNotEmpty) {
            epubLanguage = extracted['language'];
          }
          if ((extracted['series'] ?? '').isNotEmpty) {
            epubSeries = extracted['series'];
          }
          if ((extracted['seriesSequence'] ?? '').isNotEmpty) {
            epubSeriesSequence = extracted['seriesSequence'];
          }
        } catch (_) {}
      }

      return _buildAbsItem(
        id: id,
        libraryId: libraryId,
        title: epubTitle,
        author: epubAuthor,
        coverPath: epubCoverPath,
        tracks: const [],
        duration: 0.0,
        size: len,
        ebookFile: _ebookMapForFile(f, len),
        description: epubDescription,
        publisher: epubPublisher,
        publishedYear: epubYear,
        language: epubLanguage,
        series: epubSeries,
        seriesSequence: epubSeriesSequence,
      );
    }
    return null;
  }

  /// Extracts metadata and cover from an EPUB file using the OPF package document.
  /// Returns a map with keys: title, author, description, publisher, publishedYear, coverPath.
  Future<Map<String, String>> _extractEpubMetadata(File epubFile, String itemId) async {
    final result = <String, String>{};
    try {
      final bytes = await epubFile.readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes);

      // 1. Parse META-INF/container.xml to find OPF rootfile path
      final containerEntry = archive.findFile('META-INF/container.xml');
      if (containerEntry == null) return result;
      final containerDoc = xml.XmlDocument.parse(
        utf8.decode(containerEntry.content as List<int>),
      );
      final rootfileEl = containerDoc
          .findAllElements('rootfile')
          .firstOrNull;
      if (rootfileEl == null) return result;
      final opfPath = rootfileEl.getAttribute('full-path') ?? '';
      if (opfPath.isEmpty) return result;

      // 2. Parse OPF document
      final opfEntry = archive.findFile(opfPath);
      if (opfEntry == null) return result;
      final opfDoc = xml.XmlDocument.parse(
        utf8.decode(opfEntry.content as List<int>),
      );

      // 3. Extract dc: metadata – match by local name so EPUBs that omit the
      //    "dc:" namespace prefix (or use a different prefix) are handled too.
      String firstText(String localName) {
        final lower = localName.toLowerCase();
        return opfDoc
                .findAllElements(localName,
                    namespace: 'http://purl.org/dc/elements/1.1/')
                .firstOrNull
                ?.innerText
                .trim() ??
            opfDoc
                .findAllElements('*')
                .where((e) => e.name.local.toLowerCase() == lower)
                .firstOrNull
                ?.innerText
                .trim() ??
            '';
      }

      final rawTitle = firstText('title');
      final rawAuthor = firstText('creator');
      final rawDescription = firstText('description');
      final rawPublisher = firstText('publisher');
      final rawDate = firstText('date');

      if (rawTitle.isNotEmpty) result['title'] = rawTitle;
      if (rawAuthor.isNotEmpty) result['author'] = rawAuthor;
      if (rawDescription.isNotEmpty) {
        // Strip HTML tags from description
        result['description'] =
            rawDescription.replaceAll(RegExp(r'<[^>]+>'), '').trim();
      }
      if (rawPublisher.isNotEmpty) result['publisher'] = rawPublisher;
      if (rawDate.isNotEmpty) {
        // Extract year from ISO date string (e.g. "2023-05-01" -> "2023")
        final yearMatch = RegExp(r'\b(\d{4})\b').firstMatch(rawDate);
        if (yearMatch != null) result['publishedYear'] = yearMatch.group(1)!;
      }

      // dc:language
      final rawLanguage = firstText('language');
      if (rawLanguage.isNotEmpty) result['language'] = rawLanguage;

      // Series: calibre:series meta tag or EPUB 3 belongs-to-collection
      String? seriesName;
      String? seriesIndex;

      final calibreSeriesMeta = opfDoc
          .findAllElements('meta')
          .where((e) => e.getAttribute('name') == 'calibre:series')
          .firstOrNull;
      if (calibreSeriesMeta != null) {
        seriesName = calibreSeriesMeta.getAttribute('content')?.trim();
      }
      final calibreIndexMeta = opfDoc
          .findAllElements('meta')
          .where((e) => e.getAttribute('name') == 'calibre:series_index')
          .firstOrNull;
      if (calibreIndexMeta != null) {
        seriesIndex = calibreIndexMeta.getAttribute('content')?.trim();
      }
      if (seriesName == null || seriesName.isEmpty) {
        final belongsMeta = opfDoc
            .findAllElements('meta')
            .where((e) {
              final prop = e.getAttribute('property') ?? '';
              final name = (e.getAttribute('name') ?? '').toLowerCase();
              return prop == 'belongs-to-collection' ||
                  name == 'belongs-to-collection';
            })
            .firstOrNull;
        if (belongsMeta != null) {
          final val = (belongsMeta.getAttribute('content') ??
                  belongsMeta.innerText)
              .trim();
          if (val.isNotEmpty) seriesName = val;
        }
      }
      if (seriesName != null && seriesName.isNotEmpty) {
        result['series'] = seriesName;
      }
      if (seriesIndex != null && seriesIndex.isNotEmpty) {
        result['seriesSequence'] = seriesIndex;
      }

      // OPF base directory for resolving relative hrefs
      final opfDir = opfPath.contains('/')
          ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1)
          : '';

      String? coverHref;

      // Strategy A: <meta name="cover" content="<item-id>">
      final coverMeta = opfDoc
          .findAllElements('meta')
          .where((e) => e.getAttribute('name') == 'cover')
          .firstOrNull;
      if (coverMeta != null) {
        final coverId = coverMeta.getAttribute('content') ?? '';
        if (coverId.isNotEmpty) {
          final item = opfDoc
              .findAllElements('item')
              .where((e) => e.getAttribute('id') == coverId)
              .firstOrNull;
          coverHref = item?.getAttribute('href');
        }
      }

      // Strategy B: manifest item with properties="cover-image"
      if (coverHref == null) {
        final item = opfDoc
            .findAllElements('item')
            .where((e) {
              final props = e.getAttribute('properties') ?? '';
              return props.split(' ').contains('cover-image');
            })
            .firstOrNull;
        coverHref = item?.getAttribute('href');
      }

      // Strategy C: manifest item whose id or href contains "cover"
      if (coverHref == null) {
        final item = opfDoc
            .findAllElements('item')
            .where((e) {
              final id2 = (e.getAttribute('id') ?? '').toLowerCase();
              final href = (e.getAttribute('href') ?? '').toLowerCase();
              final mt = (e.getAttribute('media-type') ?? '').toLowerCase();
              return mt.startsWith('image/') &&
                  (id2.contains('cover') || href.contains('cover'));
            })
            .firstOrNull;
        coverHref = item?.getAttribute('href');
      }

      if (coverHref != null && coverHref.isNotEmpty) {
        // Resolve href relative to OPF directory
        final fullCoverPath = coverHref.startsWith('/')
            ? coverHref.substring(1)
            : '$opfDir$coverHref';
        // URL-decode the path (some EPUBs use %20 etc.)
        final decodedPath = Uri.decodeComponent(fullCoverPath);
        final coverEntry = archive.findFile(decodedPath);
        if (coverEntry != null) {
          final coverBytes = coverEntry.content as List<int>;
          // Determine extension from href
          final ext = coverHref.contains('.')
              ? coverHref.split('.').last.toLowerCase().split('?').first
              : 'jpg';
          final appSupport = await getApplicationSupportDirectory();
          final coversDir = Directory('${appSupport.path}/local_covers');
          if (!await coversDir.exists()) {
            await coversDir.create(recursive: true);
          }
          final coverFile = File('${coversDir.path}/$itemId.$ext');
          await coverFile.writeAsBytes(coverBytes);
          result['coverPath'] = coverFile.path;
        }
      }
    } catch (e) {
      debugPrint('[LocalLibrary] EPUB metadata extraction failed: $e');
    }
    return result;
  }

  Map<String, dynamic> _ebookMapForFile(File f, int size) {
    final fname = f.path.split(Platform.pathSeparator).last;
    final ext = fname.contains('.') ? fname.split('.').last.toLowerCase() : 'epub';
    return {
      'ino': f.path,
      'ebookFormat': ext,
      'metadata': {
        'filename': fname,
        'ext': '.$ext',
        'size': size,
      },
    };
  }

  Map<String, dynamic> _buildAbsItem({
    required String id,
    required String libraryId,
    required String title,
    required String author,
    String? coverPath,
    required List<Map<String, dynamic>> tracks,
    List<Map<String, dynamic>> chapters = const [],
    required double duration,
    required int size,
    Map<String, dynamic>? ebookFile,
    String? description,
    String? publisher,
    String? publishedYear,
    List<String>? narrators,
    String? series,
    String? seriesSequence,
    String? language,
    List<String>? genres,
  }) {
    return {
      'id': id,
      'ino': id,
      'libraryId': libraryId,
      'mediaType': 'book',
      'isLocal': true,
      'isDeviceOnly': true,
      'addedAt': DateTime.now().millisecondsSinceEpoch,
      if (coverPath != null) '_localCoverUrl': coverPath,
      'media': {
        'coverPath': coverPath,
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
          'genres': genres ?? const <String>[],
          if (description != null && description.isNotEmpty)
            'description': description,
          if (publisher != null && publisher.isNotEmpty) 'publisher': publisher,
          if (publishedYear != null && publishedYear.isNotEmpty)
            'publishedYear': publishedYear,
          if (narrators != null && narrators.isNotEmpty) ...{
            'narrators': narrators,
            'narratorName': narrators.join(', '),
          },
          if (series != null && series.isNotEmpty) ...{
            'series': [
              {
                'id': 'series_${series.hashCode.abs()}',
                'name': series,
                if (seriesSequence != null && seriesSequence.isNotEmpty)
                  'sequence': seriesSequence,
              }
            ],
            'seriesName': series,
          },
          if (seriesSequence != null && seriesSequence.isNotEmpty)
            'seriesSequence': seriesSequence,
          if (language != null && language.isNotEmpty) 'language': language,
        },
        'audioFiles': tracks,
        'tracks': tracks,
        'chapters': chapters,
        'duration': duration,
        'size': size,
        'numAudioFiles': tracks.length,
        if (ebookFile != null) 'ebookFile': ebookFile,
      },
    };
  }

  Future<Map<String, dynamic>?> getLocalItem(String itemId) async {
    for (final list in _cachedBooks.values) {
      final hit = list.where((b) => b['id'] == itemId).firstOrNull;
      if (hit != null) return hit;
    }
    final libs = await getLocalLibraries();
    for (final lib in libs) {
      final id = lib['id'] as String?;
      if (id == null) continue;
      final books = await getLocalBooks(id);
      final hit = books.where((b) => b['id'] == itemId).firstOrNull;
      if (hit != null) return hit;
    }
    return null;
  }

  Future<Map<String, dynamic>?> startLocalPlaybackSession(
    String itemId, {
    double? startOffset,
  }) async {
    final item = await getLocalItem(itemId);
    if (item == null) return null;
    final media = item['media'] as Map<String, dynamic>? ?? {};
    final prog = await getLocalProgress(itemId);
    final currentTime =
        startOffset ?? (prog?['currentTime'] as num?)?.toDouble() ?? 0.0;
    return {
      'id': 'session_$itemId',
      'libraryItemId': itemId,
      'mediaType': 'book',
      'mediaMetadata': media['metadata'] ?? {},
      'audioTracks': media['tracks'] ?? media['audioFiles'] ?? [],
      'chapters': media['chapters'] ?? [],
      'duration': (media['duration'] as num?)?.toDouble() ?? 0.0,
      'currentTime': currentTime,
    };
  }

  // ── Hybrid Progress Sync for Local Books ───────────────────────────────────

  Future<void> saveLocalProgressHybrid(
    String itemId,
    Map<String, dynamic> data,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(data);
    await prefs.setString('$_progressPrefix$itemId', encoded);

    final cur = (data['currentTime'] as num?)?.toDouble() ?? 0.0;
    final dur = (data['duration'] as num?)?.toDouble() ?? 0.0;
    final prog = (data['progress'] as num?)?.toDouble() ?? 0.0;
    final fin = data['isFinished'] == true;

    if (FirebaseSyncService.instance.isReady) {
      await prefs.setString('gdrive_progress_$itemId', encoded);
      final ebProg = (data['ebookProgress'] as num?)?.toDouble();
      final ebLoc = data['ebookLocation'] as String?;
      if (cur > 0 || dur > 0 || fin) {
        FirebaseSyncService.instance.recordProgress(
          bookId: itemId,
          currentTime: cur,
          duration: dur,
          progress: prog,
          ebookLocation: ebLoc,
          ebookProgress: ebProg,
          isFinished: fin,
          immediate: false,
        );
      } else if (ebProg != null && ebProg > 0 && ebLoc != null) {
        FirebaseSyncService.instance.recordEbookProgress(
          bookId: itemId,
          ebookLocation: ebLoc,
          ebookProgress: ebProg,
          isFinished: fin,
          immediate: false,
        );
      }
    }
    if (MegaClient.instance.isLoggedIn) {
      await prefs.setString('mega_progress_$itemId', encoded);
      unawaited(MegaSyncService.instance.syncToCloud());
    }
    if (OneDriveClient.instance.isLoggedIn) {
      await prefs.setString('onedrive_progress_$itemId', encoded);
      unawaited(OneDriveSyncService.instance.syncToCloud());
    }
  }

  Future<Map<String, dynamic>?> getLocalProgress(String itemId) async {
    final prefs = await SharedPreferences.getInstance();
    Map<String, dynamic>? best;
    int bestTs = -1;
    for (final prefix in [
      _progressPrefix,
      'gdrive_progress_',
      'mega_progress_',
      'onedrive_progress_',
    ]) {
      final raw = prefs.getString('$prefix$itemId');
      if (raw == null) continue;
      try {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        final ts = (m['lastUpdate'] as num?)?.toInt() ?? 0;
        if (ts >= bestTs) {
          bestTs = ts;
          best = m;
        }
      } catch (_) {}
    }
    final cloud = FirebaseSyncService.instance.getProgress(bookId: itemId);
    if (cloud != null && cloud.updatedAt.millisecondsSinceEpoch > bestTs) {
      final hasCloudEbook = cloud.ebookLocation != null ||
          cloud.ebookProgress > 0 ||
          (cloud.currentTime == 0 && cloud.progress == 0 && !cloud.isFinished);
      return {
        ...?best,
        'libraryItemId': itemId,
        'currentTime': cloud.currentTime,
        'duration': cloud.duration,
        'progress': cloud.progress,
        if (hasCloudEbook) ...{
          'ebookLocation': cloud.ebookLocation,
          'ebookProgress': cloud.ebookProgress,
        },
        'isFinished': cloud.isFinished,
        'lastUpdate': cloud.updatedAt.millisecondsSinceEpoch,
      };
    }
    return best;
  }

  Future<void> resetLocalProgressHybrid(
    String itemId, {
    double duration = 0.0,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(<String, dynamic>{
      'libraryItemId': itemId,
      'currentTime': 0.0,
      'duration': duration,
      'progress': 0.0,
      'ebookLocation': null,
      'ebookProgress': 0.0,
      'isFinished': false,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    });
    await prefs.setString('$_progressPrefix$itemId', encoded);
    if (FirebaseSyncService.instance.isReady) {
      await prefs.setString('gdrive_progress_$itemId', encoded);
      FirebaseSyncService.instance.resetProgress(itemId);
    }
    if (MegaClient.instance.isLoggedIn) {
      await prefs.setString('mega_progress_$itemId', encoded);
      unawaited(MegaSyncService.instance.syncToCloud());
    }
    if (OneDriveClient.instance.isLoggedIn) {
      await prefs.setString('onedrive_progress_$itemId', encoded);
      unawaited(OneDriveSyncService.instance.syncToCloud());
    }
  }

  String _mimeForAudioExt(String ext) => switch (ext) {
        'm4b' || 'm4a' => 'audio/mp4',
        'aac' => 'audio/aac',
        'flac' => 'audio/flac',
        'ogg' => 'audio/ogg',
        'opus' => 'audio/opus',
        'wav' => 'audio/wav',
        _ => 'audio/mpeg',
      };

  // ── Background Metadata Enrichment ────────────────────────────────────────

  /// Launches a non-blocking background enrichment pass over all cached local
  /// books.  Items that are missing a cover, description, or have author ==
  /// 'Local Device' are looked up against the Google Books Volumes API (no key
  /// required for modest traffic).  On a hit the cache and SharedPreferences
  /// are updated and [onLocalLibrariesUpdated] is called once per library.
  void scheduleEnrichment() {
    // Run as a detached Future so the caller never awaits it.
    unawaited(_runEnrichment().catchError((_) {}));
  }

  Future<void> _runEnrichment() async {
    final httpClient = http.Client();
    try {
      for (final entry in Map.of(_cachedBooks).entries) {
        final libraryId = entry.key;
        final books = List<Map<String, dynamic>>.from(entry.value);
        var changed = false;

        for (var i = 0; i < books.length; i++) {
          final book = books[i];
          final media = book['media'] as Map<String, dynamic>? ?? {};
          final meta = media['metadata'] as Map<String, dynamic>? ?? {};

          final needsCover = (book['_localCoverUrl'] == null ||
                  (book['_localCoverUrl'] as String).isEmpty) &&
              (media['coverPath'] == null ||
                  (media['coverPath'] as String?)?.isEmpty != false);
          final needsDescription = (meta['description'] == null ||
              (meta['description'] as String?)?.isEmpty != false);
          final needsAuthor = meta['authorName'] == 'Local Device' ||
              (meta['authorName'] as String?)?.isEmpty != false;

          if (!needsCover && !needsDescription && !needsAuthor) continue;

          final title = (meta['title'] as String? ?? '').trim();
          if (title.isEmpty) continue;

          try {
            final query = Uri.encodeQueryComponent(
              needsAuthor
                  ? title
                  : '$title ${meta['authorName'] ?? ''}',
            );
            final uri = Uri.parse(
              'https://www.googleapis.com/books/v1/volumes?q=$query&maxResults=1&fields=items(volumeInfo)',
            );
            final response = await httpClient
                .get(uri)
                .timeout(const Duration(seconds: 5));
            if (response.statusCode != 200) continue;

            final json = jsonDecode(response.body) as Map<String, dynamic>;
            final items = json['items'] as List<dynamic>?;
            if (items == null || items.isEmpty) continue;
            final volInfo =
                (items.first as Map<String, dynamic>)['volumeInfo']
                    as Map<String, dynamic>?;
            if (volInfo == null) continue;

            final updatedBook =
                Map<String, dynamic>.from(book);
            final updatedMedia =
                Map<String, dynamic>.from(media);
            final updatedMeta =
                Map<String, dynamic>.from(meta);

            if (needsAuthor) {
              final authors =
                  (volInfo['authors'] as List<dynamic>?)?.cast<String>();
              if (authors != null && authors.isNotEmpty) {
                final authorStr = authors.join(', ');
                updatedMeta['authorName'] = authorStr;
                updatedMeta['authors'] = authors
                    .map((a) => {
                          'id':
                              'author_${base64Url.encode(utf8.encode(a))}',
                          'name': a,
                        })
                    .toList();
              }
            }

            if (needsDescription) {
              final desc = volInfo['description'] as String?;
              if (desc != null && desc.isNotEmpty) {
                updatedMeta['description'] = desc;
              }
            }

            if (needsCover) {
              final imgLinks =
                  volInfo['imageLinks'] as Map<String, dynamic>?;
              final coverUrl = (imgLinks?['thumbnail'] ??
                      imgLinks?['smallThumbnail']) as String?;
              if (coverUrl != null && coverUrl.isNotEmpty) {
                // Prefer https
                final httpsUrl =
                    coverUrl.replaceFirst('http://', 'https://');
                try {
                  final imgResp = await httpClient
                      .get(Uri.parse(httpsUrl))
                      .timeout(const Duration(seconds: 8));
                  if (imgResp.statusCode == 200 &&
                      imgResp.bodyBytes.isNotEmpty) {
                    final appSupport =
                        await getApplicationSupportDirectory();
                    final coversDir =
                        Directory('${appSupport.path}/local_covers');
                    if (!await coversDir.exists()) {
                      await coversDir.create(recursive: true);
                    }
                    final itemId = book['id'] as String? ?? '';
                    final coverFile =
                        File('${coversDir.path}/$itemId.jpg');
                    await coverFile.writeAsBytes(imgResp.bodyBytes);
                    updatedBook['_localCoverUrl'] = coverFile.path;
                    updatedMedia['coverPath'] = coverFile.path;
                  }
                } catch (_) {}
              }
            }

            updatedMedia['metadata'] = updatedMeta;
            updatedBook['media'] = updatedMedia;
            books[i] = updatedBook;
            changed = true;
          } catch (_) {
            // Network/parse errors are silently ignored per item.
          }
        }

        if (changed) {
          _cachedBooks[libraryId] = books;
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
              '$_booksKeyPrefix$libraryId', jsonEncode(books));
          onLocalLibrariesUpdated?.call();
        }
      }
    } finally {
      httpClient.close();
    }
  }
}
