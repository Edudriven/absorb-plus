import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'firebase_sync_service.dart';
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
    rawFiles.addAll(filePaths);
    targetLib['filePaths'] = rawFiles.toList();
    await _saveLocalLibraries(libs);
    await scanLocalLibrary(id);
    return targetLib;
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

    final books = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    // 1. Scan folders
    final rawFolders = (lib['folders'] as List<dynamic>? ?? []);
    for (final rf in rawFolders) {
      if (rf is! Map) continue;
      final path = (rf['path'] ?? rf['id'])?.toString() ?? '';
      if (path.isEmpty) continue;
      final rootDir = Directory(path);
      if (!await rootDir.exists()) continue;

      await _scanDir(rootDir, libraryId, books, seenIds, isRoot: true);
    }

    // 2. Scan individual picked filePaths
    final filePaths = ((lib['filePaths'] as List<dynamic>?) ?? []).cast<String>();
    for (final path in filePaths) {
      final f = File(path);
      if (!await f.exists()) continue;
      final item = await _itemFromSingleFile(f, libraryId);
      if (item != null && seenIds.add(item['id'] as String)) {
        books.add(item);
      }
    }

    _cachedBooks[libraryId] = books;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_booksKeyPrefix$libraryId', jsonEncode(books));
    onLocalLibrariesUpdated?.call();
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
        } catch (_) {}
      }

      final ebookMap = ebookFiles.isNotEmpty
          ? _ebookMapForFile(ebookFiles.first, await ebookFiles.first.length())
          : null;

      if (seenIds.add(id)) {
        out.add(_buildAbsItem(
          id: id,
          libraryId: libraryId,
          title: folderName,
          author: parentName.isNotEmpty ? parentName : 'Local Device',
          coverPath: coverFile?.path,
          tracks: tracks,
          duration: offset,
          size: totalSize,
          ebookFile: ebookMap,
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
      try {
        final meta = await GDriveMetadataParser.parseMetadata(
          fileUrl: Uri.file(f.path).toString(),
        ).timeout(const Duration(seconds: 3), onTimeout: () => null);
        if (meta != null && meta.duration > 0) dur = meta.duration;
      } catch (_) {}
      final tracks = [
        {
          'index': 1,
          'startOffset': 0.0,
          'duration': dur,
          'title': cleanTitle,
          'contentUrl': Uri.file(f.path).toString(),
          'mimeType': _mimeForAudioExt(ext),
          'localPath': f.path,
          'metadata': {'filename': fname, 'ext': '.$ext', 'size': len},
        }
      ];
      return _buildAbsItem(
        id: id,
        libraryId: libraryId,
        title: cleanTitle,
        author: 'Local Device',
        coverPath: coverFile?.path,
        tracks: tracks,
        duration: dur,
        size: len,
      );
    }

    if (isEbookName(fname)) {
      return _buildAbsItem(
        id: id,
        libraryId: libraryId,
        title: cleanTitle,
        author: 'Local Device',
        coverPath: coverFile?.path,
        tracks: const [],
        duration: 0.0,
        size: len,
        ebookFile: _ebookMapForFile(f, len),
      );
    }
    return null;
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
    required double duration,
    required int size,
    Map<String, dynamic>? ebookFile,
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
          'genres': const <String>[],
        },
        'audioFiles': tracks,
        'tracks': tracks,
        'chapters': const <Map<String, dynamic>>[],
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
}
