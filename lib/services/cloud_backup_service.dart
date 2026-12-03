import 'dart:convert';
import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'backup_service.dart';
import 'direct_cloud_features.dart';
import 'firebase_sync_service.dart';
import 'gdrive_api_service.dart';
import 'mega/mega_api_service.dart';
import 'mega/mega_client.dart';
import 'mega/mega_sync_service.dart';
import 'onedrive/onedrive_api_service.dart';
import 'onedrive/onedrive_client.dart';
import 'onedrive/onedrive_sync_service.dart';
import 'podcast_feed_service.dart';
import 'scoped_prefs.dart';
import 'server_backend.dart';
import 'user_account_service.dart';

/// Metadata for a manual disaster-recovery cloud backup snapshot.
/// Stored separately from automatic DB/progress sync so auto-saves never
/// overwrite these snapshots.
class CloudBackupInfo {
  final String id;
  final ServerBackend backend;
  final DateTime createdAt;
  final String? label;
  final int libraryCount;
  final int progressCount;
  final int podcastCount;
  final int sizeBytes;
  final String? remoteHandleOrId;

  const CloudBackupInfo({
    required this.id,
    required this.backend,
    required this.createdAt,
    this.label,
    required this.libraryCount,
    required this.progressCount,
    required this.podcastCount,
    required this.sizeBytes,
    this.remoteHandleOrId,
  });
}

/// Manages manual disaster-recovery snapshots for Direct Cloud backends:
/// - Google Drive -> saved in Firebase Firestore (`cloud_backups` subcollection)
/// - OneDrive -> saved in `.myabsorb/backups/` on OneDrive
/// - MEGA -> saved in `.myabsorb/backups/` on MEGA
///
/// Retains up to [maxBackups] (5) snapshots per cloud; creating a newer backup
/// automatically deletes the oldest snapshot(s).
class CloudBackupService {
  CloudBackupService._();
  static final CloudBackupService instance = CloudBackupService._();

  static const int maxBackups = 5;
  static const String backupsFolderName = 'backups';
  static const String _firestoreCollection = 'cloud_backups';

  static String _prefsPrefix(ServerBackend backend) => switch (backend) {
        ServerBackend.gdrive => 'gdrive',
        ServerBackend.onedrive => 'onedrive',
        ServerBackend.mega => 'mega',
        _ => throw StateError('Unsupported backend for cloud backup: $backend'),
      };

  @visibleForTesting
  static String buildDriveFilename({
    required int epochMillis,
    required int libraryCount,
    required int progressCount,
    required int podcastCount,
  }) =>
      'backup_${epochMillis}_L${libraryCount}_P${progressCount}_S$podcastCount.json';

  @visibleForTesting
  static CloudBackupInfo? parseDriveFilename(
    String name, {
    required ServerBackend backend,
    required int sizeBytes,
    String? remoteHandleOrId,
  }) {
    final match = RegExp(r'^backup_(\d+)_L(\d+)_P(\d+)_S(\d+)\.json$').firstMatch(name);
    if (match == null) return null;
    final millis = int.tryParse(match.group(1)!);
    if (millis == null) return null;
    return CloudBackupInfo(
      id: 'backup_$millis',
      backend: backend,
      createdAt: DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal(),
      libraryCount: int.tryParse(match.group(2)!) ?? 0,
      progressCount: int.tryParse(match.group(3)!) ?? 0,
      podcastCount: int.tryParse(match.group(4)!) ?? 0,
      sizeBytes: sizeBytes,
      remoteHandleOrId: remoteHandleOrId,
    );
  }

  /// Given backups sorted newest-first, returns the items beyond [max].
  @visibleForTesting
  static List<T> excessBackups<T>(List<T> sortedNewestFirst, {int max = maxBackups}) {
    if (sortedNewestFirst.length <= max) return const [];
    return sortedNewestFirst.sublist(max);
  }

