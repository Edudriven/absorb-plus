import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../achievements.dart';
import '../api_service.dart';
import '../book_search_index.dart';
import '../direct_cloud_api_mixin.dart';
import '../direct_cloud_features.dart';
import '../direct_cloud_item_query.dart';
import '../firebase_sync_service.dart';
import '../gdrive_api_service.dart';
import '../local_library_service.dart';
import '../metadata_override_service.dart';
import '../../models/podcast_models.dart';
import '../podcast_feed_service.dart';
import '../server_backend.dart';
import '../server_notifications.dart';
import 'onedrive_book_models.dart';
import 'onedrive_client.dart';
import 'onedrive_stream_server.dart';
import 'onedrive_sync_service.dart';

/// Standalone [ApiService] implementation for streaming audiobooks directly
/// from Microsoft OneDrive without running an Audiobookshelf server.
class OneDriveApiService extends ApiService with DirectCloudApiMixin {
  static const String allLibrariesId = 'all_libraries';
  static const String _librariesPrefsKey = 'onedrive_saved_libraries';
  static const String _progressKeyPrefix = 'onedrive_progress_';
  @override
  String get progressKeyPrefix => _progressKeyPrefix;
  @override
  String get bookmarkKeyPrefix => 'onedrive_bookmarks_';
  static const String _statsTotalKey = 'onedrive_listening_total_time';
  static const String _statsDaysKey = 'onedrive_listening_days_map';
  static const String _statsItemsKey = 'onedrive_listening_items_map';

  static final Map<String, List<OneDriveBook>> _cachedBooksByLibrary = {};
  static final Set<String> _scanningLibraries = {};
  @override
  bool isLibraryScanning(String libraryId) => _scanningLibraries.contains(libraryId);
  static VoidCallback? onLibraryBooksUpdated;
  static void Function(Map<String, dynamic>)? onProgressUpdated;
  static DateTime? _lastCloudLibsSyncAt;

  static Future<void> signOut() async => OneDriveClient.signOut();

  final OneDriveClient client = OneDriveClient.instance;

  OneDriveApiService({
    super.baseUrl = 'onedrive://cloud',
    super.token = '',
    super.refreshToken,
    super.isLegacyToken = false,
    super.customHeaders = const {},
    super.onTokensRefreshed,
    super.loadPersistedTokens,
    super.onAuthExpired,
  }) {
    unawaited(_init());
  }

  Future<void> _init() async {
    await client.restoreSession();
    if (client.isLoggedIn) {
      await OneDriveStreamServer.instance.start(client);
    }
  }

