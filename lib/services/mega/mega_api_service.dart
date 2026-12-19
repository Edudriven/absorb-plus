import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../models/podcast_models.dart';
import '../achievements.dart';
import '../api_service.dart';
import '../book_search_index.dart';
import '../direct_cloud_api_mixin.dart';
import '../direct_cloud_features.dart';
import '../direct_cloud_item_query.dart';
import '../download_service.dart';
import '../firebase_sync_service.dart';
import '../gdrive_api_service.dart';
import '../gdrive_metadata_parser.dart';
import '../local_library_service.dart';
import '../metadata_override_service.dart';
import '../player_settings.dart';
import '../podcast_feed_service.dart';
import '../server_backend.dart';
import '../server_notifications.dart';
import 'mega_book_models.dart';
import 'mega_client.dart';
import 'mega_stream_server.dart';
import 'mega_sync_service.dart';

/// Standalone [ApiService] implementation for streaming audiobooks directly
/// from MEGA Cloud (`mega.nz`) without running an Audiobookshelf server.
class MegaApiService extends ApiService with DirectCloudApiMixin {
  static const String allLibrariesId = 'all_libraries';
  static const String _librariesPrefsKey = 'mega_saved_libraries';
  static const String _progressKeyPrefix = 'mega_progress_';
  @override
  String get progressKeyPrefix => _progressKeyPrefix;
  @override
  String get bookmarkKeyPrefix => 'mega_bookmarks_';
  static const String _statsTotalKey = 'mega_listening_total_time';
  static const String _statsDaysKey = 'mega_listening_days_map';
  static const String _statsItemsKey = 'mega_listening_items_map';
  static const String _statsSessionsKey = 'mega_listening_recent_sessions';

  static final Map<String, List<MegaBook>> _cachedBooksByLibrary = {};
  static final Set<String> _scanningLibraries = {};
  @override
  bool isLibraryScanning(String libraryId) => _scanningLibraries.contains(libraryId);
  static VoidCallback? onLibraryBooksUpdated;
  static void Function(Map<String, dynamic>)? onProgressUpdated;
  static DateTime? _lastCloudLibsSyncAt;
  static Future<void> signOut() async => MegaClient.signOut();

  final MegaClient client = MegaClient();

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

  MegaApiService({
    super.baseUrl = 'mega://cloud',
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
    MegaStreamServer.instance.coverUrlResolver = (id) => getCoverUrl(id);
    MegaStreamServer.instance.siblingTracksResolver = (handle) {
      for (final books in _cachedBooksByLibrary.values) {
        for (final b in books) {
          if (b.tracks.any((t) => t.handle == handle)) {
            return b.tracks.map((t) => t.handle).toList();
          }
        }
      }
      return const [];
    };
    await client.restoreSession();
    if (client.isLoggedIn) {
      await MegaStreamServer.instance.start(client);
    }
  }

  @override
  ServerBackend get backend => ServerBackend.mega;

  @override
  bool get isMega => true;

  @override
  bool get isDirectCloud => true;

  @override
  String buildEbookUrl(String itemId, String ino) {
    if (ino.startsWith('file://')) return ino;
    if (ino.startsWith('/')) return Uri.file(ino).toString();
    return MegaStreamServer.instance.getStreamUrl(ino);
  }

  static Map<String, dynamic> _buildEbookFileMap(MegaNode n) {
    final ext = n.name.contains('.') ? n.name.split('.').last.toLowerCase() : 'epub';
    return {
      'ino': n.handle,
      'ebookFormat': ext,
      'metadata': {
        'filename': n.name,
        'ext': '.$ext',
        'size': n.size,
      },
    };
  }

  @override
  Future<void> ensureMediaReady() async {
    if (!client.isLoggedIn) {
      await client.restoreSession();
    }
    if (client.isLoggedIn) {
      await MegaStreamServer.instance.start(client);
      if (client.nodes.isEmpty) {
        unawaited(client.fetchNodes());
      }
    }
  }

  Future<MegaBook?> findBookById(String itemId) async {
    for (final books in _cachedBooksByLibrary.values) {
      final b = books.where((b) => b.id == itemId).firstOrNull;
      if (b != null) return b;
    }
    final allBooks = await _getOrLoadBooks(allLibrariesId);
    return allBooks.where((b) => b.id == itemId).firstOrNull;
  }

  Future<void> _updateBookInCache(MegaBook updated) async {
    final prefs = await SharedPreferences.getInstance();
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final list = entry.value;
      final idx = list.indexWhere((b) => b.id == updated.id);
      if (idx != -1) {
        list[idx] = updated;
        await prefs.setString(
          'mega_cached_books_$libId',
          jsonEncode(list.map((b) => b.toJson()).toList()),
        );
        onLibraryBooksUpdated?.call();
        return;
      }
    }
  }

  // ─── Library Management ───────────────────────────────────────────

  static Future<List<Map<String, dynamic>>> loadSavedLibraries() async {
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

    final hasAudiobooks = list.any((l) => l['id'] != PodcastFeedService.podcastLibraryId);
    if (MegaClient.instance.isLoggedIn &&
        !MegaSyncService.instance.isSyncing &&
        (!hasAudiobooks ||
            _lastCloudLibsSyncAt == null ||
            DateTime.now().difference(_lastCloudLibsSyncAt!) >
                const Duration(seconds: 30))) {
      _lastCloudLibsSyncAt = DateTime.now();
      final restored = await MegaSyncService.instance.syncFromCloud();
      if (restored) {
        final refreshedRaw = prefs.getString(_librariesPrefsKey);
        if (refreshedRaw != null) {
          try {
            final refreshedList = (jsonDecode(refreshedRaw) as List<dynamic>)
                .map((e) => Map<String, dynamic>.from(e as Map))
                .toList();
            if (refreshedList.isNotEmpty) {
              return refreshedList;
            }
          } catch (_) {}
        }
      }
    }

    final hasPodcast = list.any((l) => l['id'] == PodcastFeedService.podcastLibraryId);
    if (!hasPodcast) {
      list.add({
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': [],
      });
    }
    return list;
  }

  static Future<void> saveLibraries(List<Map<String, dynamic>> libs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
    await MegaSyncService.instance.syncToCloud();
  }

  static Future<Map<String, dynamic>> addLibraryFolder({
    required String name,
    required String folderHandle,
  }) async {
    final libs = await loadSavedLibraries();
    final id = 'mega_lib_$folderHandle';
    libs.removeWhere((l) => l['id'] == id || l['folderHandle'] == folderHandle);
    final newLib = {
      'id': id,
      'name': name,
      'mediaType': 'book',
      'icon': 'audiobooks',
      'folderHandle': folderHandle,
      'folders': [
        {
          'id': folderHandle,
          'name': name,
          'fullPath': '/$name',
        }
      ],
    };
    libs.add(newLib);
    await saveLibraries(libs);
    return newLib;
  }

  static Future<void> addFolderToLibrary({
    required String libraryId,
    required String folderHandle,
    required String folderName,
  }) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return;
    final libs = await loadSavedLibraries();
    final idx = libs.indexWhere((l) => l['id'] == libraryId);
    if (idx == -1) return;

    final lib = Map<String, dynamic>.from(libs[idx]);
    final rawFolders = (lib['folders'] as List<dynamic>?) ?? [];
    final folders = rawFolders.map((f) => Map<String, dynamic>.from(f as Map)).toList();

    if (folders.isEmpty && lib['folderHandle'] != null) {
      folders.add({
        'id': lib['folderHandle'],
        'name': lib['name'] ?? 'MEGA Folder',
        'fullPath': '/${lib['name'] ?? 'MEGA Folder'}',
      });
    }

