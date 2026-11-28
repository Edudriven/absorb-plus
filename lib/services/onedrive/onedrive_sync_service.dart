import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../direct_cloud_features.dart';
import '../podcast_feed_service.dart';
import 'onedrive_api_service.dart';
import 'onedrive_client.dart';

/// Manages cloud synchronization directly to the user's Microsoft OneDrive drive.
/// Stores `.myabsorb/onedrive_sync.json` containing:
/// - OneDrive library configurations
/// - Audiobook playback progress
/// - Listening statistics
/// - Metadata overrides
/// - Hybrid podcast subscriptions and episode progress
class OneDriveSyncService {
  static final OneDriveSyncService instance = OneDriveSyncService._();
  OneDriveSyncService._();

  static const String appFolderName = '.myabsorb';
  static const String syncFileName = 'onedrive_sync.json';

  bool _isSyncing = false;
  bool _syncPending = false;
  Completer<bool>? _activeSyncCompleter;
  final ValueNotifier<int> syncRevision = ValueNotifier<int>(0);

  bool get isSyncing => _isSyncing;
  bool get hasPendingChanges => _syncPending || (_debounceTimer?.isActive == true);
  DateTime? get lastSyncTime =>
      _lastSyncTime == DateTime.fromMillisecondsSinceEpoch(0) ? null : _lastSyncTime;

  Timer? _debounceTimer;
  DateTime _lastSyncTime = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _syncCadence = Duration(seconds: 30);

  /// Debounces playback progress syncing to cloud drive.
  void recordProgress({
    required String itemId,
    required double currentTime,
    required double duration,
    required double progress,
    required bool isFinished,
  }) {
    final now = DateTime.now();
    if (now.difference(_lastSyncTime) >= _syncCadence) {
      _lastSyncTime = now;
      unawaited(syncToCloud());
    } else {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(const Duration(seconds: 5), () {
        unawaited(syncToCloud());
      });
    }
  }

