import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';
import '../models/podcast_models.dart';
import 'firebase_sync_service.dart';
import 'mega/mega_client.dart';
import 'mega/mega_sync_service.dart';
import 'onedrive/onedrive_client.dart';
import 'onedrive/onedrive_sync_service.dart';

/// Service managing standalone Web RSS Podcast subscriptions, searching,
/// parsing, and recent episode aggregation.
class PodcastFeedService {
  static final PodcastFeedService instance = PodcastFeedService._();
  PodcastFeedService._();

  static const String storageKey = 'direct_podcast_shows';
  static const String _storageKey = storageKey;
  static const String podcastLibraryId = 'podcast_lib_web';

  final List<PodcastFeedShow> _shows = [];
  bool _loaded = false;
  String? _lastFirebaseSyncedEmail;

  /// Show id -> locally cached, resized cover file path.
  final Map<String, String> _cachedCoverPaths = {};
  final Set<String> _coverFetchesInFlight = {};

  List<PodcastFeedShow> get shows => List.unmodifiable(_shows);
  bool get hasSubscriptions => _shows.isNotEmpty;

  VoidCallback? onPodcastsUpdated;

  /// Loads subscribed shows from SharedPreferences or Cloud on startup.
  Future<List<PodcastFeedShow>> loadSubscribedShows() async {
    final fbUid = FirebaseSyncService.instance.currentUid;
    final needsFirebaseMerge = FirebaseSyncService.instance.isReady &&
        fbUid != null &&
        fbUid.isNotEmpty &&
        _lastFirebaseSyncedEmail != fbUid;

    if (_loaded && _shows.isNotEmpty && !needsFirebaseMerge) return _shows;

    try {
      if (!_loaded || _shows.isEmpty) {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_storageKey);
        if (raw != null) {
          final List<dynamic> list = jsonDecode(raw);
          _shows
            ..clear()
            ..addAll(
              list.map((j) => PodcastFeedShow.fromJson(Map<String, dynamic>.from(j as Map))),
            );
          _loaded = true;
        }
      }

      // Always merge Firebase podcast subscriptions for the active Google user
      if (FirebaseSyncService.instance.isReady &&
          fbUid != null &&
          fbUid.isNotEmpty &&
          _lastFirebaseSyncedEmail != fbUid) {
        await mergeFromFirebaseCloud();
      }

      // Fallback: restore from MEGA or OneDrive if local is still empty
      if (_shows.isEmpty) {
        if (MegaClient.instance.isLoggedIn) {
          await MegaSyncService.instance.syncFromCloud();
        }
        if (_shows.isEmpty && OneDriveClient.instance.isLoggedIn) {
          await OneDriveSyncService.instance.syncFromCloud();
        }
      }
    } catch (e) {
      debugPrint('[PodcastFeed] Error loading subscribed shows: $e');
    }
    _loaded = true;

    // Run migration & repair for 36-char UUIDs, mojibake, and legacy preferences
    await _migrateAndRepairShows();
    await _cleanLegacyPrefs();

    await _syncCoverCacheWithShows();