  /// Lists available manual backup snapshots for [backend] (defaults to active).
  Future<List<CloudBackupInfo>> listBackups({ServerBackend? backend}) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) return const [];
    switch (b) {
      case ServerBackend.gdrive:
        return _listFirebaseBackups();
      case ServerBackend.onedrive:
        return _listOneDriveBackups();
      case ServerBackend.mega:
        return _listMegaBackups();
      default:
        return const [];
    }
  }

  /// Creates a new manual snapshot of libraries, progress, and podcast
  /// subscriptions + progress, then prunes any snapshots beyond [maxBackups].
  Future<CloudBackupInfo> createBackup({
    ServerBackend? backend,
    String? label,
  }) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) {
      throw StateError('Cloud backups are only available for Direct Cloud accounts.');
    }

    final now = DateTime.now().toUtc();
    final millis = now.millisecondsSinceEpoch;
    final id = 'backup_$millis';
    final prefix = _prefsPrefix(b);
    final prefs = await SharedPreferences.getInstance();

    // 1. Libraries
    final libs = _readSavedLibraries(prefs, prefix);

    // 2. Progress
    final progress = <String, dynamic>{};
    final progPrefix = '${prefix}_progress_';
    for (final key in prefs.getKeys()) {
      if (key.startsWith(progPrefix)) {
        final bookId = key.substring(progPrefix.length);
        final raw = prefs.getString(key);
        if (raw != null) {
          try {
            progress[bookId] = jsonDecode(raw);
          } catch (_) {}
        }
      }
    }
    if (b == ServerBackend.gdrive) {
      for (final entry in FirebaseSyncService.instance.allProgress.entries) {
        progress.putIfAbsent(entry.key, () => {
              'bookId': entry.value.bookId,
              if (entry.value.libraryId != null) 'libraryId': entry.value.libraryId,
              if (entry.value.title != null) 'title': entry.value.title,
              if (entry.value.author != null) 'author': entry.value.author,
              if (entry.value.fingerprint != null) 'fingerprint': entry.value.fingerprint,
              'currentTime': entry.value.currentTime,
              'duration': entry.value.duration,
              'progress': entry.value.progress,
              if (entry.value.ebookLocation != null) 'ebookLocation': entry.value.ebookLocation,
              'ebookProgress': entry.value.ebookProgress,
              'isFinished': entry.value.isFinished,
              'lastUpdate': entry.value.updatedAt.millisecondsSinceEpoch,
            });
      }
    }

    // 3. Stats
    final stats = <String, dynamic>{
      'totalTime': prefs.getDouble('${prefix}_listening_total_time') ?? 0.0,
    };

    // 4. Podcasts (subscriptions + episode progress)
    await PodcastFeedService.instance.loadSubscribedShows();
    final podcasts = await PodcastFeedService.instance.exportSyncData();
    final podcastCount = (podcasts['shows'] as List<dynamic>?)?.length ?? 0;

    // 5. Direct Cloud features (private notes, stats, achievements)
    final dcFeatures = await DirectCloudFeatures.instance.exportSyncPayload();

    // 6. Audiobook bookmarks, ebook bookmarks/annotations, and book notes
    final bookmarks = <String, List<String>>{};
    for (final itemId in await ScopedPrefs.suffixesWithPrefix('bookmarks_')) {
      if (itemId == 'pending_creates' ||
          itemId == 'pending_deletes' ||
          itemId == 'no_server_place') {
        continue;
      }
      try {
        final list = await ScopedPrefs.getStringList('bookmarks_$itemId');
        if (list.isNotEmpty) bookmarks[itemId] = list.toList();
      } catch (_) {}
    }
    final ebookAnnotations = <String, String>{};
    for (final itemId in await ScopedPrefs.suffixesWithPrefix('ebook_annotations_')) {
      if (itemId.startsWith('pending_')) continue;
      try {
        final raw = await ScopedPrefs.getString('ebook_annotations_$itemId');
        if (raw != null && raw.isNotEmpty) ebookAnnotations[itemId] = raw;
      } catch (_) {}
    }
    final ebookHistory = <String, List<String>>{};
    for (final itemId in await ScopedPrefs.suffixesWithPrefix('ebook_history_')) {
      try {
        final list = await ScopedPrefs.getStringList('ebook_history_$itemId');
        if (list.isNotEmpty) ebookHistory[itemId] = list.toList();
      } catch (_) {}
    }
    final itemNotes = <String, String>{};
    for (final itemId in await ScopedPrefs.suffixesWithPrefix('notes_')) {
      try {
        final raw = await ScopedPrefs.getString('notes_$itemId');
        if (raw != null && raw.isNotEmpty) itemNotes[itemId] = raw;
      } catch (_) {}
    }

    // 7. Enriched book metadata cache & scan state (avoids re-enriching on restore)
    final cachedBooks = <String, String>{};
    final cachePrefix = '${prefix}_cached_books_';
    final scanCompleted = <String, bool>{};
    final scanPrefix = '${prefix}_scan_completed_';
    final changesTokens = <String, String>{};
    const tokenPrefix = 'gdrive_changes_token_';
    for (final key in prefs.getKeys()) {
      if (key.startsWith(cachePrefix)) {
        final raw = prefs.getString(key);
        if (raw != null && raw.isNotEmpty) {
          cachedBooks[key.substring(cachePrefix.length)] = raw;
        }
      } else if (key.startsWith(scanPrefix)) {
        final val = prefs.getBool(key);
        if (val != null) {
          scanCompleted[key.substring(scanPrefix.length)] = val;
        }
      } else if (b == ServerBackend.gdrive && key.startsWith(tokenPrefix)) {
        final tok = prefs.getString(key);
        if (tok != null && tok.isNotEmpty) {
          changesTokens[key.substring(tokenPrefix.length)] = tok;
        }
      }
    }

    final payload = <String, dynamic>{
      'version': 1,
      'id': id,
      'backend': b.key,
      'createdAt': now.toIso8601String(),
      if (label != null && label.trim().isNotEmpty) 'label': label.trim(),
      'libraries': libs,
      'progress': progress,
      'stats': stats,
      'podcasts': podcasts,
      'directCloudFeatures': dcFeatures,
      'bookmarks': bookmarks,
      'ebookAnnotations': ebookAnnotations,
      'ebookHistory': ebookHistory,
      'itemNotes': itemNotes,
      'cachedBooks': cachedBooks,
      'scanCompleted': scanCompleted,
      if (changesTokens.isNotEmpty) 'changesTokens': changesTokens,
    };

    final jsonStr = jsonEncode(payload);
    final rawBytes = Uint8List.fromList(utf8.encode(jsonStr));

    final info = CloudBackupInfo(
      id: id,
      backend: b,
      createdAt: now.toLocal(),
      label: label?.trim().isNotEmpty == true ? label!.trim() : null,
      libraryCount: libs.length,
      progressCount: progress.length,
      podcastCount: podcastCount,
      sizeBytes: rawBytes.length,
    );

    switch (b) {
      case ServerBackend.gdrive:
        return _saveFirebaseBackup(info, jsonStr, rawBytes);
      case ServerBackend.onedrive:
        return _saveOneDriveBackup(info, rawBytes);
      case ServerBackend.mega:
        return _saveMegaBackup(info, rawBytes);
      default:
        throw StateError('Unsupported backend: $b');
    }
  }

  /// Restores libraries, progress, and podcast subscriptions + progress from [backup].
  Future<void> restoreBackup(CloudBackupInfo backup) async {
    final Map<String, dynamic> payload;
    switch (backup.backend) {
      case ServerBackend.gdrive:
        payload = await _downloadFirebaseBackup(backup);
      case ServerBackend.onedrive:
        payload = await _downloadOneDriveBackup(backup);
      case ServerBackend.mega:
        payload = await _downloadMegaBackup(backup);
      default:
        throw StateError('Unsupported backend: ${backup.backend}');
    }

    final prefix = _prefsPrefix(backup.backend);
    final prefs = await SharedPreferences.getInstance();

    // 1. Restore Libraries
    final rawLibs = payload['libraries'] as List<dynamic>?;
    final restoredLibs = <Map<String, dynamic>>[];
    if (rawLibs != null) {
      for (final item in rawLibs) {
        if (item is Map) {
          restoredLibs.add(Map<String, dynamic>.from(item));
        }
      }
    }
    if (!restoredLibs.any((l) => l['id'] == PodcastFeedService.podcastLibraryId)) {
      restoredLibs.add({
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': <dynamic>[],
      });
    }
    await prefs.setString('${prefix}_saved_libraries', jsonEncode(restoredLibs));

    // 2. Restore Book / Episode Progress
    final progPrefix = '${prefix}_progress_';
    final rawProgress = payload['progress'] as Map<String, dynamic>?;
    final firebaseRecords = <CloudBookProgress>[];
    if (rawProgress != null) {
      for (final entry in rawProgress.entries) {
        if (entry.value is! Map) continue;
        final map = Map<String, dynamic>.from(entry.value as Map);
        await prefs.setString('$progPrefix${entry.key}', jsonEncode(map));
        if (backup.backend == ServerBackend.gdrive) {
          final lastMs = (map['lastUpdate'] as num?)?.toInt();
          firebaseRecords.add(CloudBookProgress(
            bookId: (map['bookId'] as String?) ?? entry.key,
            libraryId: map['libraryId'] as String?,
            title: map['title'] as String?,
            author: map['author'] as String?,
            fingerprint: map['fingerprint'] as String?,
            currentTime: (map['currentTime'] as num?)?.toDouble() ?? 0.0,
            duration: (map['duration'] as num?)?.toDouble() ?? 0.0,
            progress: (map['progress'] as num?)?.toDouble() ?? 0.0,
            ebookLocation: map['ebookLocation'] as String?,
            ebookProgress: (map['ebookProgress'] as num?)?.toDouble() ?? 0.0,
            isFinished: map['isFinished'] as bool? ?? false,
            updatedAt: lastMs != null
                ? DateTime.fromMillisecondsSinceEpoch(lastMs)
                : DateTime.now(),
          ));
        }
      }
    }

    // 3. Restore Stats
    final rawStats = payload['stats'] as Map<String, dynamic>?;
    if (rawStats != null && rawStats['totalTime'] is num) {
      await prefs.setDouble(
        '${prefix}_listening_total_time',
        (rawStats['totalTime'] as num).toDouble(),
      );
    }

    // 4. Restore Podcasts (subscriptions + episode progress)
    final rawPodcasts = payload['podcasts'];
    if (rawPodcasts is Map) {
      await PodcastFeedService.instance.restoreFromSyncData(
        Map<String, dynamic>.from(rawPodcasts),
        overwrite: true,
      );
    }

    // 5. Restore Direct Cloud features (private notes, stats, achievements)
    final rawDc = payload['directCloudFeatures'];
    if (rawDc is Map) {
      await DirectCloudFeatures.instance.importSyncPayload(
        Map<String, dynamic>.from(rawDc),
      );
    }

    // 6. Restore audiobook bookmarks, ebook annotations, and book notes
    final rawBookmarks = payload['bookmarks'];
    if (rawBookmarks is Map) {
      for (final entry in rawBookmarks.entries) {
        if (entry.value is List) {
          final rows = (entry.value as List).map((e) => e.toString()).toList();
          await ScopedPrefs.setStringList('bookmarks_${entry.key}', rows);
        }
      }
    }
    final rawAnnotations = payload['ebookAnnotations'];
    if (rawAnnotations is Map) {
      for (final entry in rawAnnotations.entries) {
        if (entry.value is String) {
          await ScopedPrefs.setString('ebook_annotations_${entry.key}', entry.value as String);
        }
      }
    }
    // Ebook reading history, merged rather than overwritten so spots kept on
    // this device since the backup survive; deduped by spot cfi, ordered by
    // time, capped at 100 per book (EbookHistory's own cap). Older payloads
    // without an 'ebookHistory' field simply skip this block.
    final rawHistory = payload['ebookHistory'];
    if (rawHistory is Map) {
      String historyCfi(dynamic raw) {
        if (raw is! String) return '';
        try {
          return (jsonDecode(raw) as Map<String, dynamic>)['cfi'] as String? ?? '';
        } catch (_) {
          return '';
        }
      }
      int historyAt(dynamic raw) {
        if (raw is! String) return 0;
        try {
          return ((jsonDecode(raw) as Map<String, dynamic>)['at'] as num?)?.toInt() ?? 0;
        } catch (_) {
          return 0;
        }
      }
      for (final entry in rawHistory.entries) {
        if (entry.value is! List) continue;
        final incoming = (entry.value as List).whereType<String>().toList();
        if (incoming.isEmpty) continue;
        final key = 'ebook_history_${entry.key}';
        final merged = (await ScopedPrefs.getStringList(key)).toList();
        final seen = merged.map(historyCfi).where((c) => c.isNotEmpty).toSet();
        for (final raw in incoming) {
          final cfi = historyCfi(raw);
          if (cfi.isEmpty || seen.contains(cfi)) continue;
          seen.add(cfi);
          merged.add(raw);
        }
        if (merged.isEmpty) continue;
        merged.sort((a, b) => historyAt(a).compareTo(historyAt(b)));
        if (merged.length > 100) merged.removeRange(0, merged.length - 100);
        await ScopedPrefs.setStringList(key, merged);
      }
    }
    final rawNotes = payload['itemNotes'];
    if (rawNotes is Map) {
      for (final entry in rawNotes.entries) {
        if (entry.value is String) {
          await ScopedPrefs.setString('notes_${entry.key}', entry.value as String);
        }
      }
    }

    // 7. Restore enriched book metadata cache & scan state
    final rawCachedBooks = payload['cachedBooks'];
    final gdriveBooksToSync = <Map<String, dynamic>>[];
    if (rawCachedBooks is Map) {
      for (final entry in rawCachedBooks.entries) {
        if (entry.value is String) {
          await prefs.setString('${prefix}_cached_books_${entry.key}', entry.value as String);
          if (backup.backend == ServerBackend.gdrive) {
            try {
              final list = jsonDecode(entry.value as String) as List<dynamic>;
              for (final item in list) {
                if (item is Map && item['isLocal'] != true && item['isEnriched'] == true) {
                  gdriveBooksToSync.add(Map<String, dynamic>.from(item));
                }
              }
            } catch (_) {}
          }
        }
      }
    }
    final rawScanCompleted = payload['scanCompleted'];
    if (rawScanCompleted is Map) {
      for (final entry in rawScanCompleted.entries) {
        if (entry.value is bool) {
          await prefs.setBool('${prefix}_scan_completed_${entry.key}', entry.value as bool);
        }
      }
    }
    final rawTokens = payload['changesTokens'];
    if (backup.backend == ServerBackend.gdrive && rawTokens is Map) {
      for (final entry in rawTokens.entries) {
        if (entry.value is String) {
          await prefs.setString('gdrive_changes_token_${entry.key}', entry.value as String);
        }
      }
    }

    // 8. Push restored state to active cloud auto-sync so it persists across devices
    switch (backup.backend) {
      case ServerBackend.gdrive:
        for (final lib in restoredLibs) {
          await FirebaseSyncService.instance.syncLibrary(lib);
        }
        await FirebaseSyncService.instance.restoreProgressRecords(firebaseRecords);
        if (gdriveBooksToSync.isNotEmpty) {
          await FirebaseSyncService.instance.batchSaveGDriveBooksMetadata(gdriveBooksToSync);
        }
        GDriveApiService.onLibraryBooksUpdated?.call();
      case ServerBackend.onedrive:
        await OneDriveSyncService.instance.syncToCloud();
        OneDriveApiService.onLibraryBooksUpdated?.call();
      case ServerBackend.mega:
        await MegaSyncService.instance.syncToCloud();
        MegaApiService.onLibraryBooksUpdated?.call();
      default:
        break;
    }
  }

  /// Deletes a single backup snapshot.
  Future<void> deleteBackup(CloudBackupInfo backup) async {
    switch (backup.backend) {
      case ServerBackend.gdrive:
        final col = await _firebaseBackupCollection();
        if (col != null) {
          await _deleteFirebaseBackupDoc(col, backup.remoteHandleOrId ?? backup.id);
        }
      case ServerBackend.onedrive:
        final client = OneDriveClient.instance;
        if (client.isLoggedIn && backup.remoteHandleOrId != null) {
          await client.deleteNode(backup.remoteHandleOrId!);
        }
      case ServerBackend.mega:
        final client = MegaClient.instance;
        if (!client.isLoggedIn) await client.restoreSession();
        if (client.isLoggedIn && backup.remoteHandleOrId != null) {
          await client.deleteNode(backup.remoteHandleOrId!);
        }
      default:
        break;
    }
  }

  List<Map<String, dynamic>> _readSavedLibraries(SharedPreferences prefs, String prefix) {
    final rawLibs = prefs.getString('${prefix}_saved_libraries');
    final libs = <Map<String, dynamic>>[];
    if (rawLibs != null) {
      try {
        final list = (jsonDecode(rawLibs) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        libs.addAll(list);
      } catch (_) {}
    }
    return libs;
  }

  // ─── Firebase (Google Drive) ───────────────────────────────────────

  Future<CollectionReference<Map<String, dynamic>>?> _firebaseBackupCollection() async {
    final sync = FirebaseSyncService.instance;
    if (!sync.isReady) await sync.initialize();
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null || uid.isEmpty) return null;
    return sync.firestore!
        .collection('users')
        .doc(uid)
        .collection(_firestoreCollection);
  }

  Future<List<CloudBackupInfo>> _listFirebaseBackups() async {
    final col = await _firebaseBackupCollection();
    if (col == null) return const [];
    final snap = await col.orderBy('createdAtMs', descending: true).get();
    return snap.docs.map((doc) {
      final d = doc.data();
      final ms = (d['createdAtMs'] as num?)?.toInt() ?? 0;
      return CloudBackupInfo(
        id: (d['id'] as String?) ?? doc.id,
        backend: ServerBackend.gdrive,
        createdAt: DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal(),
        label: d['label'] as String?,
        libraryCount: (d['libraryCount'] as num?)?.toInt() ?? 0,
        progressCount: (d['progressCount'] as num?)?.toInt() ?? 0,
        podcastCount: (d['podcastCount'] as num?)?.toInt() ?? 0,
        sizeBytes: (d['sizeBytes'] as num?)?.toInt() ?? 0,
        remoteHandleOrId: doc.id,
      );
    }).toList();
  }

  static const int firestoreChunkChars = 700000;

  @visibleForTesting
  static List<String> splitChunks(String input, {int chunkSize = firestoreChunkChars}) {
    if (input.isEmpty) return const [];
    final out = <String>[];
    for (var i = 0; i < input.length; i += chunkSize) {
      final end = (i + chunkSize < input.length) ? i + chunkSize : input.length;
      out.add(input.substring(i, end));
    }
    return out;
  }

  Future<void> _deleteFirebaseBackupDoc(
    CollectionReference<Map<String, dynamic>> col,
    String docId,
  ) async {
    final chunksSnap = await col.doc(docId).collection('chunks').get();
    for (final c in chunksSnap.docs) {
      await c.reference.delete();
    }
    await col.doc(docId).delete();
  }

  Future<CloudBackupInfo> _saveFirebaseBackup(
    CloudBackupInfo info,
    String jsonStr,
    Uint8List rawBytes,
  ) async {
    final col = await _firebaseBackupCollection();
    if (col == null) {
      throw StateError('Firebase sync is not ready for this Google Drive account.');
    }
    final useGzip = rawBytes.length > 350 * 1024;
    final gzipB64 = useGzip ? base64Encode(gzip.encode(rawBytes)) : null;
    final useChunks = gzipB64 != null && gzipB64.length > firestoreChunkChars;

    final docData = <String, dynamic>{
      'id': info.id,
      'createdAtMs': info.createdAt.toUtc().millisecondsSinceEpoch,
      'createdAt': info.createdAt.toUtc().toIso8601String(),
      if (info.label != null) 'label': info.label,
      'libraryCount': info.libraryCount,
      'progressCount': info.progressCount,
      'podcastCount': info.podcastCount,
      'sizeBytes': info.sizeBytes,
    };

    if (useChunks) {
      final chunks = splitChunks(gzipB64);
      final chunksCol = col.doc(info.id).collection('chunks');
      for (var i = 0; i < chunks.length; i++) {
        await chunksCol.doc('$i').set({'index': i, 'data': chunks[i]});
      }
      docData['chunkCount'] = chunks.length;
    } else if (gzipB64 != null) {
      docData['payloadGzip'] = gzipB64;
    } else {
      docData['payloadJson'] = jsonStr;
    }

    await col.doc(info.id).set(docData);

    // Prune oldest beyond maxBackups
    final existing = await _listFirebaseBackups();
    for (final old in excessBackups(existing)) {
      await _deleteFirebaseBackupDoc(col, old.remoteHandleOrId ?? old.id);
    }

    return CloudBackupInfo(
      id: info.id,
      backend: info.backend,
      createdAt: info.createdAt,
      label: info.label,
      libraryCount: info.libraryCount,
      progressCount: info.progressCount,
      podcastCount: info.podcastCount,
      sizeBytes: info.sizeBytes,
      remoteHandleOrId: info.id,
    );
  }

  Future<Map<String, dynamic>> _downloadFirebaseBackup(CloudBackupInfo backup) async {
    final col = await _firebaseBackupCollection();
    if (col == null) {
      throw StateError('Firebase sync is not ready for this Google Drive account.');
    }
    final docId = backup.remoteHandleOrId ?? backup.id;
    final doc = await col.doc(docId).get();
    final d = doc.data();
    if (d == null) {
      throw StateError('Backup snapshot not found in Firebase.');
    }
    final String jsonStr;
    if (d['chunkCount'] is num) {
      final count = (d['chunkCount'] as num).toInt();
      final buf = StringBuffer();
      final chunksCol = col.doc(docId).collection('chunks');
      for (var i = 0; i < count; i++) {
        final chunkDoc = await chunksCol.doc('$i').get();
        final chunkData = chunkDoc.data()?['data'];
        if (chunkData is! String) {
          throw StateError('Missing chunk $i for Firebase backup snapshot.');
        }
        buf.write(chunkData);
      }
      final decodedBytes = gzip.decode(base64Decode(buf.toString()));
      jsonStr = utf8.decode(decodedBytes);
    } else if (d['payloadGzip'] is String) {
      final decodedBytes = gzip.decode(base64Decode(d['payloadGzip'] as String));
      jsonStr = utf8.decode(decodedBytes);
    } else if (d['payloadJson'] is String) {
      jsonStr = d['payloadJson'] as String;
    } else {
      throw StateError('Backup snapshot has no payload.');
    }
    return Map<String, dynamic>.from(jsonDecode(jsonStr) as Map);
  }

  // ─── OneDrive ──────────────────────────────────────────────────────

  Future<String?> _getOrCreateOneDriveBackupsFolder(OneDriveClient client) async {
    final rootChildren = await client.getChildren('root');
    String? appFolderId;
    for (final node in rootChildren) {
      if (node.isFolder && node.name == OneDriveSyncService.appFolderName) {
        appFolderId = node.id;
        break;
      }
    }
    appFolderId ??= (await client.createFolder(
      OneDriveSyncService.appFolderName,
      parentId: 'root',
    ))?.id;
    if (appFolderId == null) return null;

    final appChildren = await client.getChildren(appFolderId);
    for (final node in appChildren) {
      if (node.isFolder && node.name == backupsFolderName) {
        return node.id;
      }
    }
    final created = await client.createFolder(backupsFolderName, parentId: appFolderId);
    return created?.id;
  }

  Future<List<CloudBackupInfo>> _listOneDriveBackups() async {
    final client = OneDriveClient.instance;
    if (!client.isLoggedIn) return const [];
    final folderId = await _getOrCreateOneDriveBackupsFolder(client);
    if (folderId == null) return const [];
    final children = await client.getChildren(folderId);
    final list = <CloudBackupInfo>[];
    for (final node in children) {
      if (node.isFolder) continue;
      final parsed = parseDriveFilename(
        node.name,
        backend: ServerBackend.onedrive,
        sizeBytes: node.size,
        remoteHandleOrId: node.id,
      );
      if (parsed != null) list.add(parsed);
    }
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  Future<CloudBackupInfo> _saveOneDriveBackup(
    CloudBackupInfo info,
    Uint8List rawBytes,
  ) async {
    final client = OneDriveClient.instance;
    if (!client.isLoggedIn) {
      throw StateError('OneDrive client is not signed in.');
    }
    final folderId = await _getOrCreateOneDriveBackupsFolder(client);
    if (folderId == null) {
      throw StateError('Could not access OneDrive backups folder.');
    }
    final filename = buildDriveFilename(
      epochMillis: info.createdAt.toUtc().millisecondsSinceEpoch,
      libraryCount: info.libraryCount,
      progressCount: info.progressCount,
      podcastCount: info.podcastCount,
    );
    final uploaded = await client.uploadFile(
      name: filename,
      content: rawBytes,
      parentId: folderId,
    );
    if (uploaded == null) {
      throw StateError('Failed to upload backup to OneDrive.');
    }

    final existing = await _listOneDriveBackups();
    for (final old in excessBackups(existing)) {
      if (old.remoteHandleOrId != null) {
        await client.deleteNode(old.remoteHandleOrId!);
      }
    }

    return CloudBackupInfo(
      id: info.id,
      backend: info.backend,
      createdAt: info.createdAt,
      label: info.label,
      libraryCount: info.libraryCount,
      progressCount: info.progressCount,
      podcastCount: info.podcastCount,
      sizeBytes: info.sizeBytes,
      remoteHandleOrId: uploaded.id,
    );
  }

  Future<Map<String, dynamic>> _downloadOneDriveBackup(CloudBackupInfo backup) async {
    final client = OneDriveClient.instance;
    if (!client.isLoggedIn || backup.remoteHandleOrId == null) {
      throw StateError('OneDrive client is not signed in.');
    }
    final bytes = await client.downloadFile(backup.remoteHandleOrId!);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Failed to download backup from OneDrive.');
    }
    return Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
  }

  // ─── MEGA ──────────────────────────────────────────────────────────

  Future<String?> _getOrCreateMegaBackupsFolder(MegaClient client) async {
    if (client.nodes.isEmpty || client.rootHandle == null) {
      await client.fetchNodes();
    }
    final root = client.rootHandle;
    if (root == null) return null;

    String? appHandle;
    for (final node in client.nodes.values) {
      if (node.parentHandle == root &&
          node.name == MegaSyncService.appFolderName &&
          node.isFolder) {
        appHandle = node.handle;
        break;
      }
    }
    appHandle ??= (await client.createFolder(
      MegaSyncService.appFolderName,
      parentHandle: root,
    ))?.handle;
    if (appHandle == null) return null;

    for (final node in client.nodes.values) {
      if (node.parentHandle == appHandle &&
          node.name == backupsFolderName &&
          node.isFolder) {
        return node.handle;
      }
    }
    final created = await client.createFolder(backupsFolderName, parentHandle: appHandle);
    return created?.handle;
  }

  Future<List<CloudBackupInfo>> _listMegaBackups() async {
    final client = MegaClient.instance;
    if (!client.isLoggedIn) await client.restoreSession();
    if (!client.isLoggedIn) return const [];
    await client.fetchNodes();
    final folderHandle = await _getOrCreateMegaBackupsFolder(client);
    if (folderHandle == null) return const [];
    final list = <CloudBackupInfo>[];
    for (final node in client.nodes.values) {
      if (node.parentHandle != folderHandle || node.isFolder) continue;
      final parsed = parseDriveFilename(
        node.name,
        backend: ServerBackend.mega,
        sizeBytes: node.size,
        remoteHandleOrId: node.handle,
      );
      if (parsed != null) list.add(parsed);
    }
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  Future<CloudBackupInfo> _saveMegaBackup(
    CloudBackupInfo info,
    Uint8List rawBytes,
  ) async {
    final client = MegaClient.instance;
    if (!client.isLoggedIn) await client.restoreSession();
    if (!client.isLoggedIn) {
      throw StateError('MEGA client is not signed in.');
    }
    final folderHandle = await _getOrCreateMegaBackupsFolder(client);
    if (folderHandle == null) {
      throw StateError('Could not access MEGA backups folder.');
    }
    final filename = buildDriveFilename(
      epochMillis: info.createdAt.toUtc().millisecondsSinceEpoch,
      libraryCount: info.libraryCount,
      progressCount: info.progressCount,
      podcastCount: info.podcastCount,
    );
    final uploaded = await client.uploadFile(
      name: filename,
      content: rawBytes,
      parentHandle: folderHandle,
    );
    if (uploaded == null) {
      throw StateError('Failed to upload backup to MEGA.');
    }

    final existing = await _listMegaBackups();
    for (final old in excessBackups(existing)) {
      if (old.remoteHandleOrId != null) {
        await client.deleteNode(old.remoteHandleOrId!);
      }
    }

    return CloudBackupInfo(
      id: info.id,
      backend: info.backend,
      createdAt: info.createdAt,
      label: info.label,
      libraryCount: info.libraryCount,
      progressCount: info.progressCount,
      podcastCount: info.podcastCount,
      sizeBytes: info.sizeBytes,
      remoteHandleOrId: uploaded.handle,
    );
  }

  Future<Map<String, dynamic>> _downloadMegaBackup(CloudBackupInfo backup) async {
    final client = MegaClient.instance;
    if (!client.isLoggedIn) await client.restoreSession();
    if (!client.isLoggedIn || backup.remoteHandleOrId == null) {
      throw StateError('MEGA client is not signed in.');
    }
    final bytes = await client.downloadFile(backup.remoteHandleOrId!);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Failed to download backup from MEGA.');
    }
    return Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
  }

  // ─── Separate Cloud App Settings Backup ─────────────────────────────

  static const String settingsFileName = 'app_settings_backup.json';
  static const String _firestoreSettingsCol = 'app_settings_backup';

  /// True when a Direct Cloud app settings backup exists that has not yet
  /// been restored, skipped, or created on this device.
  final ValueNotifier<bool> hasPendingCloudSettingsRestore = ValueNotifier(false);
  int? _lastKnownCloudSettingsMs;

  String _settingsHandledKey() {
    final scope = UserAccountService().activeScopeKey;
    final encoded = base64Url.encode(utf8.encode(scope)).replaceAll('=', '');
    return 'cloud_settings_handled_ms_$encoded';
  }

  /// Checks whether the active Direct Cloud account has a newer cloud app
  /// settings backup than the last one restored/skipped/uploaded here.
  Future<bool> checkCloudSettingsBackupAvailability({ServerBackend? backend}) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) {
      hasPendingCloudSettingsRestore.value = false;
      return false;
    }
    try {
      final dt = await getCloudSettingsBackupTime(backend: b);
      if (dt == null) {
        hasPendingCloudSettingsRestore.value = false;
        return false;
      }
      final remoteMs = dt.toUtc().millisecondsSinceEpoch;
      _lastKnownCloudSettingsMs = remoteMs;
      final prefs = await SharedPreferences.getInstance();
      final handledMs = prefs.getInt(_settingsHandledKey()) ?? 0;
      final pending = remoteMs > handledMs;
      hasPendingCloudSettingsRestore.value = pending;
      return pending;
    } catch (_) {
      return hasPendingCloudSettingsRestore.value;
    }
  }

  /// Marks the current cloud app settings backup as handled (restored, skipped,
  /// or newly uploaded from this device), clearing the notification dot.
  Future<void> markCloudSettingsBackupHandled({int? timestampMs}) async {
    final ms = timestampMs ??
        _lastKnownCloudSettingsMs ??
        DateTime.now().toUtc().millisecondsSinceEpoch;
    _lastKnownCloudSettingsMs = ms;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_settingsHandledKey(), ms);
    hasPendingCloudSettingsRestore.value = false;
  }

  Future<DateTime?> getCloudSettingsBackupTime({ServerBackend? backend}) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) return null;
    try {
      switch (b) {
        case ServerBackend.gdrive:
          final sync = FirebaseSyncService.instance;
          if (!sync.isReady) await sync.initialize();
          final uid = sync.currentUid;
          if (!sync.isReady || uid == null || uid.isEmpty) return null;
          final doc = await sync.firestore!
              .collection('users')
              .doc(uid)
              .collection(_firestoreSettingsCol)
              .doc('latest')
              .get();
          final ms = (doc.data()?['updatedAtMs'] as num?)?.toInt();
          return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal();
        case ServerBackend.onedrive:
          final client = OneDriveClient.instance;
          if (!client.isLoggedIn) return null;
          final rootChildren = await client.getChildren('root');
          final appFolder = rootChildren.where((n) => n.isFolder && n.name == OneDriveSyncService.appFolderName).firstOrNull;
          if (appFolder == null) return null;
          final children = await client.getChildren(appFolder.id);
          final file = children.where((n) => !n.isFolder && n.name == settingsFileName).firstOrNull;
          return file?.updatedAt.toLocal();
        case ServerBackend.mega:
          final client = MegaClient.instance;
          if (!client.isLoggedIn) await client.restoreSession();
          if (!client.isLoggedIn) return null;
          if (client.nodes.isEmpty || client.rootHandle == null) await client.fetchNodes();
          final root = client.rootHandle;
          if (root == null) return null;
          final appFolder = client.nodes.values
              .where((n) => n.parentHandle == root && n.name == MegaSyncService.appFolderName && n.isFolder)
              .firstOrNull;
          if (appFolder == null) return null;
          final file = client.nodes.values
              .where((n) => n.parentHandle == appFolder.handle && n.name == settingsFileName && !n.isFolder)
              .firstOrNull;
          return file?.timestamp.toLocal();
        default:
          return null;
      }
    } catch (_) {
      return null;
    }
  }

  /// Exports app settings via [BackupService.exportSettings] and saves them
  /// to the active cloud separately from library/progress backups.
  Future<DateTime> backupAppSettingsToCloud({
    ServerBackend? backend,
    bool includeAccounts = false,
  }) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) {
      throw StateError('Cloud settings backup is only available for Direct Cloud accounts.');
    }
    final data = await BackupService.exportSettings(includeAccounts: includeAccounts);
    final now = DateTime.now().toUtc();
    data['cloudSettingsUpdatedAt'] = now.toIso8601String();
    final jsonStr = jsonEncode(data);
    final bytes = Uint8List.fromList(utf8.encode(jsonStr));

    switch (b) {
      case ServerBackend.gdrive:
        final sync = FirebaseSyncService.instance;
        if (!sync.isReady) await sync.initialize();
        final uid = sync.currentUid;
        if (!sync.isReady || uid == null || uid.isEmpty) {
          throw StateError('Firebase sync is not ready.');
        }
        await sync.firestore!
            .collection('users')
            .doc(uid)
            .collection(_firestoreSettingsCol)
            .doc('latest')
            .set({
          'updatedAtMs': now.millisecondsSinceEpoch,
          'updatedAt': now.toIso8601String(),
          'payloadJson': jsonStr,
        });
      case ServerBackend.onedrive:
        final client = OneDriveClient.instance;
        if (!client.isLoggedIn) throw StateError('OneDrive client is not signed in.');
        final rootChildren = await client.getChildren('root');
        String? appId = rootChildren
            .where((n) => n.isFolder && n.name == OneDriveSyncService.appFolderName)
            .firstOrNull
            ?.id;
        appId ??= (await client.createFolder(OneDriveSyncService.appFolderName, parentId: 'root'))?.id;
        if (appId == null) throw StateError('Could not access .myabsorb folder on OneDrive.');
        final uploaded = await client.uploadFile(name: settingsFileName, content: bytes, parentId: appId);
        if (uploaded == null) throw StateError('Failed to upload settings backup to OneDrive.');
      case ServerBackend.mega:
        final client = MegaClient.instance;
        if (!client.isLoggedIn) await client.restoreSession();
        if (!client.isLoggedIn) throw StateError('MEGA client is not signed in.');
        if (client.nodes.isEmpty || client.rootHandle == null) await client.fetchNodes();
        final root = client.rootHandle;
        if (root == null) throw StateError('MEGA root folder not found.');
        String? appHandle = client.nodes.values
            .where((n) => n.parentHandle == root && n.name == MegaSyncService.appFolderName && n.isFolder)
            .firstOrNull
            ?.handle;
        appHandle ??= (await client.createFolder(MegaSyncService.appFolderName, parentHandle: root))?.handle;
        if (appHandle == null) throw StateError('Could not access .myabsorb folder on MEGA.');
        final old = client.nodes.values
            .where((n) => n.parentHandle == appHandle && n.name == settingsFileName && !n.isFolder)
            .map((n) => n.handle)
            .toList();
        final uploaded = await client.uploadFile(name: settingsFileName, content: bytes, parentHandle: appHandle);
        if (uploaded == null) throw StateError('Failed to upload settings backup to MEGA.');
        for (final h in old) {
          if (h != uploaded.handle) await client.deleteNode(h);
        }
      default:
        break;
    }
    await markCloudSettingsBackupHandled(timestampMs: now.millisecondsSinceEpoch);
    return now.toLocal();
  }

  /// Downloads and decodes the separate cloud app settings backup without
  /// applying it yet, so the UI can inspect accounts/date before confirming.
  Future<Map<String, dynamic>?> fetchCloudSettingsBackup({
    ServerBackend? backend,
  }) async {
    final b = backend ?? ServerBackend.active;
    if (!b.isDirectCloud) {
      throw StateError('Cloud settings restore is only available for Direct Cloud accounts.');
    }
    Map<String, dynamic>? data;
    switch (b) {
      case ServerBackend.gdrive:
        final sync = FirebaseSyncService.instance;
        if (!sync.isReady) await sync.initialize();
        final uid = sync.currentUid;
        if (!sync.isReady || uid == null || uid.isEmpty) {
          throw StateError('Firebase sync is not ready.');
        }
        final doc = await sync.firestore!
            .collection('users')
            .doc(uid)
            .collection(_firestoreSettingsCol)
            .doc('latest')
            .get();
        final raw = doc.data()?['payloadJson'] as String?;
        if (raw == null || raw.isEmpty) return null;
        data = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      case ServerBackend.onedrive:
        final client = OneDriveClient.instance;
        if (!client.isLoggedIn) throw StateError('OneDrive client is not signed in.');
        final rootChildren = await client.getChildren('root');
        final appFolder = rootChildren
            .where((n) => n.isFolder && n.name == OneDriveSyncService.appFolderName)
            .firstOrNull;
        if (appFolder == null) return null;
        final children = await client.getChildren(appFolder.id);
        final file = children.where((n) => !n.isFolder && n.name == settingsFileName).firstOrNull;
        if (file == null) return null;
        final bytes = await client.downloadFile(file.id);
        if (bytes == null || bytes.isEmpty) return null;
        data = Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
      case ServerBackend.mega:
        final client = MegaClient.instance;
        if (!client.isLoggedIn) await client.restoreSession();
        if (!client.isLoggedIn) throw StateError('MEGA client is not signed in.');
        if (client.nodes.isEmpty || client.rootHandle == null) await client.fetchNodes();
        final root = client.rootHandle;
        if (root == null) return null;
        final appFolder = client.nodes.values
            .where((n) => n.parentHandle == root && n.name == MegaSyncService.appFolderName && n.isFolder)
            .firstOrNull;
        if (appFolder == null) return null;
        final file = client.nodes.values
            .where((n) => n.parentHandle == appFolder.handle && n.name == settingsFileName && !n.isFolder)
            .firstOrNull;
        if (file == null) return null;
        final bytes = await client.downloadFile(file.handle);
        if (bytes == null || bytes.isEmpty) return null;
        data = Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
      default:
        return null;
    }

    if (data['version'] == null) {
      throw StateError('Invalid cloud app settings backup.');
    }
    return data;
  }

  /// Applies a previously fetched cloud app settings backup and clears the
  /// pending-restore indicator dot.
  Future<DateTime> applyCloudSettingsBackup(Map<String, dynamic> data) async {
    if (data['version'] == null) {
      throw StateError('Invalid cloud app settings backup.');
    }
    await BackupService.importSettings(data);
    final ts = data['cloudSettingsUpdatedAt'] as String?;
    final dt = ts != null ? DateTime.tryParse(ts)?.toLocal() : DateTime.now();
    await markCloudSettingsBackupHandled(
      timestampMs: dt?.toUtc().millisecondsSinceEpoch,
    );
    return dt ?? DateTime.now();
  }

  /// Downloads and imports the separate cloud app settings backup.
  Future<DateTime?> restoreAppSettingsFromCloud({ServerBackend? backend}) async {
    final data = await fetchCloudSettingsBackup(backend: backend);
    if (data == null) return null;
    return applyCloudSettingsBackup(data);
  }
}
