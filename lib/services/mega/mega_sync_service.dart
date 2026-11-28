import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../direct_cloud_features.dart';
import '../podcast_feed_service.dart';
import 'mega_api_service.dart';
import 'mega_client.dart';

/// Manages cloud synchronization directly to the user's MEGA cloud drive.
/// Stores `.myabsorb/mega_sync.json` containing:
/// - MEGA library configurations
/// - Audiobook playback progress
/// - Listening statistics
/// - Metadata overrides
/// - Hybrid podcast subscriptions and episode progress
class MegaSyncService {
  static final MegaSyncService instance = MegaSyncService._();
  MegaSyncService._();

  static const String appFolderName = '.myabsorb';
  static const String syncFileName = 'mega_sync.json';

  bool _isSyncing = false;
  bool _syncPending = false;
  bool _lastSyncFailed = false;
  Completer<bool>? _activeSyncCompleter;
  final ValueNotifier<int> syncRevision = ValueNotifier<int>(0);

  bool get isSyncing => _isSyncing;
  bool get lastSyncFailed => _lastSyncFailed;
  bool get hasPendingChanges => _syncPending || (_debounceTimer?.isActive == true);
  DateTime? get lastSyncTime =>
      _lastSyncTime == DateTime.fromMillisecondsSinceEpoch(0) ? null : _lastSyncTime;