    return _shows;
  }

  /// Reconciles the on-disk cover cache with the current subscription list:
  /// records paths for files that already exist and kicks off a background
  /// download for any show whose cover is not cached yet.
  Future<void> _syncCoverCacheWithShows() async {
    try {
      final coversDir = await _coversDirectory();
      for (final show in _shows) {
        if (show.id.isEmpty) continue;
        final file = File('${coversDir.path}/${show.id}.jpg');
        if (await file.exists() && await file.length() > 0) {
          _cachedCoverPaths[show.id] = file.path;
        } else {
          unawaited(cacheShowCover(show.id, show.coverUrl));
        }
      }
    } catch (e) {
      debugPrint('[PodcastFeed] Cover cache sync error: $e');
    }
  }

  /// Merges podcast subscriptions from Firebase Firestore for the active user
  /// without overwriting shows already restored from other cloud backends.
  Future<void> mergeFromFirebaseCloud({bool force = false}) async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null || uid.isEmpty) return;
    if (!force && _lastFirebaseSyncedEmail == uid) return;

    _lastFirebaseSyncedEmail = uid;
    final cloudShows = await _restoreFromCloud();
    if (cloudShows.isEmpty) return;

    final existingIds = _shows.map((s) => s.id).toSet();
    final existingUrls = _shows.map((s) => s.feedUrl.trim().toLowerCase()).toSet();
    bool anyAdded = false;
    for (final s in cloudShows) {
      final normUrl = s.feedUrl.trim().toLowerCase();
      if (!existingIds.contains(s.id) && !existingUrls.contains(normUrl)) {
        _shows.add(s);
        existingIds.add(s.id);
        existingUrls.add(normUrl);
        anyAdded = true;
      }
    }
    if (anyAdded) {
      await _saveLocally();
      _loaded = true;
      await _syncCoverCacheWithShows();
      onPodcastsUpdated?.call();
    }
  }

  /// Searches online podcasts via Apple Podcasts / iTunes Search API.
  Future<List<PodcastSearchResult>> searchApplePodcasts(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];

    try {
      final uri = Uri.parse(
        'https://itunes.apple.com/search?media=podcast&term=${Uri.encodeComponent(q)}&limit=30',
      );
      final res = await http.get(uri, headers: {
        'User-Agent': 'MyAbsorb/1.0 (Android; Mobile)',
      }).timeout(const Duration(seconds: 10));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final results = data['results'] as List<dynamic>? ?? [];
        return results
            .whereType<Map<String, dynamic>>()
            .map((j) => PodcastSearchResult.fromJson(j))
            .where((p) => p.feedUrl.isNotEmpty)
            .toList();
      }
    } catch (e) {
      debugPrint('[PodcastFeed] iTunes search error for "$query": $e');
    }
    return const [];
  }

  /// Fetches an RSS feed URL, parses the XML, and returns a fully-hydrated [PodcastFeedShow].
  Future<PodcastFeedShow?> fetchAndParseRss(
    String feedUrl, {
    String? defaultTitle,
    String? defaultAuthor,
    String? defaultCover,
  }) async {
    final cleanUrl = feedUrl.trim();
    if (cleanUrl.isEmpty) return null;

    try {
      final res = await http.get(
        Uri.parse(cleanUrl),
        headers: {
          'User-Agent': 'MyAbsorb/1.0 (Android; Mobile; Podcast)',
          'Accept': 'application/rss+xml, application/xml, text/xml; q=0.9, */*; q=0.8',
        },
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode != 200) {
        debugPrint('[PodcastFeed] RSS fetch failed with status ${res.statusCode}');
        return null;
      }

      String xmlString;
      try {
        xmlString = utf8.decode(res.bodyBytes);
      } catch (_) {
        try {
          xmlString = res.body;
        } catch (_) {
          xmlString = latin1.decode(res.bodyBytes);
        }
      }

      final doc = XmlDocument.parse(xmlString);
      final channel = doc.findAllElements('channel').firstOrNull;
      if (channel == null) return null;

      final title = _cleanText(
        channel.findElements('title').firstOrNull?.innerText ?? defaultTitle ?? 'Untitled Podcast',
      );
      final author = _cleanText(
        channel.findElements('itunes:author').firstOrNull?.innerText ??
            channel.findElements('author').firstOrNull?.innerText ??
            defaultAuthor ??
            'Unknown Author',
      );
      final description = _cleanText(
        channel.findElements('description').firstOrNull?.innerText ??
            channel.findElements('itunes:summary').firstOrNull?.innerText ??
            '',
      );

      // Artwork extraction
      var coverUrl = defaultCover ?? '';
      final itunesImage = channel.findElements('itunes:image').firstOrNull?.getAttribute('href');
      if (itunesImage != null && itunesImage.isNotEmpty) {
        coverUrl = itunesImage;
      } else {
        final imageTag = channel.findElements('image').firstOrNull;
        final urlTag = imageTag?.findElements('url').firstOrNull?.innerText;
        if (urlTag != null && urlTag.isNotEmpty) {
          coverUrl = urlTag;
        }
      }

      final link = channel.findElements('link').firstOrNull?.innerText;
      final genres = channel
          .findElements('itunes:category')
          .map((c) => c.getAttribute('text') ?? '')
          .where((t) => t.isNotEmpty)
          .toList();

      final showId = deterministicShowUuid(cleanUrl);

      // Parse episode items
      final episodes = <PodcastFeedEpisode>[];
      final items = channel.findElements('item');
      for (final item in items) {
        final ep = _parseEpisode(item, showId, fallbackCover: coverUrl);
        if (ep != null) episodes.add(ep);
      }

      // Sort episodes newest first
      episodes.sort((a, b) => b.pubDate.compareTo(a.pubDate));

      return PodcastFeedShow(
        id: showId,
        title: title,
        author: author,
        description: description,
        coverUrl: coverUrl,
        feedUrl: cleanUrl,
        link: link,
        genres: genres,
        subscribedAt: DateTime.now(),
        episodes: episodes,
      );
    } catch (e, st) {
      debugPrint('[PodcastFeed] Error parsing RSS feed "$cleanUrl": $e\n$st');
      return null;
    }
  }

  /// Parses a single <item> into a [PodcastFeedEpisode].
  PodcastFeedEpisode? _parseEpisode(
    XmlElement item,
    String showId, {
    String? fallbackCover,
  }) {
    final title = _cleanText(item.findElements('title').firstOrNull?.innerText ?? 'Untitled Episode');

    // Enclosure audio
    final enclosure = item.findElements('enclosure').firstOrNull;
    final enclosureUrl = enclosure?.getAttribute('url')?.trim();
    if (enclosureUrl == null || enclosureUrl.isEmpty) {
      return null; // Skip non-audio items
    }
    final enclosureLength = int.tryParse(enclosure?.getAttribute('length') ?? '') ?? 0;
    final enclosureType = enclosure?.getAttribute('type') ?? 'audio/mpeg';

    final guid = item.findElements('guid').firstOrNull?.innerText.trim();
    final epId = 'ep_${(guid != null && guid.isNotEmpty ? guid : enclosureUrl).hashCode.abs()}';

    final description = _cleanText(
      item.findElements('description').firstOrNull?.innerText ??
          item.findElements('itunes:summary').firstOrNull?.innerText ??
          item.findElements('content:encoded').firstOrNull?.innerText ??
          '',
    );

    // Duration parsing
    final durRaw = item.findElements('itunes:duration').firstOrNull?.innerText.trim();
    final duration = _parseDuration(durRaw);

    // PubDate parsing
    final pubRaw = item.findElements('pubDate').firstOrNull?.innerText.trim();
    final pubDate = _parsePubDate(pubRaw);

    // Artwork
    final itunesImage = item.findElements('itunes:image').firstOrNull?.getAttribute('href');
    final coverUrl = itunesImage ?? fallbackCover;

    final season = int.tryParse(item.findElements('itunes:season').firstOrNull?.innerText ?? '');
    final episodeNum = int.tryParse(item.findElements('itunes:episode').firstOrNull?.innerText ?? '');

    return PodcastFeedEpisode(
      id: epId,
      podcastId: showId,
      title: title,
      description: description,
      pubDate: pubDate,
      duration: duration,
      enclosureUrl: enclosureUrl,
      enclosureLength: enclosureLength,
      enclosureType: enclosureType,
      coverUrl: coverUrl,
      season: season,
      episode: episodeNum,
    );
  }

  /// Subscribe to a podcast show.
  Future<void> subscribe(PodcastFeedShow show) async {
    _shows.removeWhere((s) => s.id == show.id || s.feedUrl == show.feedUrl);
    _shows.insert(0, show);
    await _saveLocally();
    unawaited(cacheShowCover(show.id, show.coverUrl));
    unawaited(_syncToCloud(show));
    onPodcastsUpdated?.call();
  }

  /// Unsubscribe from a podcast show.
  Future<void> unsubscribe(String showId) async {
    final removedFeedUrl = _shows
        .where((s) => s.id == showId)
        .map((s) => s.feedUrl)
        .firstOrNull;
    _shows.removeWhere((s) => s.id == showId);
    await _saveLocally();
    await _deleteCachedCover(showId);
    await _deleteFromCloud(showId, feedUrl: removedFeedUrl);
    onPodcastsUpdated?.call();
  }

  /// Checks if a podcast show is subscribed.
  bool isSubscribed(String showId) {
    return _shows.any((s) => s.id == showId);
  }

  /// Finds a subscribed show by ID.
  PodcastFeedShow? findShow(String showId) {
    return _shows.where((s) => s.id == showId).firstOrNull;
  }

  /// Finds an episode across all shows.
  (PodcastFeedShow?, PodcastFeedEpisode?) findEpisode(String episodeId) {
    for (final show in _shows) {
      final ep = show.episodes.where((e) {
        if (e.id == episodeId) return true;
        if (episodeId.startsWith('${show.id}-') &&
            episodeId.substring(show.id.length + 1) == e.id) {
          return true;
        }
        if (episodeId.startsWith('${show.id}_') &&
            episodeId.substring(show.id.length + 1) == e.id) {
          return true;
        }
        return false;
      }).firstOrNull;
      if (ep != null) return (show, ep);
    }
    return (null, null);
  }

  /// Refreshes all subscribed podcast feeds in background.
  Future<void> refreshAllShows() async {
    for (var i = 0; i < _shows.length; i++) {
      final show = _shows[i];
      try {
        final refreshed = await fetchAndParseRss(
          show.feedUrl,
          defaultTitle: show.title,
          defaultAuthor: show.author,
          defaultCover: show.coverUrl,
        );
        if (refreshed != null) {
          _shows[i] = refreshed.copyWith(subscribedAt: show.subscribedAt);
          unawaited(cacheShowCover(refreshed.id, refreshed.coverUrl));
        }
      } catch (_) {}
    }
    await _saveLocally();
    onPodcastsUpdated?.call();
  }

  /// Returns recent episodes across all subscribed podcasts formatted for [PodcastEpisodeFeed].
  List<Map<String, dynamic>> getRecentEpisodes({int limit = 50, int page = 0}) {
    final allRows = <Map<String, dynamic>>[];
    for (final show in _shows) {
      final showAbs = show.toAbsItem(podcastLibraryId);
      for (final ep in show.episodes) {
        final epAbs = ep.toAbsEpisode(show.id);
        allRows.add({
          ...epAbs,
          'duration': ep.duration,
          'libraryItemId': show.id,
          'libraryId': podcastLibraryId,
          'podcast': showAbs,
        });
      }
    }

    // Sort newest first
    allRows.sort((a, b) {
      final pa = (a['publishedAt'] as num?)?.toInt() ?? 0;
      final pb = (b['publishedAt'] as num?)?.toInt() ?? 0;
      return pb.compareTo(pa);
    });

    final start = page * limit;
    if (start >= allRows.length) return const [];
    return allRows.sublist(start, (start + limit).clamp(0, allRows.length));
  }

  // ─── Local Cover Cache ─────────────────────────────────────────────

  /// Returns the locally cached, resized cover path for [showId], if any.
  /// Synchronous by design so cover widgets can resolve instantly.
  String? getCachedCoverPath(String showId) => _cachedCoverPaths[showId];

  Future<Directory> _coversDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/podcast_covers');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Downloads [coverUrl] once, decodes it off the UI isolate, resizes it to
  /// at most 500px on its longest side, and stores it as a JPEG next to the
  /// app support directory. Existing files are reused without refetching.
  /// Never throws: failures simply leave the show without a cached cover.
  Future<String?> cacheShowCover(String showId, String coverUrl) async {
    try {
      if (showId.isEmpty) return null;
      final existing = _cachedCoverPaths[showId];
      if (existing != null) return existing;

      final dir = await _coversDirectory();
      final file = File('${dir.path}/$showId.jpg');
      if (await file.exists() && await file.length() > 0) {
        _cachedCoverPaths[showId] = file.path;
        return file.path;
      }

      final url = coverUrl.trim();
      if (!url.startsWith('http://') && !url.startsWith('https://')) return null;
      if (!_coverFetchesInFlight.add(showId)) return null;
      try {
        final res = await http
            .get(
              Uri.parse(url),
              headers: {'User-Agent': 'MyAbsorb/1.0 (Android; Mobile; Podcast)'},
            )
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty) return null;

        // Decode + resize off the UI isolate so huge source artwork never
        // janks the interface.
        final jpgBytes = await Isolate.run(() {
          final src = img.decodeImage(res.bodyBytes);
          if (src == null) return null;
          var out = src;
          if (src.width > 500 || src.height > 500) {
            final scale = 500 / (src.width > src.height ? src.width : src.height);
            out = img.copyResize(
              src,
              width: (src.width * scale).round().clamp(1, 500),
              height: (src.height * scale).round().clamp(1, 500),
            );
          }
          return img.encodeJpg(out, quality: 85);
        });
        if (jpgBytes == null || jpgBytes.isEmpty) return null;

        // Atomic publish: write to a temp sibling, then swap it into place.
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsBytes(jpgBytes, flush: true);
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
        _cachedCoverPaths[showId] = file.path;
        return file.path;
      } finally {
        _coverFetchesInFlight.remove(showId);
      }
    } catch (e) {
      debugPrint('[PodcastFeed] Cover cache error for $showId: $e');
      return null;
    }
  }

  /// Removes the cached cover file (unsubscribe cleanup).
  Future<void> _deleteCachedCover(String showId) async {
    _cachedCoverPaths.remove(showId);
    try {
      final dir = await _coversDirectory();
      final file = File('${dir.path}/$showId.jpg');
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  // ─── Persistence & Cloud Sync ──────────────────────────────────────

  /// Clears all podcast episode progress locally and across all available
  /// cloud sync platforms (Firebase, MEGA, OneDrive) without removing subscriptions.
  Future<void> clearAllPodcastProgress() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().toList()) {
      if (k.startsWith('podcast_media_settings_') ||
          ((k.contains('progress_show_') || k.contains('progress_') && (k.contains('_ep_') || k.contains('-ep_'))))) {
        await prefs.remove(k);
      }
    }
    if (FirebaseSyncService.instance.isReady) {
      await FirebaseSyncService.instance.clearPodcastProgressFromCloud();
    }
    if (MegaClient.instance.isLoggedIn) {
      await MegaSyncService.instance.syncToCloud();
    }
    if (OneDriveClient.instance.isLoggedIn) {
      await OneDriveSyncService.instance.syncToCloud();
    }
  }

  Future<void> _saveLocally() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(_shows.map((s) => s.toJson()).toList()));
  }

  Future<void> _syncToCloud(PodcastFeedShow show) async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (sync.isReady && uid != null) {
      try {
        final docRef = sync.firestore
            ?.collection('users')
            .doc(uid)
            .collection('podcasts')
            .doc(sync.sanitizeDocId(show.id));

        await docRef?.set({
          'id': show.id,
          'title': show.title,
          'author': show.author,
          'description': show.description,
          'coverUrl': show.coverUrl,
          'feedUrl': show.feedUrl,
          'genres': show.genres,
          'subscribedAt': show.subscribedAt.toIso8601String(),
        });
      } catch (e) {
        debugPrint('[PodcastFeed] Cloud sync failed for ${show.title}: $e');
      }
    }

    // Hybrid sync: also backup to MEGA if logged in
    if (MegaClient.instance.isLoggedIn) {
      unawaited(MegaSyncService.instance.syncToCloud());
    }
    // Hybrid sync: also backup to OneDrive if logged in
    if (OneDriveClient.instance.isLoggedIn) {
      unawaited(OneDriveSyncService.instance.syncToCloud());
    }
  }

  Future<void> _deleteFromCloud(String showId, {String? feedUrl}) async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (sync.isReady && uid != null) {
      final col = sync.firestore
          ?.collection('users')
          .doc(uid)
          .collection('podcasts');
      if (col != null) {
        try {
          await col.doc(sync.sanitizeDocId(showId)).delete();
        } catch (_) {}
        if (feedUrl != null && feedUrl.isNotEmpty) {
          try {
            final snap = await col.where('feedUrl', isEqualTo: feedUrl).get();
            for (final doc in snap.docs) {
              await doc.reference.delete();
            }
          } catch (_) {}
        }
      }
    }

    if (MegaClient.instance.isLoggedIn) {
      unawaited(MegaSyncService.instance.syncToCloud());
    }
    if (OneDriveClient.instance.isLoggedIn) {
      unawaited(OneDriveSyncService.instance.syncToCloud());
    }
  }

  /// Exports podcast shows and episode progress for sync storage.
  Future<Map<String, dynamic>> exportSyncData() async {
    final prefs = await SharedPreferences.getInstance();
    final progress = <String, dynamic>{};
    for (final s in _shows) {
      for (final ep in s.episodes) {
        final key1 = '${s.id}_${ep.id}';
        final key2 = '${s.id}-${ep.id}';
        final raw = prefs.getString('gdrive_progress_$key1') ??
            prefs.getString('mega_progress_$key1') ??
            prefs.getString('onedrive_progress_$key1') ??
            prefs.getString('gdrive_progress_$key2') ??
            prefs.getString('mega_progress_$key2') ??
            prefs.getString('onedrive_progress_$key2');
        if (raw != null) {
          try {
            progress[key1] = jsonDecode(raw);
          } catch (_) {}
        }
      }
    }
    return {
      'updatedAt': DateTime.now().toIso8601String(),
      'shows': _shows.map((s) => s.toJson()).toList(),
      'progress': progress,
    };
  }

  /// Restores podcast shows and episode progress from a sync payload.
  /// When [overwrite] is true (e.g. disaster-recovery backup restore),
  /// replaces current shows and progress with the snapshot instead of merging.
  Future<void> restoreFromSyncData(
    Map<String, dynamic> data, {
    bool overwrite = false,
  }) async {
    try {
      final showsList = data['shows'] as List<dynamic>?;
      if (showsList != null && (showsList.isNotEmpty || overwrite)) {
        final restored = showsList
            .map((j) => PodcastFeedShow.fromJson(Map<String, dynamic>.from(j as Map)))
            .toList();

        if (overwrite) {
          _shows
            ..clear()
            ..addAll(restored);
          await _saveLocally();
          for (final s in _shows) {
            unawaited(_syncToCloud(s));
          }
        } else {
          final existingMap = {for (final s in _shows) s.id: s};
          bool anyAdded = false;
          for (final s in restored) {
            if (!existingMap.containsKey(s.id)) {
              _shows.add(s);
              anyAdded = true;
            }
          }
          if (anyAdded) {
            await _saveLocally();
          }
        }
        _loaded = true;
        await _syncCoverCacheWithShows();
      }

      final progressMap = data['progress'] as Map<String, dynamic>?;
      if (progressMap != null) {
        final prefs = await SharedPreferences.getInstance();
        for (final entry in progressMap.entries) {
          final id = entry.key;
          if (entry.value is! Map) continue;
          final progMap = Map<String, dynamic>.from(entry.value as Map);
          final cloudUpdate = (progMap['lastUpdate'] as num?)?.toInt() ?? 0;

          var maxExisting = FirebaseSyncService.instance
                  .getProgress(bookId: id)
                  ?.updatedAt
                  .millisecondsSinceEpoch ??
              0;
          if (!overwrite) {
            for (final prefix in const [
              'gdrive_progress_',
              'mega_progress_',
              'onedrive_progress_',
            ]) {
              final raw = prefs.getString('$prefix$id');
              if (raw == null) continue;
              try {
                final m = jsonDecode(raw) as Map<String, dynamic>;
                final ts = (m['lastUpdate'] as num?)?.toInt() ?? 0;
                if (ts > maxExisting) maxExisting = ts;
              } catch (_) {}
            }
          }

          if (overwrite || cloudUpdate >= maxExisting) {
            final val = jsonEncode(progMap);
            await prefs.setString('gdrive_progress_$id', val);
            await prefs.setString('mega_progress_$id', val);
            await prefs.setString('onedrive_progress_$id', val);
          }
        }
      }
      onPodcastsUpdated?.call();
    } catch (e) {
      debugPrint('[PodcastFeed] restoreFromSyncData error: $e');
    }
  }

  Future<List<PodcastFeedShow>> _restoreFromCloud() async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null) return const [];

    try {
      final snapshot = await sync.firestore
          ?.collection('users')
          .doc(uid)
          .collection('podcasts')
          .get();

      if (snapshot == null || snapshot.docs.isEmpty) return const [];

      final restored = <PodcastFeedShow>[];
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final feedUrl = data['feedUrl'] as String?;
        if (feedUrl != null && feedUrl.isNotEmpty) {
          final show = await fetchAndParseRss(
            feedUrl,
            defaultTitle: data['title'] as String?,
            defaultAuthor: data['author'] as String?,
            defaultCover: data['coverUrl'] as String?,
          );
          if (show != null) restored.add(show);
        }
      }
      return restored;
    } catch (e) {
      debugPrint('[PodcastFeed] Cloud restore error: $e');
      return const [];
    }
  }

  // ─── Helpers ───────────────────────────────────────────────────────

  /// Generates a deterministic 36-character UUID from a feed URL.
  /// Complies with Absorb's 36-character item UUID standard.
  static String deterministicShowUuid(String feedUrl) {
    final clean = feedUrl.trim().toLowerCase();
    final hash = md5.convert(utf8.encode(clean)).toString();
    return '${hash.substring(0, 8)}-${hash.substring(8, 12)}-${hash.substring(12, 16)}-${hash.substring(16, 20)}-${hash.substring(20, 32)}';
  }

  static const Map<int, int> _cp1252ToByte = {
    0x0152: 0x8c, 0x0153: 0x9c, 0x0160: 0x8a, 0x0161: 0x9a,
    0x0178: 0x9f, 0x017d: 0x8e, 0x017e: 0x9e, 0x0192: 0x83,
    0x02c6: 0x88, 0x02dc: 0x98, 0x2013: 0x96, 0x2014: 0x97,
    0x2018: 0x91, 0x2019: 0x92, 0x201a: 0x82, 0x201c: 0x93,
    0x201d: 0x94, 0x201e: 0x84, 0x2020: 0x86, 0x2021: 0x87,
    0x2022: 0x95, 0x2026: 0x85, 0x2030: 0x89, 0x2039: 0x8b,
    0x203a: 0x9b, 0x20ac: 0x80, 0x2122: 0x99,
  };

  /// Recovers UTF-8 text that was mistakenly decoded as Latin-1 / Windows-1252
  /// by HTTP clients when the server didn't provide a charset header.
  static String fixMojibake(String text) {
    if (text.isEmpty) return text;
    if (!text.contains('à') && !text.contains('Ã') && !text.contains('â')) {
      return text;
    }
    try {
      final units = text.codeUnits;
      final bytes = <int>[];
      for (final code in units) {
        final b = _cp1252ToByte[code];
        if (b != null) {
          bytes.add(b);
        } else if (code <= 255) {
          bytes.add(code);
        } else {
          return text;
        }
      }
      return utf8.decode(bytes);
    } catch (_) {
      return text;
    }
  }

  Future<void> _migrateAndRepairShows() async {
    bool changed = false;
    for (var i = 0; i < _shows.length; i++) {
      var s = _shows[i];
      bool showChanged = false;

      // Migrate ID to 36-character UUID if it's legacy 'podcast_...' or not 36 chars
      if (s.id.length != 36 || s.id.startsWith('podcast_')) {
        final newId = deterministicShowUuid(s.feedUrl);
        final updatedEps = s.episodes.map((e) => e.copyWith(podcastId: newId)).toList();
        s = s.copyWith(id: newId, episodes: updatedEps);
        showChanged = true;
      }

      // Repair mojibake in show fields
      final fixedTitle = fixMojibake(s.title);
      final fixedAuthor = fixMojibake(s.author);
      final fixedDesc = fixMojibake(s.description);
      if (fixedTitle != s.title || fixedAuthor != s.author || fixedDesc != s.description) {
        s = s.copyWith(title: fixedTitle, author: fixedAuthor, description: fixedDesc);
        showChanged = true;
      }

      // Repair mojibake in episode fields
      var epsChanged = false;
      final fixedEps = s.episodes.map((ep) {
        final fTitle = fixMojibake(ep.title);
        final fDesc = fixMojibake(ep.description);
        if (fTitle != ep.title || fDesc != ep.description) {
          epsChanged = true;
          return ep.copyWith(title: fTitle, description: fDesc);
        }
        return ep;
      }).toList();

      if (epsChanged) {
        s = s.copyWith(episodes: fixedEps);
        showChanged = true;
      }

      if (showChanged) {
        _shows[i] = s;
        changed = true;
      }
    }

    if (changed) {
      await _saveLocally();
      debugPrint('[PodcastFeed] Successfully migrated & repaired ${_shows.length} shows');
    }
  }

  static Future<void> _cleanLegacyPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final seen = prefs.getStringList('absorbing_seen_ids');
      if (seen != null) {
        final filtered = seen.where((id) => !id.startsWith('podcast_') && !(id.contains('-ep_') && id.length <= 37)).toList();
        if (filtered.length != seen.length) {
          await prefs.setStringList('absorbing_seen_ids', filtered);
        }
      }

      final manualAdds = prefs.getStringList('absorbing_manual_adds');
      if (manualAdds != null) {
        final filtered = manualAdds.where((id) => !id.startsWith('podcast_') && !(id.contains('-ep_') && id.length <= 37)).toList();
        if (filtered.length != manualAdds.length) {
          await prefs.setStringList('absorbing_manual_adds', filtered);
        }
      }

      final cache = prefs.getStringList('absorbing_item_cache_v2');
      if (cache != null) {
        final filtered = cache.where((s) {
          if (s.contains('"id":"podcast_') || s.contains('"_absorbingKey":"podcast_')) return false;
          if (s.contains('-ep_') && RegExp(r'-ep_.*-ep_').hasMatch(s)) return false;
          return true;
        }).toList();
        if (filtered.length != cache.length) {
          await prefs.setStringList('absorbing_item_cache_v2', filtered);
        }
      }

      final dlOriginsRaw = prefs.getString('download_origins');
      if (dlOriginsRaw != null) {
        try {
          final origins = jsonDecode(dlOriginsRaw) as Map<String, dynamic>;
          final origKeys = origins.keys.toList();
          bool dlChanged = false;
          for (final k in origKeys) {
            if (k.contains('-ep_') && (k.indexOf('-ep_') != k.lastIndexOf('-ep_') || k.startsWith('podcast_'))) {
              origins.remove(k);
              dlChanged = true;
            }
          }
          if (dlChanged) {
            await prefs.setString('download_origins', jsonEncode(origins));
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[PodcastFeed] _cleanLegacyPrefs error: $e');
    }
  }

  static String _cleanText(String raw) {
    final fixed = fixMojibake(raw);
    return fixed
        .replaceAll(RegExp(r'<[^>]*>|&[^;]+;'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static double _parseDuration(String? raw) {
    if (raw == null || raw.isEmpty) return 0.0;
    if (raw.contains(':')) {
      final parts = raw.split(':').map((p) => double.tryParse(p) ?? 0.0).toList();
      if (parts.length == 3) {
        return parts[0] * 3600 + parts[1] * 60 + parts[2];
      } else if (parts.length == 2) {
        return parts[0] * 60 + parts[1];
      }
    }
    return double.tryParse(raw) ?? 0.0;
  }

  static DateTime _parsePubDate(String? raw) {
    if (raw == null || raw.isEmpty) return DateTime.now();
    try {
      // Try standard RFC 2822 or ISO 8601
      return DateTime.tryParse(raw) ?? _parseRfc2822(raw);
    } catch (_) {
      return DateTime.now();
    }
  }

  static DateTime _parseRfc2822(String raw) {
    try {
      // Example: "Wed, 20 Nov 2026 15:30:00 GMT" or "20 Nov 2026 15:30:00 +0000"
      final parts = raw.split(' ').where((p) => p.isNotEmpty).toList();
      if (parts.length >= 4) {
        final dayStr = parts[1].replaceAll(',', '');
        final day = int.tryParse(dayStr) ?? 1;
        final monthStr = parts[2].toLowerCase();
        const months = {
          'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
          'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
        };
        final month = months[monthStr] ?? 1;
        final year = int.tryParse(parts[3]) ?? DateTime.now().year;
        return DateTime(year, month, day);
      }
    } catch (_) {}
    return DateTime.now();
  }
}