  static int _naturalCompare(String a, String b) {
    final reg = RegExp(r'(\d+)|(\D+)');
    final matchesA = reg.allMatches(a).toList();
    final matchesB = reg.allMatches(b).toList();
    final len = matchesA.length < matchesB.length ? matchesA.length : matchesB.length;
    for (var i = 0; i < len; i++) {
      final chunkA = matchesA[i].group(0)!;
      final chunkB = matchesB[i].group(0)!;
      final numA = int.tryParse(chunkA);
      final numB = int.tryParse(chunkB);
      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
      } else {
        final cmp = chunkA.compareTo(chunkB);
        if (cmp != 0) return cmp;
      }
    }
    return matchesA.length.compareTo(matchesB.length);
  }

  static List<String> _splitNames(String raw) {
    if (raw.isEmpty) return const [];
    return raw
        .split(RegExp(r'\s*(?:,|&|/|\band\b)\s*', caseSensitive: false))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s.toLowerCase() != 'unknown author')
        .toList();
  }

  static String _normalizeSeriesName(String s) {
    var name = s.trim();
    name = name.replaceAll(RegExp(r'\s*[,:]*\s*(?:book|bk|volume|vol|part|pt|#)\s*\d+.*$', caseSensitive: false), '');
    name = name.replaceAll(RegExp(r'\s*\((?:series|audiobook|book\s*\d+)\)', caseSensitive: false), '');
    name = name.replaceAll(RegExp(r'\s+series$', caseSensitive: false), '');
    return name.trim();
  }

  @override
  String get baseUrl => 'onedrive://${client.userEmail ?? 'cloud'}';

  @override
  ServerBackend get backend => ServerBackend.onedrive;

  @override
  bool get isOneDrive => true;

  @override
  bool get isDirectCloud => true;

  @override
  String buildEbookUrl(String itemId, String ino) {
    if (ino.startsWith('file://')) return ino;
    if (ino.startsWith('/')) return Uri.file(ino).toString();
    return OneDriveStreamServer.instance.getStreamUrl(ino);
  }

  @override
  Future<void> ensureMediaReady() async {
    if (!OneDriveStreamServer.instance.isRunning) {
      await OneDriveStreamServer.instance.start(client);
    }
  }

  // ── Libraries ──

  @override
  Future<List<Map<String, dynamic>>> getLibraries() async {
    if (OneDriveClient.instance.isLoggedIn &&
        !OneDriveSyncService.instance.isSyncing &&
        (_lastCloudLibsSyncAt == null ||
            DateTime.now().difference(_lastCloudLibsSyncAt!) >
                const Duration(seconds: 30))) {
      _lastCloudLibsSyncAt = DateTime.now();
      await OneDriveSyncService.instance.syncFromCloud();
    }

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_librariesPrefsKey);
    final list = <Map<String, dynamic>>[];
    if (raw != null) {
      try {
        final decoded = (jsonDecode(raw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        list.addAll(decoded);
      } catch (_) {}
    }

    if (!list.any((l) => l['id'] == PodcastFeedService.podcastLibraryId)) {
      list.add({
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': [],
      });
      await prefs.setString(_librariesPrefsKey, jsonEncode(list));
    }
    list.removeWhere((l) => LocalLibraryService.isLocalLibrary(l['id'] as String?));
    final localLibs = await LocalLibraryService.instance.getLocalLibraries();
    for (final loc in localLibs) {
      if (!list.any((l) => l['id'] == loc['id'])) {
        list.add(loc);
      }
    }
    return list;
  }

  Future<Map<String, dynamic>?> getLibrary(String id) async {
    final libs = await getLibraries();
    return libs.where((l) => l['id'] == id).firstOrNull;
  }

  @override
  Future<Map<String, dynamic>?> createLibrary(Map<String, dynamic> body) async {
    final prefs = await SharedPreferences.getInstance();
    final libs = await getLibraries();
    final id = 'onedrive_lib_${DateTime.now().millisecondsSinceEpoch}';
    final newLib = {
      'id': id,
      'name': body['name'] ?? 'OneDrive Audiobooks',
      'mediaType': body['mediaType'] ?? 'book',
      'icon': body['icon'] ?? 'audiobookshelf',
      'folderId': body['folderId'] ?? 'root',
      'folders': body['folders'] ?? [],
    };
    libs.add(newLib);
    await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
    await OneDriveSyncService.instance.syncToCloud();
    onLibraryBooksUpdated?.call();
    return newLib;
  }

  static Future<void> removeLibraryFolder(String id) async {
    if (LocalLibraryService.isLocalLibrary(id)) {
      await LocalLibraryService.instance.removeLocalLibrary(id);
      onLibraryBooksUpdated?.call();
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_librariesPrefsKey);
    if (raw != null) {
      try {
        final libs = (jsonDecode(raw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .where((l) => l['id'] != id)
            .toList();
        await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
      } catch (_) {}
    }
    _cachedBooksByLibrary.remove(id);
    await prefs.remove('onedrive_cached_books_$id');
    await OneDriveSyncService.instance.syncToCloud();
    onLibraryBooksUpdated?.call();
  }

  @override
  Future<bool> deleteLibrary(String id) async {
    if (LocalLibraryService.isLocalLibrary(id)) {
      await LocalLibraryService.instance.removeLocalLibrary(id);
      onLibraryBooksUpdated?.call();
      return true;
    }
    final prefs = await SharedPreferences.getInstance();
    final libs = await getLibraries();
    libs.removeWhere((l) => l['id'] == id);
    await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
    _cachedBooksByLibrary.remove(id);
    await prefs.remove('onedrive_cached_books_$id');
    await OneDriveSyncService.instance.syncToCloud();
    onLibraryBooksUpdated?.call();
    return true;
  }

  // ── Scanning & Discovered Books ──

  @override
  Future<bool> scanLibrary(String libraryId, {bool force = false}) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.refreshAllShows();
      return true;
    }
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.scanLocalLibrary(libraryId);
      onLibraryBooksUpdated?.call();
      return true;
    }
    if (_scanningLibraries.contains(libraryId)) return true;
    _scanningLibraries.add(libraryId);

    try {
      if (!client.isLoggedIn) {
        await client.restoreSession();
      }
      if (!client.isLoggedIn) return false;

      final lib = await getLibrary(libraryId);
      final folderId = lib?['folderId'] as String? ?? 'root';

      await OneDriveStreamServer.instance.start(client);

      GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
        isScanning: true,
        done: 0,
        total: 0,
        stage: 'scanning',
        libraryId: libraryId,
      );

      final discoveredBooks = await _scanFolderRecursively(folderId, libraryId);
      _cachedBooksByLibrary[libraryId] = discoveredBooks;

      for (final b in discoveredBooks) {
        BookSearchIndex().patchItem(b.toAbsItem(libraryId));
      }

      final prefs = await SharedPreferences.getInstance();
      final jsonList = discoveredBooks.map((b) => b.toJson()).toList();
      await prefs.setString('onedrive_cached_books_$libraryId', jsonEncode(jsonList));

      onLibraryBooksUpdated?.call();
      return true;
    } catch (e) {
      debugPrint('[OneDriveApiService] Error scanning library $libraryId: $e');
      return false;
    } finally {
      _scanningLibraries.remove(libraryId);
      GDriveApiService.enrichmentNotifier.value = EnrichmentProgress.idle;
    }
  }

  Future<List<OneDriveBook>> _scanFolderRecursively(String rootFolderId, String libraryId) async {
    final books = <OneDriveBook>[];

    Future<void> visit(String fId) async {
      final children = await client.getChildren(fId);
      final audioFiles = children.where((n) => n.isAudio).toList();
      final subfolders = children.where((n) => n.isFolder).toList();

      if (audioFiles.isNotEmpty) {
        final coverNode = children.where((n) => n.isCoverImage).firstOrNull;
        final folderNode = await client.getNode(fId);
        final folderName = folderNode?.name ?? 'Unknown Audiobook';

        audioFiles.sort((a, b) => _naturalCompare(a.name, b.name));

        final tracks = <OneDriveTrack>[];
        var totalDuration = 0.0;

        for (int i = 0; i < audioFiles.length; i++) {
          final audio = audioFiles[i];
          final dotIdx = audio.name.lastIndexOf('.');
          final titlePart = dotIdx != -1 ? audio.name.substring(0, dotIdx) : audio.name;
          final ext = dotIdx != -1 ? audio.name.substring(dotIdx + 1) : 'mp3';

          // Estimate duration ~ 1MB ~= 60s for standard speech audio
          final estimatedDur = (audio.size / (1024 * 1024) * 60).clamp(30.0, 7200.0);
          totalDuration += estimatedDur;

          tracks.add(OneDriveTrack(
            id: audio.id,
            filename: audio.name,
            ext: ext,
            size: audio.size,
            duration: estimatedDur,
            trackNumber: i + 1,
            title: titlePart,
          ));
        }

        var parsedAuthor = 'Unknown Author';
        var parsedTitle = folderName;
        if (folderName.contains(' - ')) {
          final parts = folderName.split(' - ');
          parsedAuthor = parts[0].trim();
          parsedTitle = parts.sublist(1).join(' - ').trim();
        }

        final book = OneDriveBook(
          id: 'onedrive_book_$fId',
          folderId: fId,
          title: parsedTitle,
          author: parsedAuthor,
          coverFileId: coverNode?.id,
          tracks: tracks,
          duration: totalDuration,
          addedAt: DateTime.now(),
        );

        books.add(book);
      }

      for (final sub in subfolders) {
        if (!sub.name.startsWith('.')) {
          await visit(sub.id);
        }
      }
    }

    await visit(rootFolderId);
    return books;
  }

  Future<List<OneDriveBook>> _getOrLoadBooks(String libraryId) async {
    final cached = _cachedBooksByLibrary[libraryId];
    if (cached != null) return cached;

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('onedrive_cached_books_$libraryId');
    if (raw != null) {
      try {
        final list = (jsonDecode(raw) as List<dynamic>)
            .map((e) => OneDriveBook.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
        _cachedBooksByLibrary[libraryId] = list;
        return list;
      } catch (_) {}
    }

    if (!_scanningLibraries.contains(libraryId) &&
        libraryId != PodcastFeedService.podcastLibraryId &&
        libraryId != allLibrariesId) {
      unawaited(scanLibrary(libraryId));
    }
    return const [];
  }

  // ── Library Items & Playback ──

  @override
  Future<Map<String, dynamic>?> getLibraryItems(
    String libraryId, {
    int page = 0,
    int limit = 50,
    String sort = 'addedAt',
    int desc = 1,
    String? filter,
    bool expanded = false,
    bool collapseSeries = false,
  }) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.loadSubscribedShows();
      var shows = List<PodcastFeedShow>.from(PodcastFeedService.instance.shows);
      if (sort == 'title' || sort == 'media.metadata.title') {
        shows.sort((a, b) =>
            desc == 1 ? b.title.compareTo(a.title) : a.title.compareTo(b.title));
      } else {
        shows.sort((a, b) => desc == 1
            ? b.subscribedAt.compareTo(a.subscribedAt)
            : a.subscribedAt.compareTo(b.subscribedAt));
      }
      final total = shows.length;
      final start = (page * limit).clamp(0, total);
      final end = (start + limit).clamp(0, total);
      final paged = shows.sublist(start, end);
      return {
        'results': paged.map((s) => s.toAbsItem(libraryId)).toList(),
        'total': total,
        'limit': limit,
        'page': page,
      };
    }

    final allProg = await getAllProgress() ?? const [];
    final progMap = {
      for (final p in allProg)
        if ((p['libraryItemId'] as String?)?.isNotEmpty == true)
          p['libraryItemId'] as String: p,
    };

    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final rawItems = await LocalLibraryService.instance.getLocalBooks(libraryId);
      final list = DirectCloudItemQuery.apply(
        items: rawItems,
        filter: filter,
        sort: sort,
        desc: desc,
        progressByItemId: progMap,
      );
      final total = list.length;
      final start = (page * limit).clamp(0, total);
      final end = (start + limit).clamp(0, total);
      return {
        'results': list.sublist(start, end),
        'total': total,
        'limit': limit,
        'page': page,
      };
    }

    final books = await _getOrLoadBooks(libraryId);
    final absItems = books.map((b) => b.toAbsItem(libraryId)).toList();
    final queried = DirectCloudItemQuery.apply(
      items: absItems,
      filter: filter,
      sort: sort,
      desc: desc,
      progressByItemId: progMap,
    );
    final total = queried.length;
    final start = (page * limit).clamp(0, total);
    final end = (start + limit).clamp(0, total);

    return {
      'results': queried.sublist(start, end),
      'total': total,
      'limit': limit,
      'page': page,
    };
  }

  @override
  Future<List<dynamic>> getRecentEpisodes(String libraryId, {int limit = 25, int page = 0}) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.loadSubscribedShows();
      return PodcastFeedService.instance.getRecentEpisodes(limit: limit, page: page);
    }
    return [];
  }

  @override
  Future<List<dynamic>?> getPersonalizedView(
    String libraryId, {
    bool minified = true,
    List<String> include = const ['numEpisodesIncomplete'],
    List<String>? shelves,
    int? limit,
  }) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.loadSubscribedShows();
      final newestEntities = <Map<String, dynamic>>[];
      final continueEntities = <Map<String, dynamic>>[];
      for (final show in PodcastFeedService.instance.shows) {
        if (show.episodes.isNotEmpty) {
          final showItem = show.toAbsItem(libraryId);
          showItem['recentEpisode'] = show.episodes.first.toAbsEpisode(show.id);
          newestEntities.add(showItem);
        }
        for (final ep in show.episodes) {
          final progress = await getItemProgress('${show.id}_${ep.id}');
          if (progress != null) {
            final cur = (progress['currentTime'] as num?)?.toDouble() ?? 0.0;
            final isFinished = progress['isFinished'] as bool? ?? false;
            if (cur > 0 && !isFinished) {
              final showItem = show.toAbsItem(libraryId);
              final epMap = ep.toAbsEpisode(show.id);
              epMap['userMediaProgress'] = progress;
              showItem['recentEpisode'] = epMap;
              continueEntities.add(showItem);
              break;
            }
          }
        }
      }
      final sections = <Map<String, dynamic>>[];
      if (continueEntities.isNotEmpty) {
        sections.add({
          'id': 'continue-listening',
          'type': 'continue-listening',
          'label': 'Continue Listening',
          'entities': continueEntities,
        });
      }
      if (newestEntities.isNotEmpty) {
        sections.add({
          'id': 'newest-episodes',
          'type': 'episode',
          'label': 'Newest Episodes',
          'entities': newestEntities,
        });
      }
      return sections;
    }

    final List<Map<String, dynamic>> rawItems = LocalLibraryService.isLocalLibrary(libraryId)
        ? await LocalLibraryService.instance.getLocalBooks(libraryId)
        : (await _getOrLoadBooks(libraryId))
            .map((b) => b.toAbsItem(libraryId))
            .toList();

    final continueListening = <Map<String, dynamic>>[];
    final continueReading = <Map<String, dynamic>>[];
    final recentlyAdded = <Map<String, dynamic>>[];

    for (final item in rawItems) {
      final itemId = item['id'] as String? ?? '';
      final progress = await getItemProgress(itemId);
      if (progress != null) {
        final cur = (progress['currentTime'] as num?)?.toDouble() ?? 0.0;
        final ebProg = (progress['ebookProgress'] as num?)?.toDouble() ?? 0.0;
        final isFinished = progress['isFinished'] as bool? ?? false;
        final isHidden = progress['hideFromContinueListening'] == true;
        if (cur > 0 && !isFinished && !isHidden) {
          item['userMediaProgress'] = progress;
          continueListening.add(item);
        }
        if (ebProg > 0 &&
            ebProg < 1.0 &&
            !isFinished &&
            !isHidden &&
            (item['media'] as Map?)?['ebookFile'] != null) {
          item['userMediaProgress'] = progress;
          continueReading.add(item);
        }
      }
      recentlyAdded.add(item);
    }

    int byLastUpdate(Map<String, dynamic> a, Map<String, dynamic> b) {
      final progA = a['userMediaProgress'] as Map<String, dynamic>?;
      final progB = b['userMediaProgress'] as Map<String, dynamic>?;
      final timeA = (progA?['lastUpdate'] ?? progA?['updatedAt'] ?? 0) as num;
      final timeB = (progB?['lastUpdate'] ?? progB?['updatedAt'] ?? 0) as num;
      return timeB.compareTo(timeA);
    }

    continueListening.sort(byLastUpdate);
    continueReading.sort(byLastUpdate);

    final sections = <Map<String, dynamic>>[];
    if (continueListening.isNotEmpty) {
      sections.add({
        'id': 'continue-listening',
        'type': 'continue-listening',
        'label': 'Continue Listening',
        'entities': continueListening,
      });
    }
    if (continueReading.isNotEmpty) {
      sections.add({
        'id': 'continue-reading',
        'type': 'continue-reading',
        'label': 'Continue Reading',
        'entities': continueReading,
      });
    }
    if (recentlyAdded.isNotEmpty) {
      sections.add({
        'id': 'recently-added',
        'type': 'recently-added',
        'label': 'Recently Added',
        'entities': recentlyAdded.take(10).toList(),
      });
    }
    return sections;
  }

  @override
  Future<Map<String, dynamic>?> getLibraryItem(String itemId, {bool expanded = false}) async {
    if (LocalLibraryService.isLocalItem(itemId)) {
      return LocalLibraryService.instance.getLocalItem(itemId);
    }
    if (itemId.startsWith('show_')) {
      final show = PodcastFeedService.instance.findShow(itemId);
      if (show != null) {
        return show.toAbsItem(PodcastFeedService.podcastLibraryId);
      }
    }

    for (final books in _cachedBooksByLibrary.values) {
      final b = books.where((book) => book.id == itemId).firstOrNull;
      if (b != null) return b.toAbsItem(allLibrariesId);
    }

    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where((k) => k.startsWith('onedrive_cached_books_'));
    for (final k in keys) {
      final raw = prefs.getString(k);
      if (raw != null) {
        try {
          final list = (jsonDecode(raw) as List<dynamic>)
              .map((e) => OneDriveBook.fromJson(Map<String, dynamic>.from(e as Map)));
          final found = list.where((b) => b.id == itemId).firstOrNull;
          if (found != null) return found.toAbsItem(allLibrariesId);
        } catch (_) {}
      }
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> startPlaybackSession(
    String itemId, {
    String? episodeId,
    bool forceDirectPlay = false,
    bool forceTranscode = false,
    double? startOffset,
  }) async {
    await ensureMediaReady();

    if (episodeId != null) {
      var (show, episode) = PodcastFeedService.instance.findEpisode(episodeId);
      if (show == null && itemId.isNotEmpty) {
        show = PodcastFeedService.instance.findShow(itemId);
        episode = show?.episodes.where((e) => e.id == episodeId).firstOrNull;
      }
      if (show != null && episode != null) {
        final progressKey = '${show.id}-${episode.id}';
        var progress = await getItemProgress(progressKey);
        progress ??= await getItemProgress('${show.id}_${episode.id}');
        final currentTime = startOffset ??
            (progress?['currentTime'] as num?)?.toDouble() ??
            0.0;
        return {
          'id': 'session_${show.id}_${episode.id}',
          'libraryItemId': show.id,
          'episodeId': episode.id,
          'mediaType': 'podcast',
          'mediaMetadata': {'title': episode.title, 'authorName': show.title},
          'audioTracks': [
            {
              'index': 1,
              'startOffset': 0.0,
              'duration': episode.duration,
              'title': episode.title,
              'contentUrl': episode.enclosureUrl,
              'mimeType': episode.enclosureType,
            }
          ],
          'chapters': <Map<String, dynamic>>[],
          'duration': episode.duration,
          'currentTime': currentTime,
        };
      }
    }

    if (episodeId == null && LocalLibraryService.isLocalItem(itemId)) {
      return LocalLibraryService.instance.startLocalPlaybackSession(
        itemId,
        startOffset: startOffset,
      );
    }

    final item = await getLibraryItem(itemId);
    if (item == null) return null;

    final media = item['media'] as Map<String, dynamic>? ?? {};
    final audioFiles = media['audioFiles'] as List<dynamic>? ?? [];
    final chapters = media['chapters'] as List<dynamic>? ?? [];
    final duration = (media['duration'] as num?)?.toDouble() ?? 0.0;

    final progress = await getItemProgress(itemId);
    final currentTime = startOffset ?? (progress?['currentTime'] as num?)?.toDouble() ?? 0.0;

    return {
      'id': 'session_$itemId',
      'libraryItemId': itemId,
      'mediaType': 'book',
      'mediaMetadata': media['metadata'] ?? {},
      'audioTracks': audioFiles,
      'chapters': chapters,
      'duration': duration,
      'currentTime': currentTime,
    };
  }

  @override
  Future<Map<String, dynamic>?> startEpisodePlaybackSession(
    String itemId,
    String episodeId, {
    bool forceTranscode = false,
  }) async {
    return startPlaybackSession(itemId, episodeId: episodeId);
  }

  @override
  Future<bool> syncPlaybackSession(
    String sessionId, {
    required double currentTime,
    required double duration,
    int timeListened = 60,
  }) async {
    final rawItemId = sessionId.startsWith('session_')
        ? sessionId.substring('session_'.length)
        : sessionId;
    final prefs = await SharedPreferences.getInstance();
    final isFinished = duration > 0 && currentTime >= duration - 15;
    final progress = duration > 0 ? (currentTime / duration).clamp(0.0, 1.0) : 0.0;

    String libItemId = rawItemId;
    String? epId;
    if (rawItemId.contains('-')) {
      final idx = rawItemId.indexOf('-');
      libItemId = rawItemId.substring(0, idx);
      epId = rawItemId.substring(idx + 1);
    } else if (rawItemId.contains('_') && (rawItemId.startsWith('show_') || rawItemId.contains('_ep_'))) {
      final epIdx = rawItemId.indexOf('_ep_');
      if (epIdx != -1) {
        libItemId = rawItemId.substring(0, epIdx);
        epId = rawItemId.substring(epIdx + 1);
      }
    }

    final existing = await getItemProgress(rawItemId);
    final data = {
      ...?existing,
      'libraryItemId': libItemId,
      if (epId != null) 'episodeId': epId,
      'currentTime': currentTime,
      'timeListened': timeListened,
      'duration': duration,
      'progress': progress,
      'isFinished': isFinished,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };

    await prefs.setString('$_progressKeyPrefix$rawItemId', jsonEncode(data));
    if (epId != null) {
      await prefs.setString('$_progressKeyPrefix$libItemId-$epId', jsonEncode(data));
      await prefs.setString('$_progressKeyPrefix${libItemId}_$epId', jsonEncode(data));
    }

    onProgressUpdated?.call(data);

    if (LocalLibraryService.isLocalItem(rawItemId)) {
      unawaited(LocalLibraryService.instance.saveLocalProgressHybrid(rawItemId, data));
    } else {
      FirebaseSyncService.instance.recordProgress(
        bookId: rawItemId,
        currentTime: currentTime,
        duration: duration,
        progress: progress,
        isFinished: isFinished,
        immediate: false,
      );

      OneDriveSyncService.instance.recordProgress(
        itemId: rawItemId,
        currentTime: currentTime,
        duration: duration,
        progress: progress,
        isFinished: isFinished,
      );
    }
    return true;
  }

  @override
  Future<bool> updateProgress(
    String itemId, {
    required double currentTime,
    required double duration,
    bool? isFinished,
    bool hideFromContinueListening = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final finished = isFinished ?? (duration > 0 && currentTime >= duration - 15);
    final progress = duration > 0 ? (currentTime / duration).clamp(0.0, 1.0) : 0.0;

    String libItemId = itemId;
    String? epId;
    if (itemId.contains('-')) {
      final idx = itemId.indexOf('-');
      libItemId = itemId.substring(0, idx);
      epId = itemId.substring(idx + 1);
    } else if (itemId.contains('_') && (itemId.startsWith('show_') || itemId.contains('_ep_'))) {
      final epIdx = itemId.indexOf('_ep_');
      if (epIdx != -1) {
        libItemId = itemId.substring(0, epIdx);
        epId = itemId.substring(epIdx + 1);
      }
    }

    final data = {
      'libraryItemId': libItemId,
      if (epId != null) 'episodeId': epId,
      'currentTime': currentTime,
      'duration': duration,
      'progress': progress,
      'isFinished': finished,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };

    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
    if (epId != null) {
      await prefs.setString('$_progressKeyPrefix$libItemId-$epId', jsonEncode(data));
      await prefs.setString('$_progressKeyPrefix${libItemId}_$epId', jsonEncode(data));
    }

    onProgressUpdated?.call(data);

    if (LocalLibraryService.isLocalItem(itemId)) {
      unawaited(LocalLibraryService.instance.saveLocalProgressHybrid(itemId, data));
      return true;
    }

    final isPodcast = itemId.contains('ep_') || itemId.startsWith('show_');
    if (isPodcast) {
      FirebaseSyncService.instance.recordProgress(
        bookId: itemId,
        currentTime: currentTime,
        duration: duration,
        progress: progress,
        isFinished: finished,
        immediate: true,
      );
    }

    OneDriveSyncService.instance.recordProgress(
      itemId: itemId,
      currentTime: currentTime,
      duration: duration,
      progress: progress,
      isFinished: finished,
    );
    return true;
  }

  @override
  Future<bool> updateEbookProgress(
    String itemId, {
    required String ebookLocation,
    required double ebookProgress,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? <String, dynamic>{};
    final clamped = ebookProgress.clamp(0.0, 1.0);
    final data = <String, dynamic>{
      ...existing,
      'libraryItemId': itemId,
      'ebookLocation': ebookLocation,
      'ebookProgress': clamped,
      if (clamped >= 1.0) 'isFinished': true,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
    onProgressUpdated?.call(data);
    if (LocalLibraryService.isLocalItem(itemId)) {
      unawaited(LocalLibraryService.instance.saveLocalProgressHybrid(itemId, data));
    } else {
      OneDriveSyncService.instance.recordProgress(
        itemId: itemId,
        currentTime: (data['currentTime'] as num?)?.toDouble() ?? 0.0,
        duration: (data['duration'] as num?)?.toDouble() ?? 0.0,
        progress: (data['progress'] as num?)?.toDouble() ?? 0.0,
        isFinished: data['isFinished'] == true,
      );
    }
    return true;
  }

  @override
  Future<bool> resetProgress(String itemId, double duration,
      {String? progressId}) async {
    final prefs = await SharedPreferences.getInstance();
    final data = <String, dynamic>{
      'libraryItemId': itemId,
      'currentTime': 0.0,
      'duration': duration,
      'progress': 0.0,
      'ebookLocation': null,
      'ebookProgress': 0.0,
      'isFinished': false,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
    onProgressUpdated?.call(data);
    if (LocalLibraryService.isLocalItem(itemId)) {
      await LocalLibraryService.instance.resetLocalProgressHybrid(itemId, duration: duration);
    } else {
      OneDriveSyncService.instance.recordProgress(
        itemId: itemId,
        currentTime: 0.0,
        duration: duration,
        progress: 0.0,
        isFinished: false,
      );
      if (itemId.contains('ep_') || itemId.startsWith('show_')) {
        FirebaseSyncService.instance.resetProgress(itemId);
      }
    }
    return true;
  }

  @override
  Future<Map<String, dynamic>?> getItemProgress(String itemId) async {
    if (LocalLibraryService.isLocalItem(itemId)) {
      return LocalLibraryService.instance.getLocalProgress(itemId);
    }
    final prefs = await SharedPreferences.getInstance();
    Map<String, dynamic>? localData;
    int localUpdate = 0;
    final raw = prefs.getString('$_progressKeyPrefix$itemId');
    if (raw != null) {
      try {
        localData = jsonDecode(raw) as Map<String, dynamic>;
        localUpdate = (localData['lastUpdate'] as num?)?.toInt() ?? 0;
      } catch (_) {}
    }
    final isPodcast = itemId.contains('ep_') || itemId.startsWith('show_');
    if (isPodcast) {
      final cloud = FirebaseSyncService.instance.getProgress(bookId: itemId);
      if (cloud != null && cloud.updatedAt.millisecondsSinceEpoch > localUpdate) {
        final data = {
          ...?localData,
          'libraryItemId': itemId,
          'currentTime': cloud.currentTime,
          'duration': cloud.duration,
          'progress': cloud.progress,
          'isFinished': cloud.isFinished,
          'lastUpdate': cloud.updatedAt.millisecondsSinceEpoch,
        };
        await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
        return data;
      }
    }
    return localData;
  }

  @override
  Future<Map<String, dynamic>?> getEpisodeProgress(String itemId, String episodeId) async {
    final hyphen = await getItemProgress('$itemId-$episodeId');
    if (hyphen != null) return hyphen;
    return getItemProgress('${itemId}_$episodeId');
  }

  @override
  Future<List<Map<String, dynamic>>?> getAllProgress() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where((k) => k.startsWith(_progressKeyPrefix));
    final list = <Map<String, dynamic>>[];
    for (final k in keys) {
      final raw = prefs.getString(k);
      if (raw != null) {
        try {
          list.add(jsonDecode(raw) as Map<String, dynamic>);
        } catch (_) {}
      }
    }
    return list;
  }

  @override
  Future<Map<String, dynamic>?> getListeningStats() async {
    final prefs = await SharedPreferences.getInstance();
    final total = prefs.getDouble(_statsTotalKey) ?? 0.0;
    final daysRaw = prefs.getString(_statsDaysKey);
    final days = daysRaw != null
        ? (jsonDecode(daysRaw) as Map<String, dynamic>)
        : <String, dynamic>{};
    final itemsRaw = prefs.getString(_statsItemsKey);
    final items = itemsRaw != null
        ? (jsonDecode(itemsRaw) as Map<String, dynamic>)
        : <String, dynamic>{};

    return DirectCloudFeatures.instance.enrichListeningStats({
      'totalTime': total,
      'dayListeningMap': days,
      'days': days,
      'items': items,
    });
  }

  // ── Danger Zone (Platform-Isolated + Hybrid Podcast Progress) ──────────────

  static Future<void> resetAllProgressAndStats() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().toList()) {
      if (k == PodcastFeedService.storageKey) continue;
      if (k.startsWith(_progressKeyPrefix) ||
          k.contains('progress_') ||
          k.contains('bookmark') ||
          k == _statsTotalKey ||
          k == _statsDaysKey ||
          k == _statsItemsKey) {
        await prefs.remove(k);
      }
    }
    await DirectCloudFeatures.instance.clearProgressAndStats();
    await OneDriveSyncService.instance.syncToCloud();
    await PodcastFeedService.instance.clearAllPodcastProgress();
    onLibraryBooksUpdated?.call();
  }

  static Future<void> removeAllLibrariesAndDb() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().toList()) {
      if (k == _librariesPrefsKey || k.startsWith('onedrive_cached_books_')) {
        await prefs.remove(k);
      }
    }
    _cachedBooksByLibrary.clear();
    final podcastLib = {
      'id': PodcastFeedService.podcastLibraryId,
      'name': 'Podcasts',
      'mediaType': 'podcast',
      'icon': 'podcast',
      'folders': [],
    };
    await prefs.setString(_librariesPrefsKey, jsonEncode([podcastLib]));
    await OneDriveSyncService.instance.syncToCloud();
    onLibraryBooksUpdated?.call();
  }

  static Future<void> factoryReset() async {
    await OneDriveSyncService.instance.deleteCloudSyncFile();
    _cachedBooksByLibrary.clear();
    final prefs = await SharedPreferences.getInstance();
    await DirectCloudFeatures.clearPrefsPreservingAuth(prefs);
    await PodcastFeedService.instance.clearAllPodcastProgress();
    final podcastLib = {
      'id': PodcastFeedService.podcastLibraryId,
      'name': 'Podcasts',
      'mediaType': 'podcast',
      'icon': 'podcast',
      'folders': [],
    };
    await prefs.setString(_librariesPrefsKey, jsonEncode([podcastLib]));
    onLibraryBooksUpdated?.call();
  }

  @override
  Future<bool> setPersonalNote(String itemId, String? note) =>
      DirectCloudFeatures.instance.setPersonalNote(itemId, note);

  @override
  Future<bool> hasServerNotifications() async => true;

  @override
  Future<({List<ServerNotification> items, int total})?> serverNotifications({
    int limit = 20,
    int offset = 0,
  }) =>
      DirectCloudFeatures.instance.serverNotifications(limit: limit, offset: offset);

  @override
  Future<int?> unreadNotificationCount() =>
      DirectCloudFeatures.instance.unreadNotificationCount();

  @override
  Future<bool> markNotificationRead(int id) =>
      DirectCloudFeatures.instance.markNotificationRead(id);

  @override
  Future<bool> markAllNotificationsRead() =>
      DirectCloudFeatures.instance.markAllNotificationsRead();

  @override
  Future<bool> dismissNotification(int id) =>
      DirectCloudFeatures.instance.dismissNotification(id);

  @override
  Future<bool> clearNotifications() =>
      DirectCloudFeatures.instance.clearNotifications();

  @override
  Future<Map<String, String>?> notificationLevels() =>
      DirectCloudFeatures.instance.notificationLevels();

  @override
  Future<bool> setNotificationLevels(Map<String, String> levels) =>
      DirectCloudFeatures.instance.setNotificationLevels(levels);

  @override
  Future<bool?> achievementsEnabled() =>
      DirectCloudFeatures.instance.achievementsEnabled();

  @override
  Future<bool> setAchievementsEnabled(bool enabled) =>
      DirectCloudFeatures.instance.setAchievementsEnabled(enabled);

  @override
  Future<AchievementCatalogue?> achievements({bool fresh = false}) async {
    final stats = await getListeningStats();
    final progressList = await getAllProgress() ?? const [];
    final sessions = await getAllSessions(limit: 100);
    await PodcastFeedService.instance.loadSubscribedShows();
    final libs = await getLibraries();
    final allBooks = <OneDriveBook>[];
    for (final l in libs) {
      final id = l['id'] as String?;
      if (id == null || id == PodcastFeedService.podcastLibraryId) continue;
      allBooks.addAll(await _getOrLoadBooks(id));
    }
    return DirectCloudFeatures.instance.computeAchievementsFromRawData(
      stats: stats,
      progressList: progressList,
      sessions: sessions,
      podcastShowsCount: PodcastFeedService.instance.shows.length,
      books: allBooks.map((b) => (
            hasEbook: false,
            genres: b.genres,
            author: b.author,
            series: b.series,
            narrator: b.narrator,
            publishedYear: b.publishedYear,
            durationSeconds: b.duration,
          )),
    );
  }

  @override
  String getCoverUrl(
    String itemId, {
    int? width = 400,
    int? updatedAt,
    String? coverSlot,
  }) {
    if (itemId.startsWith('http://') || itemId.startsWith('https://')) {
      return itemId;
    }
    final overrideCover = MetadataOverrideService().coverUrlFor(itemId);
    if (overrideCover != null && overrideCover.isNotEmpty) {
      return overrideCover;
    }
    if (itemId.startsWith('local_')) {
      return LocalLibraryService.instance.getLocalCoverPath(itemId) ?? '';
    }
    final podShow = PodcastFeedService.instance.findShow(itemId);
    if (podShow != null && podShow.coverUrl.isNotEmpty) {
      // Prefer the locally cached, resized cover when it exists.
      return PodcastFeedService.instance.getCachedCoverPath(itemId) ??
          podShow.coverUrl;
    }
    final (epShow, ep) = PodcastFeedService.instance.findEpisode(itemId);
    if (ep != null) {
      if (ep.coverUrl != null && ep.coverUrl!.isNotEmpty) {
        return ep.coverUrl!;
      }
      if (epShow != null && epShow.coverUrl.isNotEmpty) {
        return PodcastFeedService.instance.getCachedCoverPath(epShow.id) ??
            epShow.coverUrl;
      }
    }
    for (final books in _cachedBooksByLibrary.values) {
      final book = books.where((b) => b.id == itemId).firstOrNull;
      if (book != null && book.coverFileId != null && book.coverFileId!.isNotEmpty) {
        return OneDriveStreamServer.instance.getStreamUrl(book.coverFileId!);
      }
    }
    if (itemId.startsWith('/') || itemId.startsWith('file://')) {
      return itemId;
    }
    return '';
  }

  @override
  Future<bool> updateLibrary(String id, Map<String, dynamic> body) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_librariesPrefsKey);
      if (raw == null) return false;
      final libs = (jsonDecode(raw) as List<dynamic>)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final idx = libs.indexWhere((l) => l['id'] == id);
      if (idx == -1) return false;
      final lib = Map<String, dynamic>.from(libs[idx]);
      if (body.containsKey('name')) lib['name'] = body['name'];
      if (body.containsKey('icon')) lib['icon'] = body['icon'];
      libs[idx] = lib;
      await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
      await OneDriveSyncService.instance.syncToCloud();
      onLibraryBooksUpdated?.call();
      return true;
    } catch (e) {
      debugPrint('[OneDriveAPI] updateLibrary error: $e');
      return false;
    }
  }

  @override
  Future<bool> updateItemMedia(
    String itemId,
    Map<String, dynamic> media, {
    List<String>? tags,
  }) async {
    if (PodcastFeedService.instance.isSubscribed(itemId)) {
      final show = PodcastFeedService.instance.findShow(itemId);
      if (show != null) {
        final updatedShow = show.copyWith(
          title: media['title'] as String? ?? show.title,
          author: (media['author'] ?? media['authorName'] ?? media['artistName']) as String? ?? show.author,
          description: media['description'] as String? ?? show.description,
        );
        await PodcastFeedService.instance.subscribe(updatedShow);
        onLibraryBooksUpdated?.call();
        return true;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final list = entry.value;
      final idx = list.indexWhere((b) => b.id == itemId);
      if (idx == -1) continue;
      final current = list[idx];
      final title = media['title'] as String?;
      String? author;
      if (media['authors'] is List) {
        author = (media['authors'] as List).map((a) => a is Map ? a['name'] : a.toString()).join(', ');
      } else if (media['author'] != null || media['authorName'] != null) {
        author = (media['author'] ?? media['authorName']) as String?;
      }
      String? narrator;
      if (media['narrators'] is List) {
        narrator = (media['narrators'] as List).map((n) => n is Map ? n['name'] : n.toString()).join(', ');
      } else if (media['narrator'] != null || media['narratorName'] != null) {
        narrator = (media['narrator'] ?? media['narratorName']) as String?;
      }
      String? seriesName;
      String? seriesPart;
      if (media['series'] is List && (media['series'] as List).isNotEmpty) {
        final s0 = (media['series'] as List).first;
        if (s0 is Map) {
          seriesName = s0['name'] as String?;
          seriesPart = s0['sequence']?.toString();
        } else if (s0 is String) {
          seriesName = s0;
        }
      } else if (media['series'] is String) {
        seriesName = media['series'] as String?;
        seriesPart = media['volumeNumber']?.toString() ?? media['seriesPart']?.toString();
      }
      final genres = media['genres'] is List
          ? (media['genres'] as List).map((g) => g.toString().trim()).where((g) => g.isNotEmpty).toList()
          : null;
      list[idx] = current.copyWith(
        title: (title != null && title.isNotEmpty) ? title : current.title,
        author: (author != null && author.isNotEmpty) ? author : current.author,
        narrator: narrator ?? current.narrator,
        description: media['description'] as String? ?? current.description,
        publisher: media['publisher'] as String? ?? current.publisher,
        publishedYear: media['publishedYear'] as String? ?? current.publishedYear,
        asin: media['asin'] as String? ?? current.asin,
        series: seriesName ?? current.series,
        seriesPart: seriesPart ?? current.seriesPart,
        genres: genres ?? current.genres,
      );
      await prefs.setString(
        'onedrive_cached_books_$libId',
        jsonEncode(list.map((b) => b.toJson()).toList()),
      );
      onLibraryBooksUpdated?.call();
      return true;
    }
    return false;
  }

  // ── Local item deletion & filter/series/author tab support ──────────────

  @override
  Future<int> deleteLibraryItem(String itemId, {bool hard = false}) async {
    if (PodcastFeedService.instance.isSubscribed(itemId)) {
      await PodcastFeedService.instance.unsubscribe(itemId);
      return 200;
    }
    if (LocalLibraryService.isLocalItem(itemId)) {
      final ok = await LocalLibraryService.instance
          .removeLocalBook(itemId, deleteFiles: hard);
      return ok ? 200 : 404;
    }
    // Remove from OneDrive cache.
    bool removed = false;
    final prefs = await SharedPreferences.getInstance();
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final list = entry.value;
      final before = list.length;
      list.removeWhere((b) => b.id == itemId);
      if (list.length != before) {
        removed = true;
        await prefs.setString(
          'onedrive_cached_books_$libId',
          jsonEncode(list.map((b) => b.toJson()).toList()),
        );
      }
    }
    if (removed) onLibraryBooksUpdated?.call();
    return removed ? 200 : 404;
  }

  @override
  Future<int> deleteLibraryItems(List<String> itemIds, {bool hard = false}) async {
    int count = 0;
    for (final id in itemIds) {
      final res = await deleteLibraryItem(id, hard: hard);
      if (res == 200) count++;
    }
    return count > 0 ? 200 : 404;
  }

  @override
  Future<Map<String, dynamic>?> getLibraryFilterData(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance.getLocalFilterData(libraryId);
    }
    final books = await _getOrLoadBooks(libraryId);
    final authors = <String>{};
    final genres = <String>{};
    final narrators = <String>{};
    final series = <String>{};
    for (final b in books) {
      for (final a in _splitNames(b.author)) authors.add(a);
      for (final n in _splitNames(b.narrator ?? '')) narrators.add(n);
      if (b.series != null && b.series!.trim().isNotEmpty) series.add(b.series!.trim());
      for (final g in b.genres) if (g.isNotEmpty) genres.add(g);
    }
    return {
      'authors': authors.map((a) => {'id': a, 'name': a}).toList(),
      'genres': genres.map((g) => {'id': g, 'name': g}).toList(),
      'tags': const <dynamic>[],
      'series': series.map((s) => {'id': s, 'name': s}).toList(),
      'narrators': narrators.map((n) => {'id': n, 'name': n}).toList(),
    };
  }

  @override
  Future<Map<String, dynamic>?> getSeries(
    String seriesId, {
    String? libraryId,
    void Function(List<dynamic> books, int total, {double? totalDuration})?
        onPageLoaded,
  }) async {
    if (libraryId != null && LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance.getLocalSeries(libraryId);
    }
    String targetName = seriesId;
    if (targetName.startsWith('series_')) {
      final raw = targetName.substring('series_'.length);
      try {
        var padded = raw;
        while (padded.length % 4 != 0) padded += '=';
        targetName = utf8.decode(base64Url.decode(padded));
      } catch (_) {
        targetName = raw;
      }
    }
    final targetNorm = _normalizeSeriesName(targetName).toLowerCase();
    final allBooks = <OneDriveBook>[];
    if (libraryId != null && libraryId.isNotEmpty) {
      allBooks.addAll(await _getOrLoadBooks(libraryId));
    }
    for (final entry in _cachedBooksByLibrary.entries) {
      if (entry.key != libraryId) {
        for (final b in entry.value) {
          if (!allBooks.any((e) => e.id == b.id)) allBooks.add(b);
        }
      }
    }
    final matched = allBooks.where((b) {
      if (b.series == null || b.series!.trim().isEmpty) return false;
      final s = b.series!.trim().toLowerCase();
      final sNorm = _normalizeSeriesName(b.series!).toLowerCase();
      final t = targetName.trim().toLowerCase();
      return s == t || sNorm == targetNorm || sNorm.contains(targetNorm) || targetNorm.contains(sNorm);
    }).toList();
    matched.sort((a, b) {
      final seqA = double.tryParse(a.seriesPart ?? '') ?? 0.0;
      final seqB = double.tryParse(b.seriesPart ?? '') ?? 0.0;
      return seqA.compareTo(seqB);
    });
    final effLibId = libraryId ?? (matched.isNotEmpty ? matched.first.folderId : '');
    final items = matched.map((b) => b.toAbsItem(effLibId)).toList();
    final totalDuration = matched.fold<double>(0.0, (sum, b) => sum + b.duration);
    onPageLoaded?.call(items, items.length, totalDuration: totalDuration);
    return {
      'id': seriesId,
      'name': targetName,
      'books': items,
      'total': items.length,
      'totalDuration': totalDuration,
    };
  }

  @override
  Future<List<Map<String, dynamic>>> getLibraryAuthors(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final list = await LocalLibraryService.instance.getLocalAuthors(libraryId);
      return list.cast<Map<String, dynamic>>();
    }
    final books = await _getOrLoadBooks(libraryId);
    final authorMap = <String, int>{};
    for (final b in books) {
      for (final a in _splitNames(b.author)) {
        authorMap[a] = (authorMap[a] ?? 0) + 1;
      }
    }
    final authors = authorMap.entries.map((e) => {
          'id': 'author_${e.key.hashCode.abs()}',
          'name': e.key,
          'numBooks': e.value,
        }).toList();
    authors.sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
    return authors;
  }

  @override
  Future<Map<String, dynamic>?> getAuthorById(
    String authorId, {
    String? libraryId,
  }) async {
    if ((libraryId != null && LocalLibraryService.isLocalLibrary(libraryId)) ||
        authorId.startsWith('author_')) {
      final local = await LocalLibraryService.instance
          .getLocalAuthorById(authorId, libraryId: libraryId);
      if (local != null) return local;
    }
    return super.getAuthorById(authorId, libraryId: libraryId);
  }

  @override
  Future<Map<String, dynamic>?> searchLibrary(
    String libraryId,
    String query, {
    int limit = 25,
  }) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance
          .searchLocalLibrary(libraryId, query, limit: limit);
    }
    return super.searchLibrary(libraryId, query, limit: limit);
  }
}