  Timer? _debounceTimer;
  DateTime _lastSyncTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastAttemptTime = DateTime.fromMillisecondsSinceEpoch(0);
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
    if (now.difference(_lastAttemptTime) >= _syncCadence) {
      _lastAttemptTime = now;
      unawaited(syncToCloud());
    } else {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(const Duration(seconds: 5), () {
        _lastAttemptTime = DateTime.now();
        unawaited(syncToCloud());
      });
    }
  }

  /// Flushes any pending or debounced cloud sync immediately and waits for in-flight sync.
  Future<bool> flushPendingSync({MegaClient? customClient}) async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (_isSyncing) {
      await _activeSyncCompleter?.future;
    }
    return syncToCloud(customClient: customClient);
  }

  /// Finds or creates the `.myabsorb` folder in the user's root MEGA drive.
  Future<String?> _getOrCreateAppFolder(MegaClient client) async {
    if (client.nodes.isEmpty || client.rootHandle == null) {
      await client.fetchNodes();
    }
    final root = client.rootHandle;
    if (root == null) {
      debugPrint('[MegaSyncService] _getOrCreateAppFolder: rootHandle is null');
      return null;
    }

    // Check if already in cached nodes
    for (final node in client.nodes.values) {
      if (node.parentHandle == root && node.name == appFolderName && node.isFolder) {
        return node.handle;
      }
    }

    // Otherwise create it
    final created = await client.createFolder(appFolderName, parentHandle: root);
    return created?.handle;
  }

  /// Restores libraries, progress, stats, and podcasts from `.myabsorb/mega_sync.json` on MEGA.
  Future<bool> syncFromCloud({MegaClient? customClient}) async {
    final client = customClient ?? MegaClient.instance;
    if (!client.isLoggedIn) {
      await client.restoreSession();
    }
    if (!client.isLoggedIn) return false;

    _isSyncing = true;
    try {
      if (client.nodes.isEmpty) {
        await client.fetchNodes();
      }

      final folderHandle = await _getOrCreateAppFolder(client);
      if (folderHandle == null) return false;

      // Find syncFileName inside app folder
      final syncNode = client.nodes.values.firstWhere(
        (n) => n.parentHandle == folderHandle && n.name == syncFileName && !n.isFolder,
        orElse: () => MegaNode(
          handle: '',
          parentHandle: null,
          name: '',
          type: 0,
          size: 0,
          timestamp: DateTime.now(),
          key: Uint8List(0),
          iv: Uint8List(0),
        ),
      );

      if (syncNode.handle.isEmpty) {
        debugPrint('[MegaSyncService] No existing $syncFileName found on MEGA drive.');
        return false;
      }

      final bytes = await client.downloadFile(syncNode.handle);
      if (bytes == null || bytes.isEmpty) return false;

      final jsonStr = utf8.decode(bytes);
      final Map<String, dynamic> data = jsonDecode(jsonStr);

      final prefs = await SharedPreferences.getInstance();

      // 1. Restore Libraries if cloud has entries
      final cloudLibs = data['libraries'] as List<dynamic>?;
      if (cloudLibs != null && cloudLibs.isNotEmpty) {
        final rawLocal = prefs.getString('mega_saved_libraries');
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

        await prefs.setString('mega_saved_libraries', jsonEncode(mergedLibs));
        debugPrint('[MegaSyncService] Restored/merged ${mergedLibs.length} MEGA libraries from cloud drive.');
      }

      // 2. Restore Progress
      final cloudProgress = data['progress'] as Map<String, dynamic>?;
      if (cloudProgress != null) {
        for (final entry in cloudProgress.entries) {
          final bookId = entry.key;
          final progMap = entry.value as Map<String, dynamic>;
          final cloudUpdate = progMap['lastUpdate'] as int? ?? 0;

          final localRaw = prefs.getString('mega_progress_$bookId');
          int localUpdate = 0;
          if (localRaw != null) {
            try {
              final localMap = jsonDecode(localRaw) as Map<String, dynamic>;
              localUpdate = localMap['lastUpdate'] as int? ?? 0;
            } catch (_) {}
          }

          if (cloudUpdate >= localUpdate) {
            await prefs.setString('mega_progress_$bookId', jsonEncode(progMap));
          }
        }
      }

      // 3. Restore Stats
      final cloudStats = data['stats'] as Map<String, dynamic>?;
      if (cloudStats != null) {
        final totalTime = (cloudStats['totalTime'] as num?)?.toDouble() ?? 0.0;
        final localTotal = prefs.getDouble('mega_listening_total_time') ?? 0.0;
        if (totalTime > localTotal) {
          await prefs.setDouble('mega_listening_total_time', totalTime);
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

      _lastSyncTime = DateTime.now();
      _lastSyncFailed = false;
      syncRevision.value++;
      MegaApiService.onLibraryBooksUpdated?.call();
      return true;
    } catch (e) {
      debugPrint('[MegaSyncService] Error restoring from MEGA cloud: $e');
      return false;
    } finally {
      _isSyncing = false;
    }
  }

  /// Deletes `.myabsorb/mega_sync.json` from MEGA cloud drive.
  Future<void> deleteCloudSyncFile({MegaClient? customClient}) async {
    final client = customClient ?? MegaClient.instance;
    if (!client.isLoggedIn) return;
    try {
      if (client.nodes.isEmpty) {
        await client.fetchNodes();
      }
      final folderHandle = await _getOrCreateAppFolder(client);
      if (folderHandle == null) return;
      for (final node in client.nodes.values.toList()) {
        if (node.parentHandle == folderHandle &&
            node.name == syncFileName &&
            !node.isFolder) {
          await client.deleteNode(node.handle);
        }
      }
      _lastSyncTime = DateTime.fromMillisecondsSinceEpoch(0);
      syncRevision.value++;
    } catch (e) {
      debugPrint('[MegaSyncService] Error deleting cloud sync file: $e');
    }
  }

  /// Uploads current libraries, progress, stats, and podcasts to `.myabsorb/mega_sync.json` on MEGA.
  Future<bool> syncToCloud({MegaClient? customClient}) async {
    final client = customClient ?? MegaClient.instance;
    if (!client.isLoggedIn) {
      await client.restoreSession();
    }
    if (!client.isLoggedIn) {
      debugPrint('[MegaSyncService] syncToCloud: client not logged in');
      _lastSyncFailed = true;
      syncRevision.value++;
      return false;
    }

    if (_isSyncing) {
      _syncPending = true;
      debugPrint('[MegaSyncService] Sync already in-flight; queued pending sync.');
      return _activeSyncCompleter?.future ?? Future.value(false);
    }

    _isSyncing = true;
    _activeSyncCompleter = Completer<bool>();
    bool syncSuccess = false;

    try {
      if (client.nodes.isEmpty || client.rootHandle == null) {
        await client.fetchNodes();
      }

      final prefs = await SharedPreferences.getInstance();

      // Gather libraries directly from prefs to avoid circular sync
      final rawLibs = prefs.getString('mega_saved_libraries');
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

      // Gather progress
      final progress = <String, dynamic>{};
      for (final key in prefs.getKeys()) {
        if (key.startsWith('mega_progress_')) {
          final id = key.substring('mega_progress_'.length);
          final val = prefs.getString(key);
          if (val != null) {
            try {
              progress[id] = jsonDecode(val);
            } catch (_) {}
          }
        }
      }

      // Gather stats
      final stats = <String, dynamic>{
        'totalTime': prefs.getDouble('mega_listening_total_time') ?? 0.0,
      };

      // Gather podcasts
      final podcasts = await PodcastFeedService.instance.exportSyncData();

      // Gather Direct Cloud Features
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

      final folderHandle = await _getOrCreateAppFolder(client);
      if (folderHandle == null) return false;

      // Find any old sync file to delete after uploading
      String? oldHandle;
      for (final node in client.nodes.values) {
        if (node.parentHandle == folderHandle && node.name == syncFileName && !node.isFolder) {
          oldHandle = node.handle;
          break;
        }
      }

      // Upload new file
      final uploaded = await client.uploadFile(
        name: syncFileName,
        content: bytes,
        parentHandle: folderHandle,
      );

      if (uploaded != null) {
        if (oldHandle != null && oldHandle != uploaded.handle) {
          await client.deleteNode(oldHandle);
        }
        _lastSyncTime = DateTime.now();
        _lastSyncFailed = false;
        syncSuccess = true;
        debugPrint('[MegaSyncService] Successfully synced state to MEGA cloud drive.');
        return true;
      }
      _lastSyncFailed = true;
      return false;
    } catch (e) {
      debugPrint('[MegaSyncService] Error syncing to MEGA cloud: $e');
      _lastSyncFailed = true;
      return false;
    } finally {
      _isSyncing = false;
      final completer = _activeSyncCompleter;
      _activeSyncCompleter = null;
      completer?.complete(syncSuccess);
      syncRevision.value++;

      if (_syncPending) {
        _syncPending = false;
        debugPrint('[MegaSyncService] Running queued pending sync...');
        unawaited(syncToCloud(customClient: customClient));
      }
    }
  }
}