    if (!folders.any((f) => f['id'] == folderHandle)) {
      folders.add({
        'id': folderHandle,
        'name': folderName,
        'fullPath': '/$folderName',
      });
    }
    lib['folders'] = folders;
    lib['folderHandle'] ??= folderHandle;
    libs[idx] = lib;
    await saveLibraries(libs);
    onLibraryBooksUpdated?.call();
  }

  static Future<int> getFolderBooksCount(String libraryId, String folderHandle) async {
    var books = _cachedBooksByLibrary[libraryId];
    if (books == null) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('mega_cached_books_$libraryId');
      if (raw != null) {
        try {
          books = (jsonDecode(raw) as List<dynamic>)
              .map((j) => MegaBook.fromJson(Map<String, dynamic>.from(j as Map)))
              .toList();
        } catch (_) {}
      }
    }
    if (books == null) return 0;
    return books
        .where((b) =>
            b.rootFolderHandle == folderHandle || b.folderHandle == folderHandle)
        .length;
  }

  static Future<void> removeFolderFromLibrary({
    required String libraryId,
    required String folderHandle,
  }) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return;
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.removeLocalFolder(libraryId, folderHandle);
      onLibraryBooksUpdated?.call();
      return;
    }
    final libs = await loadSavedLibraries();
    final idx = libs.indexWhere((l) => l['id'] == libraryId);
    if (idx == -1) return;

    final lib = Map<String, dynamic>.from(libs[idx]);
    final rawFolders = (lib['folders'] as List<dynamic>?) ?? [];
    final folders = rawFolders
        .map((f) => Map<String, dynamic>.from(f as Map))
        .where((f) => f['id'] != folderHandle)
        .toList();

    if (folders.isEmpty) {
      await removeLibraryFolder(libraryId);
      return;
    }

    lib['folders'] = folders;
    if (lib['folderHandle'] == folderHandle) {
      lib['folderHandle'] = folders.first['id'];
    }
    libs[idx] = lib;
    await saveLibraries(libs);

    final cached = _cachedBooksByLibrary[libraryId];
    if (cached != null) {
      cached.removeWhere((b) =>
          b.rootFolderHandle == folderHandle || b.folderHandle == folderHandle);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'mega_cached_books_$libraryId',
        jsonEncode(cached.map((b) => b.toJson()).toList()),
      );
    }
    onLibraryBooksUpdated?.call();
  }

  static Future<void> removeLibraryFolder(String libraryId) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return;
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.removeLocalLibrary(libraryId);
      onLibraryBooksUpdated?.call();
      return;
    }
    final libs = await loadSavedLibraries();
    libs.removeWhere((l) => l['id'] == libraryId);
    await saveLibraries(libs);
    _cachedBooksByLibrary.remove(libraryId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('mega_cached_books_$libraryId');
    onLibraryBooksUpdated?.call();
  }

  static Future<int> getLibraryBooksCount(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance.getLocalLibraryBooksCount(libraryId);
    }
    final cached = _cachedBooksByLibrary[libraryId];
    if (cached != null) return cached.length;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('mega_cached_books_$libraryId');
    if (raw != null) {
      try {
        final list = jsonDecode(raw) as List;
        return list.length;
      } catch (_) {}
    }
    return 0;
  }

  static Future<bool> removeBookLocally(String itemId) async {
    bool removed = false;
    final prefs = await SharedPreferences.getInstance();
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final books = entry.value;
      final countBefore = books.length;
      books.removeWhere((b) => b.id == itemId);
      if (books.length != countBefore) {
        removed = true;
        await prefs.setString(
          'mega_cached_books_$libId',
          jsonEncode(books.map((b) => b.toJson()).toList()),
        );
      }
    }
    if (removed) {
      onLibraryBooksUpdated?.call();
    }
    return removed;
  }

  @override
  Future<List<dynamic>> getLibraries() async {
    final libs = await loadSavedLibraries();
    libs.removeWhere((l) => LocalLibraryService.isLocalLibrary(l['id'] as String?));
    final localLibs = await LocalLibraryService.instance.getLocalLibraries();
    for (final loc in localLibs) {
      if (!libs.any((l) => l['id'] == loc['id'])) {
        libs.add(loc);
      }
    }
    await PodcastFeedService.instance.loadSubscribedShows();
    final hasPodcast = libs.any((l) => l['id'] == PodcastFeedService.podcastLibraryId);
    if (!hasPodcast) {
      libs.add({
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': [],
      });
    }
    return libs;
  }

  Future<Map<String, dynamic>?> getLibrary(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final localLibs = await LocalLibraryService.instance.getLocalLibraries();
      return localLibs.where((l) => l['id'] == libraryId).firstOrNull;
    }
    final libs = await loadSavedLibraries();
    return libs.where((l) => l['id'] == libraryId).firstOrNull;
  }

  // ─── Audiobook Scanning & Discovery ───────────────────────────────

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
      final rawFolders = (lib?['folders'] as List<dynamic>?) ?? [];
      final folderHandles = <String>[];
      for (final f in rawFolders) {
        if (f is Map && f['id'] != null) {
          folderHandles.add(f['id'].toString());
        }
      }
      final fallbackHandle = lib?['folderHandle'] as String?;
      if (folderHandles.isEmpty && fallbackHandle != null && fallbackHandle.isNotEmpty) {
        folderHandles.add(fallbackHandle);
      }
      if (folderHandles.isEmpty) return false;

      await client.fetchNodes();
      await MegaStreamServer.instance.start(client);

      GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
        isScanning: true,
        done: 0,
        total: 0,
        stage: 'scanning',
        libraryId: libraryId,
      );

      final discoveredBooks = <MegaBook>[];
      final seenIds = <String>{};
      for (final fHandle in folderHandles) {
        final folderBooks = await _scanFolderRecursively(fHandle, libraryId);
        for (final b in folderBooks) {
          if (seenIds.add(b.id)) {
            discoveredBooks.add(b);
          }
        }
      }
      _cachedBooksByLibrary[libraryId] = discoveredBooks;

      // Index in BookSearchIndex for instant local meta search
      for (final b in discoveredBooks) {
        BookSearchIndex().patchItem(b.toAbsItem(libraryId));
      }

      // Cache locally
      final prefs = await SharedPreferences.getInstance();
      final jsonList = discoveredBooks.map((b) => b.toJson()).toList();
      await prefs.setString('mega_cached_books_$libraryId', jsonEncode(jsonList));

      onLibraryBooksUpdated?.call();

      _enrichBooksInBackground(libraryId, discoveredBooks);
      return true;
    } catch (e) {
      debugPrint('[MegaApiService] Error scanning library $libraryId: $e');
      GDriveApiService.enrichmentNotifier.value = EnrichmentProgress.idle;
      return false;
    } finally {
      _scanningLibraries.remove(libraryId);
    }
  }

  Future<List<MegaBook>> _scanFolderRecursively(String rootFolderHandle, String libraryId) async {
    final books = <MegaBook>[];

    // Traverse folder structure: look for folders with audio files
    Future<void> visitFolder(String handle, List<String> pathParts) async {
      final children = client.getChildren(handle);
      final audioFiles = children.where((n) => n.isAudio).toList();
      final ebookFiles = children.where((n) => n.isEbook).toList();
      final subfolders = children.where((n) => n.isFolder).toList();

      if (audioFiles.isNotEmpty) {
        // Find optional cover image in this folder
        final coverNode = children.where((n) => n.isCoverImage).firstOrNull;

        // Group into a book
        final bookFolder = client.nodes[handle];
        final folderName = bookFolder?.name ?? 'Unknown Audiobook';

        String title = folderName;
        String author = 'Unknown Author';

        if (pathParts.length >= 2) {
          author = pathParts[pathParts.length - 2];
          title = pathParts.last;
        } else if (pathParts.isNotEmpty) {
          title = pathParts.last;
        }

        // Disc sort audio tracks
        audioFiles.sort((a, b) => _naturalCompare(a.name, b.name));
        final tracks = <MegaTrack>[];
        for (var i = 0; i < audioFiles.length; i++) {
          final f = audioFiles[i];
          final ext = f.name.contains('.') ? f.name.split('.').last : 'mp3';
          // Estimate duration from size if not yet parsed: ~128kbps = 16KB/s
          final estimatedDuration = f.size > 0 ? (f.size / 16000.0) : 0.0;
          tracks.add(MegaTrack(
            handle: f.handle,
            filename: f.name,
            ext: ext,
            size: f.size,
            duration: estimatedDuration,
            trackNumber: i + 1,
            title: f.name,
          ));
        }

        var totalDur = tracks.fold<double>(0.0, (sum, t) => sum + t.duration);
        List<Map<String, dynamic>> parsedChapters = const [];
        String? parsedNarrator;
        String? parsedDescription;
        String? parsedYear;
        String? parsedPublisher;
        String? parsedSeries;
        String? parsedSeriesPart;

        if (tracks.length == 1) {
          try {
            final trackUrl = MegaStreamServer.instance.getStreamUrl(tracks.first.handle);
            final meta = await GDriveMetadataParser.parseMetadata(fileUrl: trackUrl)
                .timeout(const Duration(seconds: 4), onTimeout: () => null);
            if (meta != null) {
              if (meta.duration > 0) {
                totalDur = meta.duration;
                tracks[0] = tracks[0].copyWith(duration: meta.duration);
              }
              if (meta.chapters.isNotEmpty) {
                parsedChapters = meta.chapters;
              }
              if (meta.title != null && meta.title!.isNotEmpty) {
                title = meta.title!;
              }
              if (meta.author != null && meta.author!.isNotEmpty) {
                author = meta.author!;
              }
              parsedNarrator = meta.narrator;
              parsedDescription = meta.description;
              parsedYear = meta.publishedYear;
              parsedPublisher = meta.publisher;
              parsedSeries = meta.series;
              parsedSeriesPart = meta.seriesPart;
            }
          } catch (e) {
            debugPrint('[MegaApiService] Scan enrichment failed for ${tracks.first.filename}: $e');
          }
        } else if (tracks.length > 1) {
          var offset = 0.0;
          parsedChapters = [];
          for (var i = 0; i < tracks.length; i++) {
            final t = tracks[i];
            parsedChapters.add({
              'id': i,
              'start': offset,
              'end': offset + t.duration,
              'title': t.title ?? t.filename.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), ''),
            });
            offset += t.duration;
          }
        }

        books.add(MegaBook(
          id: 'mega_book_$handle',
          folderHandle: handle,
          rootFolderHandle: rootFolderHandle,
          title: title,
          author: author,
          narrator: parsedNarrator,
          description: parsedDescription,
          publishedYear: parsedYear,
          publisher: parsedPublisher,
          series: parsedSeries,
          seriesPart: parsedSeriesPart,
          coverNodeHandle: coverNode?.handle,
          tracks: tracks,
          chapters: parsedChapters,
          duration: totalDur,
          addedAt: bookFolder?.timestamp ?? DateTime.now(),
          ebookFile: ebookFiles.isNotEmpty ? _buildEbookFileMap(ebookFiles.first) : null,
        ));

        GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
          isScanning: true,
          done: books.length,
          total: books.length,
          stage: 'scanning',
          libraryId: libraryId,
        );
      } else if (ebookFiles.isNotEmpty) {
        final coverNode = children.where((n) => n.isCoverImage).firstOrNull;
        final bookFolder = client.nodes[handle];
        final folderAuthor = pathParts.length >= 2
            ? pathParts[pathParts.length - 2]
            : (pathParts.isNotEmpty ? pathParts.last : 'Unknown Author');
        for (final ef in ebookFiles) {
          final cleanTitle = ebookFiles.length == 1 && bookFolder != null && handle != rootFolderHandle
              ? bookFolder.name
              : ef.name.replaceAll(RegExp(r'\.[^.]+$'), '');
          books.add(MegaBook(
            id: 'mega_ebook_${ef.handle}',
            folderHandle: handle,
            rootFolderHandle: rootFolderHandle,
            title: cleanTitle,
            author: ebookFiles.length == 1 ? folderAuthor : (bookFolder?.name ?? 'Unknown Author'),
            coverNodeHandle: ebookFiles.length == 1 ? coverNode?.handle : null,
            tracks: const [],
            chapters: const [],
            duration: 0.0,
            addedAt: ef.timestamp,
            ebookFile: _buildEbookFileMap(ef),
          ));
        }
        GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
          isScanning: true,
          done: books.length,
          total: books.length,
          stage: 'scanning',
          libraryId: libraryId,
        );
      }

      for (final sf in subfolders) {
        await visitFolder(sf.handle, [...pathParts, sf.name]);
      }
    }

    final root = client.nodes[rootFolderHandle];
    await visitFolder(rootFolderHandle, root != null ? [root.name] : []);
    return books;
  }

  // ─── Library Items & Collections ──────────────────────────────────

  Future<List<MegaBook>> _getOrLoadBooks(String libraryId) async {
    if (libraryId == allLibrariesId) {
      final libs = await loadSavedLibraries();
      final all = <MegaBook>[];
      final seenIds = <String>{};
      for (final lib in libs) {
        final id = lib['id'] as String?;
        if (id == null || id == PodcastFeedService.podcastLibraryId || id == allLibrariesId) continue;
        final list = await _getOrLoadBooks(id);
        for (final b in list) {
          if (seenIds.add(b.id)) {
            all.add(b);
          }
        }
      }
      return all;
    }
    if (_cachedBooksByLibrary.containsKey(libraryId)) {
      return _cachedBooksByLibrary[libraryId]!;
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('mega_cached_books_$libraryId');
    if (raw != null) {
      try {
        final list = (jsonDecode(raw) as List<dynamic>)
            .map((j) => MegaBook.fromJson(Map<String, dynamic>.from(j as Map)))
            .toList();
        _cachedBooksByLibrary[libraryId] = list;
        for (final b in list) {
          BookSearchIndex().patchItem(b.toAbsItem(libraryId));
        }
        return list;
      } catch (_) {}
    }

    // Auto-scan on initial load if library hasn't been scanned yet
    if (!_scanningLibraries.contains(libraryId) &&
        libraryId != PodcastFeedService.podcastLibraryId &&
        libraryId != allLibrariesId) {
      unawaited(scanLibrary(libraryId));
    }
    return const [];
  }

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
      final prefs = await SharedPreferences.getInstance();
      final results = paged.map((s) {
        final item = s.toAbsItem(libraryId);
        final settingsRaw = prefs.getString('podcast_media_settings_${s.id}');
        if (settingsRaw != null) {
          try {
            final settings = jsonDecode(settingsRaw) as Map<String, dynamic>;
            final media = item['media'] as Map<String, dynamic>;
            media.addAll(settings);
          } catch (_) {}
        }
        return item;
      }).toList();
      return {
        'results': results,
        'total': total,
        'limit': limit,
        'page': page,
      };
    }

    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final rawItems = await LocalLibraryService.instance.getLocalBooks(libraryId);
      final allProg = await getAllProgress() ?? const [];
      final progMap = {
        for (final p in allProg)
          if ((p['libraryItemId'] as String?)?.isNotEmpty == true)
            p['libraryItemId'] as String: p,
      };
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
    var list = List<MegaBook>.from(books);

    // Apply filter
    if (filter != null && filter.isNotEmpty) {
      final dotIdx = filter.indexOf('.');
      if (dotIdx != -1) {
        final filterType = filter.substring(0, dotIdx);
        final encodedVal = filter.substring(dotIdx + 1);
        String targetVal = encodedVal;
        try {
          targetVal = utf8.decode(base64Decode(encodedVal));
        } catch (_) {
          try {
            targetVal = utf8.decode(base64Url.decode(base64Url.normalize(encodedVal)));
          } catch (_) {}
        }

        final lowTarget = targetVal.toLowerCase().trim();
        if (filterType == 'authors') {
          list = list.where((b) {
            return _splitNames(b.author)
                .any((a) => a.toLowerCase() == lowTarget);
          }).toList();
        } else if (filterType == 'narrators') {
          list = list.where((b) {
            return _splitNames(b.narrator ?? '')
                .any((n) => n.toLowerCase() == lowTarget);
          }).toList();
        } else if (filterType == 'series') {
          list = list.where((b) {
            final s = b.series?.toLowerCase().trim() ?? '';
            return s == lowTarget ||
                s.contains(lowTarget) ||
                lowTarget.contains(s);
          }).toList();
        }
      }
    }

    // Apply sorting
    if (sort == 'title' || sort == 'media.metadata.title') {
      list.sort((a, b) =>
          desc == 1 ? b.title.compareTo(a.title) : a.title.compareTo(b.title));
    } else {
      list.sort((a, b) => desc == 1
          ? b.addedAt.compareTo(a.addedAt)
          : a.addedAt.compareTo(b.addedAt));
    }

    if (collapseSeries) {
      final nonSeriesItems = <Map<String, dynamic>>[];
      final seriesGroups = <String, List<MegaBook>>{};
      final seriesDisplayNames = <String, String>{};

      for (final b in list) {
        if (b.series != null && b.series!.trim().isNotEmpty) {
          final norm = _normalizeSeriesName(b.series!).toLowerCase();
          seriesGroups.putIfAbsent(norm, () => []).add(b);
          seriesDisplayNames.putIfAbsent(norm, () => _normalizeSeriesName(b.series!));
        } else {
          nonSeriesItems.add(b.toAbsItem(libraryId == allLibrariesId ? b.folderHandle : libraryId));
        }
      }

      final collapsedList = <Map<String, dynamic>>[];
      for (final entry in seriesGroups.entries) {
        final sBooks = entry.value;
        final sName = seriesDisplayNames[entry.key] ?? entry.key;
        final sId = 'series_${base64Url.encode(utf8.encode(entry.key))}';
        final firstBook = sBooks.first;
        final coverPath = firstBook.coverUrl;

        collapsedList.add({
          'id': sId,
          'collapsedSeries': {
            'id': sId,
            'name': sName,
            'nameIgnorePrefix': sName,
            'numBooks': sBooks.length,
            'libraryItemIds': sBooks.map((b) => b.id).toList(),
            'seriesSequenceList': sBooks
                .map((b) => b.seriesPart ?? '')
                .where((s) => s.isNotEmpty)
                .join(', '),
          },
          'media': {
            'coverPath': coverPath,
            'metadata': {
              'title': sName,
              'authorName': firstBook.author,
            },
          },
          'addedAt': sBooks
              .map((b) => b.addedAt)
              .reduce((a, b) => a.isAfter(b) ? a : b)
              .toIso8601String(),
        });
      }

      final combined = [...nonSeriesItems, ...collapsedList];
      if (sort == 'title' || sort == 'media.metadata.title') {
        combined.sort((a, b) {
          final tA = (a['media']?['metadata']?['title'] as String? ?? '').toLowerCase();
          final tB = (b['media']?['metadata']?['title'] as String? ?? '').toLowerCase();
          return desc == 1 ? tB.compareTo(tA) : tA.compareTo(tB);
        });
      } else {
        combined.sort((a, b) {
          final dateA = DateTime.tryParse(a['addedAt']?.toString() ?? '') ?? DateTime(1970);
          final dateB = DateTime.tryParse(b['addedAt']?.toString() ?? '') ?? DateTime(1970);
          return desc == 1 ? dateB.compareTo(dateA) : dateA.compareTo(dateB);
        });
      }

      final total = combined.length;
      final start = (page * limit).clamp(0, total);
      final end = (start + limit).clamp(0, total);
      return {
        'results': combined.sublist(start, end),
        'total': total,
        'limit': limit,
        'page': page,
        'numPages': (total / limit).ceil(),
      };
    }

    final allProg = await getAllProgress() ?? const [];
    final progMap = {
      for (final p in allProg)
        if ((p['libraryItemId'] as String?)?.isNotEmpty == true)
          p['libraryItemId'] as String: p,
    };
    final absItems = list
        .map((b) => b.toAbsItem(libraryId == allLibrariesId ? b.folderHandle : libraryId))
        .toList();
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
      'numPages': (total / limit).ceil(),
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
  Future<Map<String, dynamic>?> getLibraryItem(String itemId) async {
    if (LocalLibraryService.isLocalItem(itemId)) {
      return LocalLibraryService.instance.getLocalItem(itemId);
    }
    final podShow = PodcastFeedService.instance.findShow(itemId);
    if (podShow != null) {
      return podShow.toAbsItem(PodcastFeedService.podcastLibraryId);
    }
    final (epShow, ep) = PodcastFeedService.instance.findEpisode(itemId);
    if (epShow != null && ep != null) {
      return {
        'id': itemId,
        'libraryId': PodcastFeedService.podcastLibraryId,
        'mediaType': 'podcast',
        'media': {
          'metadata': {
            'title': ep.title,
            'authorName': epShow.title,
            'coverPath': (ep.coverUrl?.isNotEmpty == true ? ep.coverUrl : epShow.coverUrl) ?? '',
          },
          'duration': ep.duration,
        },
      };
    }

    final b = await findBookById(itemId);
    if (b != null) return b.toAbsItem(b.folderHandle);
    return null;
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
      for (final show in PodcastFeedService.instance.shows) {
        if (show.episodes.isNotEmpty) {
          final showItem = show.toAbsItem(libraryId);
          showItem['recentEpisode'] = show.episodes.first.toAbsEpisode(show.id);
          newestEntities.add(showItem);
        }
      }
      final continueEntities = <Map<String, dynamic>>[];
      for (final show in PodcastFeedService.instance.shows) {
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

    final books = await _getOrLoadBooks(libraryId);
    if (books.isEmpty) return const [];

    final continueListening = <Map<String, dynamic>>[];
    final continueReading = <Map<String, dynamic>>[];
    final recentlyAdded = <Map<String, dynamic>>[];

    for (final book in books) {
      final item = book.toAbsItem(libraryId == allLibrariesId ? book.folderHandle : libraryId);
      final progress = await getItemProgress(book.id);
      if (progress != null) {
        final cur = (progress['currentTime'] as num?)?.toDouble() ?? 0.0;
        final ebProg = (progress['ebookProgress'] as num?)?.toDouble() ?? 0.0;
        final isFinished = progress['isFinished'] as bool? ?? false;
        final isHidden = progress['hideFromContinueListening'] == true;
        if (cur > 0 && !isFinished && !isHidden) {
          item['userMediaProgress'] = progress;
          continueListening.add(item);
        }
        if (ebProg > 0 && ebProg < 1.0 && !isFinished && !isHidden && book.ebookFile != null) {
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
        'label': 'Continue Listening',
        'type': 'continue-listening',
        'entities': continueListening,
      });
    }
    if (continueReading.isNotEmpty) {
      sections.add({
        'id': 'continue-reading',
        'label': 'Continue Reading',
        'type': 'continue-reading',
        'entities': continueReading,
      });
    }
    if (recentlyAdded.isNotEmpty) {
      sections.add({
        'id': 'recently-added',
        'label': 'Recently Added',
        'type': 'recently-added',
        'entities': recentlyAdded.take(10).toList(),
      });
    }
    return sections;
  }

  // ─── Playback Sessions & Progress ─────────────────────────────────

  @override
  String getCoverUrl(
    String itemId, {
    int? width = 400,
    int? updatedAt,
    String? coverSlot,
  }) {
    if (itemId.startsWith('http://') || itemId.startsWith('https://')) {
      return MegaStreamServer.instance.rewriteStreamUrl(itemId);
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
      if (book != null) {
        if (book.coverNodeHandle != null && book.coverNodeHandle!.isNotEmpty) {
          return MegaStreamServer.instance.getStreamUrl(book.coverNodeHandle!);
        } else if (book.tracks.isNotEmpty) {
          return MegaStreamServer.instance.getCoverUrl(book.tracks.first.handle);
        }
      }
      for (final b in books) {
        if (b.coverNodeHandle == itemId) {
          return MegaStreamServer.instance.getStreamUrl(itemId);
        }
        if (b.tracks.any((t) => t.handle == itemId)) {
          return MegaStreamServer.instance.getCoverUrl(itemId);
        }
      }
    }

    if (client.nodes.containsKey(itemId)) {
      final node = client.nodes[itemId]!;
      if (node.isCoverImage) {
        return MegaStreamServer.instance.getStreamUrl(itemId);
      }
      if (node.isAudio) {
        return MegaStreamServer.instance.getCoverUrl(itemId);
      }
    }

    if (itemId.startsWith('mega_book_')) {
      return 'http://127.0.0.1:${MegaStreamServer.instance.port}/items/$itemId/cover';
    }

    return '';
  }

  @override
  String buildTrackUrl(
    String contentUrl, {
    String? sessionId,
    int? trackIndex,
    int? playMethod,
  }) {
    if (contentUrl.startsWith('http://') || contentUrl.startsWith('https://')) {
      return MegaStreamServer.instance.rewriteStreamUrl(contentUrl);
    }
    return MegaStreamServer.instance.getStreamUrl(contentUrl);
  }

  @override
  String buildFileUrl(String itemId, String ino) {
    if (ino.startsWith('http://') || ino.startsWith('https://')) {
      return MegaStreamServer.instance.rewriteStreamUrl(ino);
    }
    return MegaStreamServer.instance.getStreamUrl(ino);
  }

  @override
  String buildDownloadFileUrl(String itemId, String ino) =>
      buildFileUrl(itemId, ino);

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
          'mediaMetadata': {
            'title': episode.title,
            'authorName': show.title,
          },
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

    final initialBook = await findBookById(itemId);
    if (initialBook != null) {
      var b = initialBook;
      if (b.chapters.isEmpty && b.tracks.length == 1) {
        try {
          final firstTrackUrl = MegaStreamServer.instance.getStreamUrl(b.tracks.first.handle);
          final meta = await GDriveMetadataParser.parseMetadata(fileUrl: firstTrackUrl)
              .timeout(const Duration(seconds: 4), onTimeout: () => null);
          if (meta != null) {
            final updatedTracks = List<MegaTrack>.from(b.tracks);
            if (meta.duration > 0) {
              updatedTracks[0] = updatedTracks[0].copyWith(duration: meta.duration);
            }
            b = b.copyWith(
              duration: meta.duration > 0 ? meta.duration : b.duration,
              chapters: meta.chapters.isNotEmpty ? meta.chapters : b.chapters,
              narrator: b.narrator ?? meta.narrator,
              title: (b.title == 'Unknown Title' || b.title.isEmpty)
                  ? (meta.title ?? b.title)
                  : b.title,
              author: (b.author == 'Unknown Author' || b.author.isEmpty)
                  ? (meta.author ?? b.author)
                  : b.author,
              description: b.description ?? meta.description,
              publishedYear: b.publishedYear ?? meta.publishedYear,
              publisher: b.publisher ?? meta.publisher,
              series: b.series ?? meta.series,
              seriesPart: b.seriesPart ?? meta.seriesPart,
              tracks: updatedTracks,
            );
            await _updateBookInCache(b);
          }
        } catch (e) {
          debugPrint('[MegaApiService] Metadata enrichment on play failed: $e');
        }
      }

      final activeBook = b;
      final progress = await getItemProgress(itemId);
      final currentTime = startOffset ??
          (progress?['currentTime'] as num?)?.toDouble() ??
          0.0;
      final itemMap = activeBook.toAbsItem(activeBook.folderHandle);
      final media = itemMap['media'] as Map<String, dynamic>;

      return {
        'id': 'session_$itemId',
        'libraryItemId': itemId,
        'mediaType': 'book',
        'mediaMetadata': media['metadata'],
        'audioTracks': media['audioFiles'],
        'chapters': media['chapters'],
        'duration': media['duration'],
        'currentTime': currentTime,
      };
    }
    return null;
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
    }

    if (timeListened > 0) {
      unawaited(_recordListeningTime(rawItemId, timeListened.toDouble(), duration));
    }
    return true;
  }

  Future<void> _recordListeningTime(String itemId, double seconds, double duration) async {
    if (seconds <= 0) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final dayKey =
          '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

      final curTotal = prefs.getDouble(_statsTotalKey) ?? 0.0;
      await prefs.setDouble(_statsTotalKey, curTotal + seconds);

      final daysRaw = prefs.getString(_statsDaysKey);
      final days = daysRaw != null
          ? (jsonDecode(daysRaw) as Map<String, dynamic>)
          : <String, dynamic>{};
      final curDay = (days[dayKey] as num?)?.toDouble() ?? 0.0;
      days[dayKey] = curDay + seconds;
      await prefs.setString(_statsDaysKey, jsonEncode(days));

      final itemsRaw = prefs.getString(_statsItemsKey);
      final items = itemsRaw != null
          ? (jsonDecode(itemsRaw) as Map<String, dynamic>)
          : <String, dynamic>{};
      final item = await getLibraryItem(itemId);
      final media = item?['media'] as Map<String, dynamic>?;
      final meta = media?['metadata'] as Map<String, dynamic>?;
      final title = meta?['title'] as String? ?? itemId;
      final author = meta?['authorName'] as String? ?? '';
      final coverPath = meta?['coverPath'] as String? ?? '';

      final curItem = items[itemId] as Map<String, dynamic>? ?? {};
      final curItemTime = (curItem['timeListening'] as num?)?.toDouble() ?? 0.0;
      items[itemId] = {
        'id': itemId,
        'timeListening': curItemTime + seconds,
        'mediaMetadata': {
          'title': title,
          'authorName': author,
          if (coverPath.isNotEmpty) 'coverPath': coverPath,
        },
      };
      await prefs.setString(_statsItemsKey, jsonEncode(items));

      final sessRaw = prefs.getString(_statsSessionsKey);
      final sessions = sessRaw != null
          ? (jsonDecode(sessRaw) as List<dynamic>).cast<Map<String, dynamic>>()
          : <Map<String, dynamic>>[];

      sessions.insert(0, {
        'id': 'sess_${now.millisecondsSinceEpoch}',
        'libraryItemId': itemId,
        'displayTitle': title,
        'displayAuthor': author,
        'timeListening': seconds,
        'startTime': now.millisecondsSinceEpoch / 1000.0,
        'currentTime': seconds,
        'duration': duration,
        'createdAt': now.millisecondsSinceEpoch,
        'updatedAt': now.millisecondsSinceEpoch,
        'mediaMetadata': meta ?? {'title': title, 'authorName': author},
      });
      if (sessions.length > 100) sessions.removeRange(100, sessions.length);
      await prefs.setString(_statsSessionsKey, jsonEncode(sessions));

      unawaited(FirebaseSyncService.instance.syncListeningStats(
        totalTime: curTotal + seconds,
        days: days,
        items: items,
      ));
      if (sessions.isNotEmpty) {
        unawaited(FirebaseSyncService.instance.syncListeningSession(sessions.first));
      }
    } catch (_) {}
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
    // Only podcasts fall back to Firebase; MEGA audiobooks stay isolated to MEGA drive
    final isPodcast = itemId.contains('ep_') || itemId.startsWith('show_');
    if (isPodcast) {
      final cloud = FirebaseSyncService.instance.getProgress(bookId: itemId);
      if (cloud != null && cloud.updatedAt.millisecondsSinceEpoch > localUpdate) {
        final data = {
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

    // Hybrid podcast sync saves to Firebase; MEGA audiobooks save exclusively to MEGA drive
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

    // Always record to MEGA drive sync
    MegaSyncService.instance.recordProgress(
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
      MegaSyncService.instance.recordProgress(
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
      MegaSyncService.instance.recordProgress(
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
  Future<bool> updateEpisodeProgress(
    String itemId,
    String episodeId, {
    required double currentTime,
    required double duration,
    bool? isFinished,
  }) async {
    await updateProgress(
      '${itemId}_$episodeId',
      currentTime: currentTime,
      duration: duration,
      isFinished: isFinished,
    );
    return updateProgress(
      '$itemId-$episodeId',
      currentTime: currentTime,
      duration: duration,
      isFinished: isFinished,
    );
  }

  @override
  Future<bool> zeroEpisodeProgress(
    String itemId,
    String episodeId, {
    required double duration,
  }) async {
    await updateProgress(
      '${itemId}_$episodeId',
      currentTime: 0.0,
      duration: duration,
      isFinished: false,
    );
    return updateProgress(
      '$itemId-$episodeId',
      currentTime: 0.0,
      duration: duration,
      isFinished: false,
    );
  }

  // ─── Stats & Sessions ─────────────────────────────────────────────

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
    final books = await _getOrLoadBooks(allLibrariesId);
    return DirectCloudFeatures.instance.computeAchievementsFromRawData(
      stats: stats,
      progressList: progressList,
      sessions: sessions,
      podcastShowsCount: PodcastFeedService.instance.shows.length,
      books: books.map((b) => (
            hasEbook: b.ebookFile != null,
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
  Future<List<dynamic>> getAllSessions({int limit = 25}) async {
    final paged = await getAllSessionsPaged(itemsPerPage: limit);
    return (paged?['sessions'] as List<dynamic>?) ?? const [];
  }

  @override
  Future<Map<String, dynamic>?> getAllSessionsPaged({
    int page = 0,
    int itemsPerPage = 25,
    String? userId,
    String sort = 'updatedAt',
    bool desc = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    final list = raw != null
        ? (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>()
        : <Map<String, dynamic>>[];

    final total = list.length;
    final start = (page * itemsPerPage).clamp(0, total);
    final end = (start + itemsPerPage).clamp(0, total);
    return {
      'sessions': list.sublist(start, end),
      'total': total,
      'numPages': (total / itemsPerPage).ceil(),
      'page': page,
    };
  }

  // ─── Destructive Maintenance / Danger Zone ────────────────────────

  static Future<void> resetAllProgressAndStats() async {
    final prefs = await SharedPreferences.getInstance();
    final allKeys = prefs.getKeys().toList();
    for (final k in allKeys) {
      if (k == PodcastFeedService.storageKey) continue;
      if (k.startsWith(_progressKeyPrefix) ||
          k.contains('progress_') ||
          k.contains('bookmark') ||
          k == _statsTotalKey ||
          k == _statsDaysKey ||
          k == _statsItemsKey ||
          k == _statsSessionsKey) {
        await prefs.remove(k);
      }
    }
    await PlayerSettings.resetStatsTimeSaved();
    await DirectCloudFeatures.instance.clearProgressAndStats();
    await MegaSyncService.instance.syncToCloud();
    await PodcastFeedService.instance.clearAllPodcastProgress();
    onLibraryBooksUpdated?.call();
  }

  static Future<void> removeAllLibrariesAndDb() async {
    final prefs = await SharedPreferences.getInstance();
    final allKeys = prefs.getKeys().toList();
    for (final k in allKeys) {
      if (k == _librariesPrefsKey || k.startsWith('mega_cached_books_')) {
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
    await MegaSyncService.instance.syncToCloud();
    onLibraryBooksUpdated?.call();
  }

  static Future<void> factoryReset() async {
    await MegaSyncService.instance.deleteCloudSyncFile();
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
    final ok = await removeBookLocally(itemId);
    return ok ? 200 : 404;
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
  Future<bool> deleteLibrary(String id) async {
    try {
      await removeLibraryFolder(id);
      return true;
    } catch (e) {
      debugPrint('[MegaAPI] deleteLibrary error: $e');
      return false;
    }
  }

  @override
  Future<bool> updateLibrary(String id, Map<String, dynamic> body) async {
    try {
      final libs = await loadSavedLibraries();
      final idx = libs.indexWhere((l) => l['id'] == id);
      if (idx == -1) return false;
      final lib = Map<String, dynamic>.from(libs[idx]);
      if (body.containsKey('name')) lib['name'] = body['name'];
      if (body.containsKey('icon')) lib['icon'] = body['icon'];
      libs[idx] = lib;
      await saveLibraries(libs);
      return true;
    } catch (e) {
      debugPrint('[MegaAPI] updateLibrary error: $e');
      return false;
    }
  }

  @override
  Future<Map<String, dynamic>?> getLibraryStats(String libraryId) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.loadSubscribedShows();
      final shows = PodcastFeedService.instance.shows;
      int totalEpisodes = 0;
      double totalDur = 0.0;
      int totalBytes = 0;
      for (final s in shows) {
        totalEpisodes += s.episodes.length;
        for (final ep in s.episodes) {
          totalDur += ep.duration;
          totalBytes += (ep.enclosureLength > 0 ? ep.enclosureLength : 0);
        }
      }
      return {
        'totalItems': shows.length,
        'totalSize': totalBytes,
        'totalDuration': totalDur,
        'numAudioFiles': totalEpisodes,
      };
    }
    final books = await _getOrLoadBooks(libraryId);
    int totalBytes = 0;
    double totalDur = 0.0;
    for (final b in books) {
      totalDur += b.duration;
      for (final t in b.tracks) {
        totalBytes += (t.size > 0 ? t.size : 0);
      }
    }
    return {
      'totalItems': books.length,
      'totalSize': totalBytes,
      'totalDuration': totalDur,
      'numAudioFiles': books.fold<int>(0, (s, b) => s + b.tracks.length),
    };
  }

  @override
  Future<int> getIssueItemCount(String libraryId) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return 0;
    final books = await _getOrLoadBooks(libraryId);
    return books.where((b) => b.duration <= 0 || b.tracks.isEmpty).length;
  }

  @override
  Future<Map<String, dynamic>?> getMe() async => {
        'id': 'mega_user',
        'username': client.userEmail ?? 'MEGA Cloud User',
        'email': client.userEmail ?? '',
        'type': 'root',
        'permissions': {
          'download': true,
          'update': true,
          'delete': true,
          'upload': false,
          'accessAllLibraries': true,
          'accessAllTags': true,
        },
        'librariesAccessible': const [],
        'itemTagsSelected': const [],
      };

  void _enrichBooksInBackground(String libraryId, List<MegaBook> books) {
    unawaited(() async {
      try {
        final toEnrich = <int>[];
        for (var i = 0; i < books.length; i++) {
          final b = books[i];
          if (b.duration <= 0 || b.chapters.isEmpty || b.author == 'Unknown Author' || b.author.isEmpty) {
            toEnrich.add(i);
          }
        }
        if (toEnrich.isEmpty) {
          GDriveApiService.enrichmentNotifier.value = EnrichmentProgress.idle;
          return;
        }

        GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
          isEnriching: true,
          stage: 'audio',
          done: 0,
          total: toEnrich.length,
          libraryId: libraryId,
        );

        for (var i = 0; i < toEnrich.length; i++) {
          final idx = toEnrich[i];
          final b = books[idx];
          if (b.tracks.isNotEmpty && (b.duration <= 0 || b.chapters.isEmpty)) {
            try {
              final trackUrl = MegaStreamServer.instance.getStreamUrl(b.tracks.first.handle);
              final meta = await GDriveMetadataParser.parseMetadata(fileUrl: trackUrl)
                  .timeout(const Duration(seconds: 4), onTimeout: () => null);
              if (meta != null) {
                var updated = b;
                if (meta.duration > 0) {
                  final updatedTracks = List<MegaTrack>.from(b.tracks);
                  updatedTracks[0] = updatedTracks[0].copyWith(duration: meta.duration);
                  final newDur = b.tracks.length == 1 ? meta.duration : b.duration;
                  updated = updated.copyWith(duration: newDur, tracks: updatedTracks);
                }
                if (meta.chapters.isNotEmpty) {
                  updated = updated.copyWith(chapters: meta.chapters);
                }
                if (meta.title != null && meta.title!.isNotEmpty && b.title.startsWith('Unknown')) {
                  updated = updated.copyWith(title: meta.title!);
                }
                if (meta.author != null && meta.author!.isNotEmpty && b.author == 'Unknown Author') {
                  updated = updated.copyWith(author: meta.author!);
                }
                if (meta.narrator != null && b.narrator == null) {
                  updated = updated.copyWith(narrator: meta.narrator);
                }
                if (meta.series != null && b.series == null) {
                  updated = updated.copyWith(series: meta.series, seriesPart: meta.seriesPart);
                }
                books[idx] = updated;
                BookSearchIndex().patchItem(updated.toAbsItem(libraryId));
              }
            } catch (_) {}
          }

          GDriveApiService.enrichmentNotifier.value = EnrichmentProgress(
            isEnriching: true,
            stage: 'audio',
            done: i + 1,
            total: toEnrich.length,
            libraryId: libraryId,
          );
        }

        // Save updated cache
        final prefs = await SharedPreferences.getInstance();
        final jsonList = books.map((b) => b.toJson()).toList();
        await prefs.setString('mega_cached_books_$libraryId', jsonEncode(jsonList));
        onLibraryBooksUpdated?.call();
      } catch (e) {
        debugPrint('[MegaApiService] Background enrichment error: $e');
      } finally {
        GDriveApiService.enrichmentNotifier.value = EnrichmentProgress.idle;
      }
    }());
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
    final authors = authorMap.entries.map((e) {
      return {
        'id': 'author_${base64Url.encode(utf8.encode(e.key))}',
        'name': e.key,
        'numBooks': e.value,
      };
    }).toList();
    authors.sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
    return authors;
  }

  @override
  Future<Map<String, dynamic>?> getLibraryAuthorsPage(
    String libraryId, {
    int page = 0,
    int limit = 100,
    String sort = 'name',
    int desc = 0,
  }) async {
    final authors = await getLibraryAuthors(libraryId);
    if (sort == 'numBooks') {
      authors.sort((a, b) => desc == 1
          ? (b['numBooks'] as int).compareTo(a['numBooks'] as int)
          : (a['numBooks'] as int).compareTo(b['numBooks'] as int));
    } else {
      authors.sort((a, b) => desc == 1
          ? (b['name'] as String).compareTo(a['name'] as String)
          : (a['name'] as String).compareTo(b['name'] as String));
    }
    final total = authors.length;
    final start = (page * limit).clamp(0, total);
    final end = (start + limit).clamp(0, total);
    return {
      'results': authors.sublist(start, end),
      'total': total,
      'limit': limit,
      'page': page,
    };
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
    String targetAuthor = authorId;
    if (targetAuthor.startsWith('author_')) {
      targetAuthor = targetAuthor.substring('author_'.length);
      try {
        final decoded =
            utf8.decode(base64Url.decode(base64Url.normalize(targetAuthor)));
        if (decoded.isNotEmpty) {
          targetAuthor = decoded;
        }
      } catch (_) {}
    }

    final allBooks = <MegaBook>[];
    if (libraryId != null && libraryId.isNotEmpty) {
      final books = await _getOrLoadBooks(libraryId);
      allBooks.addAll(books);
    }
    if (allBooks.isEmpty) {
      for (final books in _cachedBooksByLibrary.values) {
        allBooks.addAll(books);
      }
    }

    final lowTarget = targetAuthor.trim().toLowerCase();
    final matching = allBooks.where((b) {
      return _splitNames(b.author).any(
        (a) => a.trim().toLowerCase() == lowTarget,
      );
    }).toList();

    if (matching.isEmpty) {
      matching.addAll(allBooks.where((b) {
        final lowAuthor = b.author.toLowerCase();
        return lowAuthor.contains(lowTarget) || lowTarget.contains(lowAuthor);
      }));
    }

    final effLibId = (libraryId != null && libraryId.isNotEmpty)
        ? libraryId
        : (matching.isNotEmpty ? matching.first.folderHandle : '');
    final items = matching.map((b) => b.toAbsItem(effLibId)).toList();

    final seriesMap = <String, List<Map<String, dynamic>>>{};
    for (final b in matching) {
      if (b.series != null && b.series!.trim().isNotEmpty) {
        final sName = _normalizeSeriesName(b.series!);
        seriesMap.putIfAbsent(sName, () => []).add(b.toAbsItem(effLibId));
      }
    }
    final seriesGroups = seriesMap.entries.map((e) => {
          'id': 'series_${base64Url.encode(utf8.encode(e.key))}',
          'name': e.key,
          'items': e.value,
        }).toList();

    return {
      'id': authorId,
      'name': targetAuthor,
      'description': '',
      'libraryItems': items,
      'series': seriesGroups,
    };
  }

  @override
  Future<List<String>> getLibraryNarrators(String libraryId) async {
    final books = await _getOrLoadBooks(libraryId);
    final narrators = <String>{};
    for (final b in books) {
      for (final n in _splitNames(b.narrator ?? '')) {
        narrators.add(n);
      }
    }
    return narrators.toList()..sort();
  }

  @override
  Future<Map<String, int>> getLibraryNarratorCounts(String libraryId) async {
    final books = await _getOrLoadBooks(libraryId);
    final counts = <String, int>{};
    for (final b in books) {
      for (final n in _splitNames(b.narrator ?? '')) {
        counts[n] = (counts[n] ?? 0) + 1;
      }
    }
    return counts;
  }

  @override
  Future<List<dynamic>> getBooksByNarrator(
    String libraryId,
    String narratorName, {
    int limit = 50,
  }) async {
    final books = await _getOrLoadBooks(libraryId);
    final matching = books.where((b) {
      return _splitNames(b.narrator ?? '').any(
        (n) => n.toLowerCase() == narratorName.toLowerCase(),
      );
    }).toList();
    return matching.take(limit).map((b) => b.toAbsItem(libraryId)).toList();
  }

  @override
  Future<Map<String, dynamic>?> getLibrarySeries(
    String libraryId, {
    int page = 0,
    int limit = 10,
    String sort = 'name',
    int desc = 0,
    String? filter,
  }) async {
    final books = await _getOrLoadBooks(libraryId);
    final seriesMap = <String, List<MegaBook>>{};
    final displayNames = <String, String>{};
    for (final b in books) {
      if (b.series != null && b.series!.trim().isNotEmpty) {
        final norm = _normalizeSeriesName(b.series!).toLowerCase();
        seriesMap.putIfAbsent(norm, () => []).add(b);
        displayNames.putIfAbsent(norm, () => _normalizeSeriesName(b.series!));
      }
    }

    final seriesList = seriesMap.entries.map((e) {
      final name = displayNames[e.key] ?? e.key;
      final sId = 'series_${base64Url.encode(utf8.encode(e.key))}';
      return {
        'id': sId,
        'name': name,
        'books': e.value.map((b) => b.toAbsItem(libraryId)).toList(),
        'numBooks': e.value.length,
      };
    }).toList();

    seriesList.sort((a, b) => desc == 1
        ? (b['name'] as String).compareTo(a['name'] as String)
        : (a['name'] as String).compareTo(b['name'] as String));

    final total = seriesList.length;
    final start = (page * limit).clamp(0, total);
    final end = (start + limit).clamp(0, total);
    return {
      'results': seriesList.sublist(start, end),
      'total': total,
      'limit': limit,
      'page': page,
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
        while (padded.length % 4 != 0) {
          padded += '=';
        }
        targetName = utf8.decode(base64Url.decode(padded));
      } catch (_) {
        targetName = raw;
      }
    }
    final targetNorm = _normalizeSeriesName(targetName).toLowerCase();
    final allBooks = <MegaBook>[];
    if (libraryId != null && libraryId.isNotEmpty) {
      final books = await _getOrLoadBooks(libraryId);
      allBooks.addAll(books);
    }
    for (final entry in _cachedBooksByLibrary.entries) {
      if (entry.key != libraryId) {
        for (final b in entry.value) {
          if (!allBooks.any((existing) => existing.id == b.id)) {
            allBooks.add(b);
          }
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

    final effLibId =
        libraryId ?? (matched.isNotEmpty ? matched.first.folderHandle : '');
    final items = matched.map((b) => b.toAbsItem(effLibId)).toList();
    final totalDuration =
        matched.fold<double>(0.0, (sum, b) => sum + b.duration);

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
  Future<Map<String, dynamic>?> getSeriesInfo(
    String seriesId, {
    List<String> libraryIds = const [],
  }) async {
    String targetName = seriesId;
    if (targetName.startsWith('series_')) {
      targetName = targetName.substring('series_'.length);
      try {
        targetName = utf8.decode(base64Url.decode(targetName));
      } catch (_) {}
    }
    return {
      'id': seriesId,
      'name': targetName,
    };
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
    final books = await _getOrLoadBooks(libraryId);
    final q = query.toLowerCase().trim();
    if (q.isEmpty) {
      return {'book': [], 'series': [], 'authors': []};
    }

    final bookMatches = <Map<String, dynamic>>[];
    final authorMap = <String, List<MegaBook>>{};
    final seriesMap = <String, List<MegaBook>>{};
    final seriesDisplayNames = <String, String>{};

    for (final b in books) {
      final titleMatch = b.title.toLowerCase().contains(q);
      final authorMatch = b.author.toLowerCase().contains(q);
      final narratorMatch = (b.narrator ?? '').toLowerCase().contains(q);
      final seriesMatch = (b.series ?? '').toLowerCase().contains(q);

      if (titleMatch || authorMatch || narratorMatch || seriesMatch) {
        bookMatches.add({
          'libraryItem': b.toAbsItem(libraryId),
          'matchKey': titleMatch
              ? 'title'
              : authorMatch
                  ? 'author'
                  : narratorMatch
                      ? 'narrator'
                      : 'series',
          'matchText': titleMatch
              ? b.title
              : authorMatch
                  ? b.author
                  : narratorMatch
                      ? b.narrator
                      : b.series,
        });
      }

      // Collect authors matching query
      for (final a in _splitNames(b.author)) {
        if (a.toLowerCase().contains(q)) {
          authorMap.putIfAbsent(a, () => []).add(b);
        }
      }

      // Collect series matching query
      if (b.series != null && b.series!.trim().isNotEmpty) {
        final norm = _normalizeSeriesName(b.series!).toLowerCase();
        if (norm.contains(q) || b.series!.toLowerCase().contains(q)) {
          seriesMap.putIfAbsent(norm, () => []).add(b);
          seriesDisplayNames.putIfAbsent(norm, () => _normalizeSeriesName(b.series!));
        }
      }
    }

    final authorResults = authorMap.entries.take(limit).map((e) {
      final aId = 'author_${base64Url.encode(utf8.encode(e.key))}';
      return {
        'author': {
          'id': aId,
          'name': e.key,
          'numBooks': e.value.length,
        },
      };
    }).toList();

    final seriesResults = seriesMap.entries.take(limit).map((e) {
      final sName = seriesDisplayNames[e.key] ?? e.key;
      final sId = 'series_${base64Url.encode(utf8.encode(e.key))}';
      return {
        'series': {
          'id': sId,
          'name': sName,
          'numBooks': e.value.length,
        },
        'books': e.value.map((b) => b.toAbsItem(libraryId)).toList(),
      };
    }).toList();

    return {
      'book': bookMatches.take(limit).toList(),
      'series': seriesResults,
      'authors': authorResults,
    };
  }

  @override
  Future<List<Map<String, dynamic>>> getLibraryItemsBatch(
      List<String> ids) async {
    final result = <Map<String, dynamic>>[];
    for (final id in ids) {
      final item = await getLibraryItem(id);
      if (item != null) result.add(item);
    }
    return result;
  }

  @override
  Future<List<Map<String, dynamic>>> searchBooks({
    required String title,
    String? author,
    String provider = 'audible',
  }) async {
    return GDriveApiService.searchCatalogBooks(
      title: title,
      author: author,
      provider: provider,
    );
  }

  @override
  Future<List<dynamic>> searchPodcasts(String query) async {
    final results = await PodcastFeedService.instance.searchApplePodcasts(query);
    return results.map((r) => {
      'id': r.collectionId.toString(),
      'title': r.title,
      'trackName': r.title,
      'collectionName': r.title,
      'artistName': r.author,
      'author': r.author,
      'feedUrl': r.feedUrl,
      'cover': r.coverUrl,
      'imageUrl': r.coverUrl,
      'artworkUrl600': r.coverUrl,
      'artworkUrl100': r.coverUrl,
      'trackCount': r.trackCount,
      'genres': r.genres,
      'description': '',
      'releaseDate': '',
    }).toList();
  }

  @override
  Future<Map<String, dynamic>?> createPodcast({
    required String libraryId,
    required String folderId,
    required String feedUrl,
    required Map<String, dynamic> podcastData,
    bool autoDownloadEpisodes = false,
    String? autoDownloadSchedule,
  }) async {
    try {
      final show = await PodcastFeedService.instance.fetchAndParseRss(
        feedUrl,
        defaultTitle: podcastData['title'] as String? ?? podcastData['collectionName'] as String?,
        defaultAuthor: podcastData['artistName'] as String? ?? podcastData['author'] as String?,
        defaultCover: podcastData['cover'] as String? ?? podcastData['imageUrl'] as String? ?? podcastData['artworkUrl600'] as String?,
      );
      if (show == null) return null;
      await PodcastFeedService.instance.subscribe(show);
      if (autoDownloadEpisodes || autoDownloadSchedule != null) {
        await updatePodcastMedia(show.id, {
          'autoDownloadEpisodes': autoDownloadEpisodes,
          if (autoDownloadSchedule != null) 'autoDownloadSchedule': autoDownloadSchedule,
        });
      }
      return show.toAbsItem(libraryId);
    } catch (e) {
      debugPrint('[MegaAPI] createPodcast error: $e');
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>?> getPodcastFeed(String rssFeedUrl) async {
    try {
      final show = await PodcastFeedService.instance.fetchAndParseRss(rssFeedUrl);
      if (show == null) return null;
      final absItem = show.toAbsItem(PodcastFeedService.podcastLibraryId);
      final media = absItem['media'] as Map<String, dynamic>? ?? {};
      return {
        'podcast': {
          'metadata': media['metadata'],
          'cover': show.coverUrl,
          'imageUrl': show.coverUrl,
          'episodes': media['episodes'],
        },
      };
    } catch (e) {
      debugPrint('[MegaAPI] getPodcastFeed error: $e');
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>?> getEpisodeDownloads(String libraryId) async {
    final ds = DownloadService();
    final active = ds.activeDownloads;
    final queue = ds.queuedDownloads;

    Map<String, dynamic>? currentDownload;
    if (active.isNotEmpty) {
      final a = active.first;
      String libItemId = a.itemId;
      String epId = '';
      final dashIdx = a.itemId.indexOf('-');
      if (dashIdx > 0) {
        libItemId = a.itemId.substring(0, dashIdx);
        epId = a.itemId.substring(dashIdx + 1);
      }
      currentDownload = {
        'id': a.itemId,
        'libraryItemId': libItemId,
        'episodeId': epId,
        'episodeDisplayTitle': a.title ?? '',
      };
    }

    final queueList = <Map<String, dynamic>>[];
    final remainingActive = active.skip(1);
    for (final q in [...remainingActive, ...queue]) {
      String libItemId = q.itemId;
      String epId = '';
      final dashIdx = q.itemId.indexOf('-');
      if (dashIdx > 0) {
        libItemId = q.itemId.substring(0, dashIdx);
        epId = q.itemId.substring(dashIdx + 1);
      }
      queueList.add({
        'id': q.itemId,
        'libraryItemId': libItemId,
        'episodeId': epId,
        'episodeDisplayTitle': q.title ?? '',
      });
    }

    return {
      'currentDownload': currentDownload,
      'queue': queueList,
    };
  }

  @override
  Future<bool> downloadPodcastEpisodes(
    String libraryItemId,
    List<Map<String, dynamic>> episodes,
  ) async {
    final show = PodcastFeedService.instance.findShow(libraryItemId);
    final ds = DownloadService();
    bool anyStarted = false;

    for (final ep in episodes) {
      final epId = ep['id'] as String? ?? '';
      final feedEp = show?.episodes.where((e) => e.id == epId).firstOrNull;
      final title = ep['title'] as String? ?? feedEp?.title ?? 'Episode';
      final author = show?.title ?? ep['author'] as String? ?? '';
      final coverUrl = feedEp?.coverUrl ?? show?.coverUrl ?? getCoverUrl(libraryItemId);
      final fullItemId = '$libraryItemId-$epId';

      final err = await ds.downloadItem(
        api: this,
        itemId: fullItemId,
        title: title,
        author: author,
        coverUrl: coverUrl,
        episodeId: epId,
        libraryId: PodcastFeedService.podcastLibraryId,
      );
      if (err == null) {
        anyStarted = true;
      }
    }
    return anyStarted || episodes.isEmpty;
  }

  @override
  Future<int> deletePodcastEpisode(String podcastId, String episodeId, {bool hard = false}) async {
    final fullItemId = episodeId.startsWith('$podcastId-') ? episodeId : '$podcastId-$episodeId';
    await DownloadService().deleteDownload(fullItemId, byUser: true);
    return 200;
  }

  @override
  Future<bool> updatePodcastMedia(String itemId, Map<String, dynamic> mediaUpdates) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'podcast_media_settings_$itemId';
      final existingRaw = prefs.getString(key);
      Map<String, dynamic> current = {};
      if (existingRaw != null) {
        try {
          current = jsonDecode(existingRaw) as Map<String, dynamic>;
        } catch (_) {}
      }
      current.addAll(mediaUpdates);
      await prefs.setString(key, jsonEncode(current));
      return true;
    } catch (e) {
      debugPrint('[MegaAPI] updatePodcastMedia error: $e');
      return false;
    }
  }

  @override
  Future<List<dynamic>?> checkNewPodcastEpisodes(String podcastId, {int? limit}) async {
    final show = PodcastFeedService.instance.findShow(podcastId);
    if (show != null) {
      final refreshed = await PodcastFeedService.instance.fetchAndParseRss(show.feedUrl);
      if (refreshed != null) {
        final oldIds = show.episodes.map((e) => e.id).toSet();
        var newEpisodes = refreshed.episodes.where((e) => !oldIds.contains(e.id)).toList();
        if (limit != null && limit > 0 && newEpisodes.length > limit) {
          newEpisodes = newEpisodes.take(limit).toList();
        }
        await PodcastFeedService.instance.subscribe(refreshed);
        final absEps = newEpisodes.map((e) => e.toAbsEpisode(podcastId)).toList();
        final prefs = await SharedPreferences.getInstance();
        final settingsRaw = prefs.getString('podcast_media_settings_$podcastId');
        bool autoDownload = false;
        if (settingsRaw != null) {
          try {
            final s = jsonDecode(settingsRaw) as Map<String, dynamic>;
            autoDownload = s['autoDownloadEpisodes'] == true;
          } catch (_) {}
        }
        if (autoDownload || limit != null) {
          unawaited(downloadPodcastEpisodes(podcastId, absEps));
        }
        return absEps;
      }
    }
    return const [];
  }

  @override
  Future<bool> checkNewEpisodes(String libraryId) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      await PodcastFeedService.instance.refreshAllShows();
      return true;
    }
    return false;
  }

  @override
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
    final current = await findBookById(itemId);
    if (current == null) return false;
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
    final updated = current.copyWith(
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
    await _updateBookInCache(updated);
    return true;
  }

  @override
  Future<Map<String, dynamic>?> matchLibraryItem(
    String itemId, {
    String? title,
    String? author,
    String? provider,
    bool? overrideCover,
    bool? overrideDetails,
  }) async {
    try {
      if (PodcastFeedService.instance.isSubscribed(itemId)) {
        final show = PodcastFeedService.instance.findShow(itemId);
        if (show != null) {
          final updated = show.copyWith(
            title: title ?? show.title,
            author: author ?? show.author,
          );
          await PodcastFeedService.instance.subscribe(updated);
          return {
            'updated': true,
            'item': updated.toAbsItem(PodcastFeedService.podcastLibraryId),
          };
        }
      }
      return null;
    } catch (e) {
      debugPrint('[MegaAPI] matchLibraryItem error: $e');
      return null;
    }
  }
}