  /// Flushes any pending or debounced cloud sync immediately and waits for in-flight sync.
  Future<bool> flushPendingSync({OneDriveClient? customClient}) async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (_isSyncing) {
      await _activeSyncCompleter?.future;
    }
    return syncToCloud(customClient: customClient);
  }

  /// Finds or creates the `.myabsorb` folder in the user's root OneDrive drive.
  Future<String?> _getOrCreateAppFolder(OneDriveClient client) async {
    final children = await client.getChildren('root');
    for (final node in children) {
      if (node.isFolder && node.name == appFolderName) {
        return node.id;
      }
    }
    final created = await client.createFolder(appFolderName, parentId: 'root');
    return created?.id;
  }

  /// Restores libraries, progress, stats, and podcasts from `.myabsorb/onedrive_sync.json`.
  Future<bool> syncFromCloud({OneDriveClient? customClient}) async {
    final client = customClient ?? OneDriveClient.instance;
    if (!client.isLoggedIn) return false;

    _isSyncing = true;
    try {
      final folderId = await _getOrCreateAppFolder(client);
      if (folderId == null) return false;

      final children = await client.getChildren(folderId);
      final syncNode = children.where((n) => !n.isFolder && n.name == syncFileName).firstOrNull;
      if (syncNode == null) {
        debugPrint('[OneDriveSyncService] No existing $syncFileName found on OneDrive.');
        return false;
      }

      final bytes = await client.downloadFile(syncNode.id);
      if (bytes == null || bytes.isEmpty) return false;

      final jsonStr = utf8.decode(bytes);
      final Map<String, dynamic> data = jsonDecode(jsonStr);

      final prefs = await SharedPreferences.getInstance();

      // 1. Restore Libraries
      final cloudLibs = data['libraries'] as List<dynamic>?;
      if (cloudLibs != null && cloudLibs.isNotEmpty) {
        final rawLocal = prefs.getString('onedrive_saved_libraries');
        final localLibs = <Map<String, dynamic>>[];
        if (rawLocal != null) {
          try {
            final decoded = (jsonDecode(rawLocal) as List<dynamic>)
                .map((e) => Map<String, dynamic>.from(e as Map))
                .toList();
            localLibs.addAll(decoded);
          } catch (_) {}
        }

        final mergedLibs = <Map<String, dynamic>>[];
        final seenIds = <String>{};

        for (final l in cloudLibs) {
          if (l is Map) {
            final m = Map<String, dynamic>.from(l);
            final id = m['id'] as String?;
            if (id != null && seenIds.add(id)) {
              mergedLibs.add(m);
            }
          }
        }
        for (final l in localLibs) {
          final id = l['id'] as String?;
          if (id != null && seenIds.add(id)) {
            mergedLibs.add(l);
          }
        }

        if (!seenIds.contains(PodcastFeedService.podcastLibraryId)) {
          mergedLibs.add({
            'id': PodcastFeedService.podcastLibraryId,
            'name': 'Podcasts',
            'mediaType': 'podcast',
            'icon': 'podcast',
            'folders': [],
          });
        }

        await prefs.setString('onedrive_saved_libraries', jsonEncode(mergedLibs));
        debugPrint('[OneDriveSyncService] Restored/merged ${mergedLibs.length} OneDrive libraries from cloud.');
      }

      // 2. Restore Progress
      final cloudProgress = data['progress'] as Map<String, dynamic>?;
      if (cloudProgress != null) {
        for (final entry in cloudProgress.entries) {
          final bookId = entry.key;
          final progMap = entry.value as Map<String, dynamic>;
          final cloudUpdate = progMap['lastUpdate'] as int? ?? 0;

          final localRaw = prefs.getString('onedrive_progress_$bookId');
          int localUpdate = 0;
          if (localRaw != null) {
            try {
              final localMap = jsonDecode(localRaw) as Map<String, dynamic>;
              localUpdate = localMap['lastUpdate'] as int? ?? 0;
            } catch (_) {}
          }

          if (cloudUpdate >= localUpdate) {
            await prefs.setString('onedrive_progress_$bookId', jsonEncode(progMap));
          }
        }
      }

      // 3. Restore Stats
      final cloudStats = data['stats'] as Map<String, dynamic>?;
      if (cloudStats != null) {
        final totalTime = (cloudStats['totalTime'] as num?)?.toDouble() ?? 0.0;
        final localTotal = prefs.getDouble('onedrive_listening_total_time') ?? 0.0;
        if (totalTime > localTotal) {
          await prefs.setDouble('onedrive_listening_total_time', totalTime);
        }
      }

      // 4. Restore Podcasts (Hybrid Sync)
      final podcastsData = data['podcasts'] as Map<String, dynamic>?;
      if (podcastsData != null) {
        await PodcastFeedService.instance.restoreFromSyncData(podcastsData);
      }

      // 5. Restore Direct Cloud Features (Notes, Reading Stats, Achievements, Notifications)
      final dcData = data['directCloudFeatures'];
      if (dcData is Map) {
        await DirectCloudFeatures.instance.importSyncPayload(
          Map<String, dynamic>.from(dcData),
        );
      }

      OneDriveApiService.onLibraryBooksUpdated?.call();
      _lastSyncTime = DateTime.now();
      return true;
    } catch (e) {
      debugPrint('[OneDriveSyncService] Error restoring from OneDrive cloud: $e');
      return false;
    } finally {
      _isSyncing = false;
      syncRevision.value++;
    }
  }

  /// Deletes `.myabsorb/onedrive_sync.json` from OneDrive.
  Future<void> deleteCloudSyncFile({OneDriveClient? customClient}) async {
    final client = customClient ?? OneDriveClient.instance;
    if (!client.isLoggedIn) return;
    try {
      final folderId = await _getOrCreateAppFolder(client);
      if (folderId == null) return;
      final children = await client.getChildren(folderId);
      for (final node in children) {
        if (!node.isFolder && node.name == syncFileName) {
          await client.deleteNode(node.id);
        }
      }
      _lastSyncTime = DateTime.fromMillisecondsSinceEpoch(0);
      syncRevision.value++;
    } catch (e) {
      debugPrint('[OneDriveSyncService] Error deleting cloud sync file: $e');
    }
  }

  /// Uploads current libraries, progress, stats, and podcasts to `.myabsorb/onedrive_sync.json`.
  Future<bool> syncToCloud({OneDriveClient? customClient}) async {
    final client = customClient ?? OneDriveClient.instance;
    if (!client.isLoggedIn) {
      debugPrint('[OneDriveSyncService] syncToCloud: client not logged in');
      return false;
    }

    if (_isSyncing) {
      _syncPending = true;
      debugPrint('[OneDriveSyncService] Sync already in progress, queued.');
      return _activeSyncCompleter?.future ?? Future.value(false);
    }

    _isSyncing = true;
    _activeSyncCompleter = Completer<bool>();
    bool syncSuccess = false;

    try {
      final prefs = await SharedPreferences.getInstance();

      final rawLibs = prefs.getString('onedrive_saved_libraries');
      final libs = <Map<String, dynamic>>[];
      if (rawLibs != null) {
        try {
          final list = (jsonDecode(rawLibs) as List<dynamic>)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
          libs.addAll(list);
        } catch (_) {}
      }
      if (!libs.any((l) => l['id'] == PodcastFeedService.podcastLibraryId)) {
        libs.add({
          'id': PodcastFeedService.podcastLibraryId,
          'name': 'Podcasts',
          'mediaType': 'podcast',
          'icon': 'podcast',
          'folders': [],
        });
      }

      final progress = <String, dynamic>{};
      for (final key in prefs.getKeys()) {
        if (key.startsWith('onedrive_progress_')) {
          final id = key.substring('onedrive_progress_'.length);
          final val = prefs.getString(key);
          if (val != null) {
            try {
              progress[id] = jsonDecode(val);
            } catch (_) {}
          }
        }
      }

      final stats = <String, dynamic>{
        'totalTime': prefs.getDouble('onedrive_listening_total_time') ?? 0.0,
      };

      final podcasts = await PodcastFeedService.instance.exportSyncData();
      final dcFeatures = await DirectCloudFeatures.instance.exportSyncPayload();

      final payload = <String, dynamic>{
        'version': 1,
        'updatedAt': DateTime.now().toIso8601String(),
        'libraries': libs,
        'progress': progress,
        'stats': stats,
        'podcasts': podcasts,
        'directCloudFeatures': dcFeatures,
      };

      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
      final folderId = await _getOrCreateAppFolder(client);
      if (folderId == null) return false;

      final uploaded = await client.uploadFile(
        name: syncFileName,
        content: bytes,
        parentId: folderId,
      );

      if (uploaded != null) {
        _lastSyncTime = DateTime.now();
        syncSuccess = true;
        debugPrint('[OneDriveSyncService] Successfully synced state to OneDrive cloud.');
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[OneDriveSyncService] Error syncing to OneDrive cloud: $e');
      return false;
    } finally {
      _isSyncing = false;
      final completer = _activeSyncCompleter;
      _activeSyncCompleter = null;
      completer?.complete(syncSuccess);
      syncRevision.value++;

      if (_syncPending) {
        _syncPending = false;
        debugPrint('[OneDriveSyncService] Running queued pending sync...');
        unawaited(syncToCloud(customClient: customClient));
      }
    }
  }
}
