import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_sync_service.dart';
import 'local_library_service.dart';

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const _methodChannel = 'com.aksgon.myabsorb/torrents';
const _eventChannel = 'com.aksgon.myabsorb/torrent_events';
const _intentChannel = 'com.aksgon.myabsorb/torrent_intent';

const _prefsKey = 'torrent_service_entries_v1';
const _strictAudioKey = 'torrent_service_strict_audio';
const _infinitePeerSearchKey = 'torrent_service_infinite_peer_search';

/// Wishlist persistence key.  Wishlist entries are intentionally stored under
/// their own key and are never cleared by download lifecycle flows (cancel,
/// removeCompleted, cleanup, etc.) — only by an explicit user action.
const _wishlistPrefsKey = 'torrent_wishlist';

/// Local removal tombstones for wishlist sync: id -> epoch ms of the removal.
/// Kept so items removed (or cleared) on this device are not resurrected by a
/// later Firestore merge while the cloud delete is still pending/offline.
const _wishlistTombstonesPrefsKey = 'torrent_wishlist_tombstones';

/// Default allowed extensions (audio + ebook + cover).
const Set<String> defaultAudioExtensions = {
  'mp3', 'm4a', 'm4b', 'opus', 'aac', 'flac', 'ogg',
};
const Set<String> defaultEbookExtensions = {'epub', 'pdf', 'kepub'};
const Set<String> defaultCoverExtensions = {'jpg', 'jpeg', 'png', 'webp'};

Set<String> get defaultAllowedExtensions => {
      ...defaultAudioExtensions,
      ...defaultEbookExtensions,
      ...defaultCoverExtensions,
    };

/// When strict-audio mode is enabled only audio files are downloaded (no
/// ebook companions or standalone cover images).
Set<String> get strictAudioExtensions => {...defaultAudioExtensions};

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

/// One file entry returned by [TorrentService.probeMagnet].
class TorrentFileInfo {
  const TorrentFileInfo({
    required this.index,
    required this.path,
    required this.size,
  });

  final int index;

  /// Relative path inside the torrent (as reported by the native engine).
  final String path;

  /// Size in bytes.
  final int size;

  /// Lowercase extension without dot.
  String get ext {
    final dot = path.lastIndexOf('.');
    return dot == -1 ? '' : path.substring(dot + 1).toLowerCase();
  }

  /// Whether this file falls in the default allowed set.
  bool get isAllowedByDefault =>
      defaultAllowedExtensions.contains(ext);

  @override
  String toString() =>
      'TorrentFileInfo(index: $index, path: $path, size: $size)';
}

/// Return value of [TorrentService.probeMagnet].
class TorrentProbeResult {
  const TorrentProbeResult({
    this.name = '',
    this.infoHash = '',
    this.trackers = const [],
    required this.files,
    required this.numSeeds,
    required this.numPeers,
    required this.distributedFullCopies,
    required this.distributedFraction,
  });

  final String name;
  final String infoHash;
  final List<String> trackers;
  final List<TorrentFileInfo> files;
  final int numSeeds;
  final int numPeers;

  /// Integer number of peers with the complete torrent.
  final int distributedFullCopies;

  /// Fraction of a whole extra copy beyond [distributedFullCopies].
  final double distributedFraction;
}

/// Persistent state of a managed torrent download.
class TorrentEntry {
  TorrentEntry({
    required this.id,
    required this.title,
    required this.magnetOrPath,
    required this.stagingDir,
    required this.allowedExtensions,
    this.coverUrl,
    this.infoHash,
    this.selectedFileIndices,
    this.state = TorrentState.queued,
    this.progress = 0.0,
    this.downloadRate = 0,
    this.uploadRate = 0,
    this.numSeeds = 0,
    this.numPeers = 0,
    this.totalDone = 0,
    this.totalWanted = 0,
    this.error,
  });

  final String id;
  String title;
  final String magnetOrPath;
  final String stagingDir;
  final Set<String> allowedExtensions;
  final String? coverUrl;
  final String? infoHash;
  final List<int>? selectedFileIndices;

  TorrentState state;
  double progress;
  int downloadRate;
  int uploadRate;
  int numSeeds;
  int numPeers;
  int totalDone;
  int totalWanted;
  String? error;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'magnetOrPath': magnetOrPath,
        'stagingDir': stagingDir,
        'allowedExtensions': allowedExtensions.toList(),
        'coverUrl': coverUrl,
        'infoHash': infoHash,
        'selectedFileIndices': selectedFileIndices,
        'state': state.name,
        'progress': progress,
        'downloadRate': downloadRate,
        'uploadRate': uploadRate,
        'numSeeds': numSeeds,
        'numPeers': numPeers,
        'totalDone': totalDone,
        'totalWanted': totalWanted,
        'error': error,
      };

  factory TorrentEntry.fromJson(Map<String, dynamic> json) {
    final extList = (json['allowedExtensions'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toSet() ??
        defaultAllowedExtensions;
    final selIndices = (json['selectedFileIndices'] as List<dynamic>?)
        ?.map((e) => e as int)
        .toList();
    return TorrentEntry(
      id: json['id'] as String,
      title: json['title'] as String? ?? '',
      magnetOrPath: json['magnetOrPath'] as String? ?? '',
      stagingDir: json['stagingDir'] as String? ?? '',
      allowedExtensions: extList,
      coverUrl: json['coverUrl'] as String?,
      infoHash: json['infoHash'] as String?,
      selectedFileIndices: selIndices,
      state: TorrentState.values.firstWhere(
        (s) => s.name == (json['state'] as String?),
        orElse: () => TorrentState.queued,
      ),
      progress: (json['progress'] as num?)?.toDouble() ?? 0.0,
      downloadRate: (json['downloadRate'] as num?)?.toInt() ?? 0,
      uploadRate: (json['uploadRate'] as num?)?.toInt() ?? 0,
      numSeeds: (json['numSeeds'] as num?)?.toInt() ?? 0,
      numPeers: (json['numPeers'] as num?)?.toInt() ?? 0,
      totalDone: (json['totalDone'] as num?)?.toInt() ?? 0,
      totalWanted: (json['totalWanted'] as num?)?.toInt() ?? 0,
      error: json['error'] as String?,
    );
  }
}

/// A user-saved torrent bookmark ("wishlist" entry).
///
/// Persisted independently of [TorrentEntry] so it survives download history
/// clears and never references staging state.
class TorrentWishlistItem {
  const TorrentWishlistItem({
    required this.id,
    required this.title,
    required this.addedAt,
    this.author,
    this.coverUrl,
    this.detailsLink,
    this.magnetUri,
    this.infoHash,
    this.sizeLabel,
  });

  /// Stable identifier (infoHash when known, else detailsLink / magnetUri).
  final String id;
  final String title;
  final String? author;
  final String? coverUrl;

  /// Absolute URL of the source detail page (e.g. the ABB book page).
  final String? detailsLink;
  final String? magnetUri;

  /// 40-character hex info hash (lowercase when known).
  final String? infoHash;

  /// Human-readable size label as shown by the source site.
  final String? sizeLabel;
  final DateTime addedAt;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'author': author,
        'coverUrl': coverUrl,
        'detailsLink': detailsLink,
        'magnetUri': magnetUri,
        'infoHash': infoHash,
        'sizeLabel': sizeLabel,
        'addedAt': addedAt.toIso8601String(),
      };

  factory TorrentWishlistItem.fromJson(Map<String, dynamic> json) {
    return TorrentWishlistItem(
      id: json['id'] as String? ?? '',
      title: json['title'] as String? ?? '',
      author: json['author'] as String?,
      coverUrl: json['coverUrl'] as String?,
      detailsLink: json['detailsLink'] as String?,
      magnetUri: json['magnetUri'] as String?,
      infoHash: json['infoHash'] as String?,
      sizeLabel: json['sizeLabel'] as String?,
      addedAt: DateTime.tryParse(json['addedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  @override
  String toString() => 'TorrentWishlistItem(id: $id, title: $title)';
}

enum TorrentState {
  queued,
  downloading,
  paused,
  completed,
  imported,
  error,
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Singleton [ChangeNotifier] that manages torrent downloads.
///
/// Bridges to [TorrentForegroundService] via:
/// - [MethodChannel] `com.aksgon.myabsorb/torrents`   – commands
/// - [EventChannel]  `com.aksgon.myabsorb/torrent_events` – progress/state
/// - [MethodChannel] `com.aksgon.myabsorb/torrent_intent` – initial intent
class TorrentService extends ChangeNotifier {
  TorrentService._();
  static final TorrentService instance = TorrentService._();

  static const MethodChannel _mc = MethodChannel(_methodChannel);
  static const MethodChannel _intentMc = MethodChannel(_intentChannel);
  static const EventChannel _ec = EventChannel(_eventChannel);

  StreamSubscription<dynamic>? _eventSub;
  VoidCallback? onOpenTorrentsRequested;

  /// All tracked torrent entries (active + completed history).
  final Map<String, TorrentEntry> _entries = {};

  /// Persisted wishlist items, keyed by [TorrentWishlistItem.id].
  final Map<String, TorrentWishlistItem> _wishlist = {};

  /// Firestore wishlist sync bookkeeping: last UID whose cloud wishlist was
  /// merged, and local removal tombstones (id -> removal epoch ms).
  String? _wishlistCloudSyncedUid;
  final Map<String, int> _wishlistTombstones = {};

  List<TorrentEntry> get entries => _entries.values.toList();

  List<TorrentEntry> get activeEntries => _entries.values
      .where((e) =>
          e.state == TorrentState.queued ||
          e.state == TorrentState.downloading ||
          e.state == TorrentState.paused)
      .toList();

  List<TorrentEntry> get completedEntries => _entries.values
      .where((e) =>
          e.state == TorrentState.completed ||
          e.state == TorrentState.imported)
      .toList();

  /// Whether only audio files are downloaded (no ebooks / covers).
  bool _strictAudio = false;
  bool get strictAudio => _strictAudio;

  /// Whether torrents with 0 peers keep searching silently after 60s
  /// (when false, they pause after 60s at 0 peers).
  bool _infinitePeerSearch = true;
  bool get infinitePeerSearch => _infinitePeerSearch;

  bool _initialized = false;
  void Function(String value, bool isFile)? onOpenTorrentUriRequested;

  // ---------------------------------------------------------------------------
  // Initialisation
  // ---------------------------------------------------------------------------

  /// Call once from `main()` or the first screen that needs torrents.
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    _strictAudio = prefs.getBool(_strictAudioKey) ?? false;
    _infinitePeerSearch = prefs.getBool(_infinitePeerSearchKey) ?? true;
    try {
      await _mc.invokeMethod<void>(
          'setInfinitePeerSearch', {'enabled': _infinitePeerSearch});
    } catch (_) {}

    await _loadWishlist();
    await _loadWishlistTombstones();
    // Merge cloud wishlist in the background once Firebase is ready; never
    // blocks local startup or the torrent UI.
    unawaited(mergeWishlistFromCloud());
    final toAutoResume = await _loadPersistedEntries();
    _attachEventChannel();
    _intentMc.setMethodCallHandler((call) async {
      if (call.method == 'openTorrents') {
        onOpenTorrentsRequested?.call();
      } else if (call.method == 'openTorrentUri') {
        final args = call.arguments as Map?;
        final value = args?['value'] as String?;
        final isFile = args?['isFile'] as bool? ?? false;
        if (value != null && value.isNotEmpty) {
          onOpenTorrentUriRequested?.call(value, isFile);
        }
      }
    });

    final liveIds = <String>{};
    try {
      final rawList = await _mc.invokeMethod<List<dynamic>>('listTorrents');
      if (rawList != null) {
        for (final item in rawList) {
          if (item is! Map) continue;
          final id = item['id'] as String?;
          if (id == null) continue;
          liveIds.add(id);
          final entry = _entries[id];
          if (entry == null) continue;
          final st = item['state'] as String?;
          if (st == 'paused') {
            entry.state = TorrentState.paused;
          } else if (st == 'completed') {
            if (entry.state != TorrentState.imported) {
              entry.state = TorrentState.completed;
              unawaited(_commitToLibrary(entry));
            }
          } else if (st == 'downloading' || st == 'queued') {
            entry.state =
                st == 'queued' ? TorrentState.queued : TorrentState.downloading;
            entry.progress = (item['progress'] as num?)?.toDouble() ?? entry.progress;
            entry.downloadRate = (item['downloadRate'] as num?)?.toInt() ?? 0;
            entry.numSeeds = (item['numSeeds'] as num?)?.toInt() ?? 0;
            entry.numPeers = (item['numPeers'] as num?)?.toInt() ?? 0;
          }
        }
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[TorrentService] listTorrents sync failed: $e');
    }

    for (final entry in toAutoResume) {
      if (!liveIds.contains(entry.id)) {
        unawaited(_reattachToNative(entry));
      }
    }
    unawaited(_cleanupOrphanedStaging());
  }

  // ---------------------------------------------------------------------------
  // Settings
  // ---------------------------------------------------------------------------

  Future<void> setStrictAudio(bool value) async {
    _strictAudio = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_strictAudioKey, value);
    notifyListeners();
  }

  Future<void> setInfinitePeerSearch(bool value) async {
    _infinitePeerSearch = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_infinitePeerSearchKey, value);
    try {
      await _mc.invokeMethod<void>('setInfinitePeerSearch', {'enabled': value});
    } catch (_) {}
    notifyListeners();
  }

  /// Returns the allowed extension set for a new download, respecting the
  /// current [strictAudio] toggle.
  Set<String> effectiveExtensions() =>
      _strictAudio ? strictAudioExtensions : defaultAllowedExtensions;

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Fetch torrent metadata without downloading any file data.
  ///
  /// Returns [TorrentProbeResult] on success.  Throws [PlatformException] on
  /// failure (timeout, bad magnet, etc.).
  Future<TorrentProbeResult> probeMagnet(
    String magnetUri, {
    int timeoutMs = 30000,
  }) async {
    final raw = await _mc.invokeMethod<Map<dynamic, dynamic>>(
      'probeMagnet',
      {'magnetUri': magnetUri, 'timeoutMs': timeoutMs},
    );
    if (raw == null) throw PlatformException(code: 'NULL', message: 'probeMagnet returned null');

    final fileList = (raw['files'] as List<dynamic>? ?? [])
        .map((f) {
          final m = Map<String, dynamic>.from(f as Map);
          return TorrentFileInfo(
            index: (m['index'] as num).toInt(),
            path: m['path'] as String,
            size: (m['size'] as num).toInt(),
          );
        })
        .toList();

    final rawTrackers = raw['trackers'] as List<dynamic>? ?? const [];
    final trackers = rawTrackers.whereType<String>().toList();

    return TorrentProbeResult(
      name: (raw['name'] as String?) ?? '',
      infoHash: (raw['infoHash'] as String?) ?? '',
      trackers: trackers,
      files: fileList,
      numSeeds: (raw['numSeeds'] as num?)?.toInt() ?? 0,
      numPeers: (raw['numPeers'] as num?)?.toInt() ?? 0,
      distributedFullCopies: (raw['distributedFullCopies'] as num?)?.toInt() ?? 0,
      distributedFraction: (raw['distributedFraction'] as num?)?.toDouble() ?? 0.0,
    );
  }

  static String? _normalizeHash(String magnetOrPath, String? explicitHash) {
    if (explicitHash != null && explicitHash.trim().isNotEmpty) {
      return explicitHash.trim().toLowerCase();
    }
    final m = RegExp(r'xt=urn:btih:([a-fA-F0-9]{40})', caseSensitive: false)
        .firstMatch(magnetOrPath);
    if (m != null) return m.group(1)!.toLowerCase();
    return null;
  }

  /// Extracts the `dn` (display name) query parameter from a `magnet:` URI.
  static String? extractDisplayNameFromMagnet(String uri) {
    if (!uri.startsWith('magnet:')) return null;
    try {
      final dn = Uri.parse(uri).queryParameters['dn']?.trim();
      if (dn != null && dn.isNotEmpty) return dn;
    } catch (_) {}
    return null;
  }

  /// Checks whether a book matching [title] (or [magnetOrPath]'s `dn=` name)
  /// already exists in **Local Books** on disk, even if Completed history was cleared.
  Future<bool> isAlreadyInLocalLibrary(
    String? title, {
    String? magnetOrPath,
  }) async {
    final candidateTitle = (title != null &&
            title.trim().isNotEmpty &&
            title.trim() != 'Untitled')
        ? title.trim()
        : (magnetOrPath != null
            ? extractDisplayNameFromMagnet(magnetOrPath)
            : null);
    if (candidateTitle == null || candidateTitle.isEmpty) return false;

    final sanitized = _sanitizeTitle(candidateTitle);
    try {
      final appSupport = await getApplicationSupportDirectory();
      final dir = Directory('${appSupport.path}/local_books/$sanitized');
      if (await dir.exists()) {
        await for (final _ in dir.list(followLinks: false)) {
          return true;
        }
      }
    } catch (_) {}

    try {
      final libs = await LocalLibraryService.instance.getLocalLibraries();
      final lower = candidateTitle.toLowerCase();
      for (final lib in libs) {
        final libId = lib['id'] as String?;
        if (libId == null) continue;
        final books = await LocalLibraryService.instance.getLocalBooks(libId);
        for (final b in books) {
          final bTitle = ((b['media'] as Map?)?['metadata'] as Map?)?['title']
              as String?;
          if (bTitle != null && bTitle.toLowerCase() == lower) return true;
          final cover = b['_localCoverUrl'] as String?;
          if (cover != null && cover.contains('/local_books/$sanitized/')) {
            return true;
          }
        }
      }
    } catch (_) {}
    return false;
  }

  /// Returns an existing non-error [TorrentEntry] matching [infoHash] or
  /// [magnetOrPath], if one is already queued, active, paused, or completed.
  TorrentEntry? findExisting(String magnetOrPath, {String? infoHash}) {
    final hash = _normalizeHash(magnetOrPath, infoHash);
    for (final e in _entries.values) {
      if (e.state == TorrentState.error) continue;
      final eHash = _normalizeHash(e.magnetOrPath, e.infoHash);
      if (hash != null && eHash != null && hash == eHash) return e;
      if (e.magnetOrPath == magnetOrPath) return e;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Wishlist
  // ---------------------------------------------------------------------------

  /// All wishlist items, newest first.
  List<TorrentWishlistItem> get wishlist {
    final items = _wishlist.values.toList()
      ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
    return items;
  }

  /// Whether a wishlist item matches any of the provided identifiers.
  ///
  /// Every non-empty argument is treated as an alternative match key, so the
  /// sheet can ask before the magnet/infoHash has been resolved.
  bool isWishlisted({
    String? id,
    String? detailsLink,
    String? magnetUri,
    String? infoHash,
  }) {
    return _matchingWishlistIds(
      id: id,
      detailsLink: detailsLink,
      magnetUri: magnetUri,
      infoHash: infoHash,
    ).isNotEmpty;
  }

  /// Adds [item] to the wishlist, or removes the matching entry when the item
  /// is already wishlisted.  Returns the wishlist state after the toggle.
  /// Adds [item] to the wishlist if not already present. Returns `true` if added.
  Future<bool> addWishlist(TorrentWishlistItem item) async {
    final matches = _matchingWishlistIds(
      id: item.id,
      detailsLink: item.detailsLink,
      magnetUri: item.magnetUri,
      infoHash: item.infoHash,
    );
    if (matches.isNotEmpty) return false;
    return toggleWishlist(item);
  }

  Future<bool> toggleWishlist(TorrentWishlistItem item) async {
    final matches = _matchingWishlistIds(
      id: item.id,
      detailsLink: item.detailsLink,
      magnetUri: item.magnetUri,
      infoHash: item.infoHash,
    );
    if (matches.isNotEmpty) {
      for (final id in matches) {
        _wishlist.remove(id);
      }
      await _persistWishlist();
      unawaited(_removeWishlistFromCloud(matches));
      notifyListeners();
      return false;
    }

    var key = item.id.trim();
    if (key.isEmpty) {
      final hash = item.infoHash?.trim().toLowerCase();
      final link = item.detailsLink?.trim();
      final magnet = item.magnetUri?.trim();
      key = (hash != null && hash.isNotEmpty)
          ? hash
          : (link != null && link.isNotEmpty)
              ? link
              : (magnet != null && magnet.isNotEmpty)
                  ? magnet
                  : 'wish_${item.title.trim().toLowerCase()}';
    }

    final stored = TorrentWishlistItem(
      id: key,
      title: item.title,
      author: item.author,
      coverUrl: item.coverUrl,
      detailsLink: item.detailsLink,
      magnetUri: item.magnetUri,
      infoHash: item.infoHash?.trim().toLowerCase(),
      sizeLabel: item.sizeLabel,
      addedAt: item.addedAt,
    );
    _wishlist[key] = stored;
    await _persistWishlist();
    unawaited(_syncWishlistItemToCloud(stored));
    notifyListeners();
    return true;
  }

  /// Removes a single wishlist entry by [id].
  Future<void> removeWishlist(String id) async {
    if (_wishlist.remove(id) == null) return;
    await _persistWishlist();
    unawaited(_removeWishlistFromCloud([id]));
    notifyListeners();
  }

  /// Removes every wishlist entry.  The only code path that clears the
  /// wishlist; download lifecycle flows never touch it.
  Future<void> clearWishlist() async {
    if (_wishlist.isEmpty) return;
    final removedIds = _wishlist.keys.toList();
    _wishlist.clear();
    await _persistWishlist();
    unawaited(_removeWishlistFromCloud(removedIds));
    notifyListeners();
  }

  List<String> _matchingWishlistIds({
    String? id,
    String? detailsLink,
    String? magnetUri,
    String? infoHash,
  }) {
    final normId = id?.trim();
    final normLink = detailsLink?.trim();
    final normMagnet = magnetUri?.trim();
    final normHash = infoHash?.trim().toLowerCase();
    final hasKey = (normId != null && normId.isNotEmpty) ||
        (normLink != null && normLink.isNotEmpty) ||
        (normMagnet != null && normMagnet.isNotEmpty) ||
        (normHash != null && normHash.isNotEmpty);
    if (!hasKey) return const [];

    final matches = <String>[];
    for (final item in _wishlist.values) {
      if (normId != null && normId.isNotEmpty && item.id == normId) {
        matches.add(item.id);
        continue;
      }
      if (normLink != null &&
          normLink.isNotEmpty &&
          normLink == item.detailsLink?.trim()) {
        matches.add(item.id);
        continue;
      }
      if (normMagnet != null &&
          normMagnet.isNotEmpty &&
          normMagnet == item.magnetUri?.trim()) {
        matches.add(item.id);
        continue;
      }
      if (normHash != null &&
          normHash.isNotEmpty &&
          item.infoHash?.trim().toLowerCase() == normHash) {
        matches.add(item.id);
      }
    }
    return matches;
  }

  /// Start downloading a torrent.
  ///
  /// Prevents duplicate entries when the same torrent (`infoHash` or source)
  /// is already queued, downloading, paused, or completed.
  Future<TorrentEntry> startDownload(
    String title,
    String magnetOrPath, {
    String? coverUrl,
    List<int>? selectedFileIndices,
    String? infoHash,
  }) async {
    final normalizedHash = _normalizeHash(magnetOrPath, infoHash);
    final existing = findExisting(magnetOrPath, infoHash: normalizedHash);
    if (existing != null) {
      if (existing.state == TorrentState.paused) {
        await resume(existing.id);
      }
      return existing;
    }

    final id = 'torrent_${DateTime.now().millisecondsSinceEpoch}';

    final stagingDir = await _createStagingDir(id);
    final exts = effectiveExtensions();

    final entry = TorrentEntry(
      id: id,
      title: title,
      magnetOrPath: magnetOrPath,
      stagingDir: stagingDir,
      allowedExtensions: exts,
      coverUrl: coverUrl,
      infoHash: normalizedHash,
      selectedFileIndices: selectedFileIndices,
    );
    _entries[id] = entry;
    await _persistEntries();
    notifyListeners();

    try {
      await _mc.invokeMethod<Map<dynamic, dynamic>>('startTorrent', {
        'id': id,
        'title': title,
        'magnetOrPath': magnetOrPath,
        'stagingDir': stagingDir,
        'allowedExtensions': exts.map((e) => '.$e').toList(),
        if (selectedFileIndices != null) 'selectedFileIndices': selectedFileIndices,
      });
    } catch (e) {
      entry.state = TorrentState.error;
      entry.error = e.toString();
      await _persistEntries();
      notifyListeners();
      rethrow;
    }

    return entry;
  }

  /// Pause an active download.
  Future<void> pause(String id) async {
    try {
      await _mc.invokeMethod<void>('pauseTorrent', {'id': id});
    } on PlatformException catch (e) {
      if (e.code != 'NOT_FOUND') rethrow;
    }
    _entries[id]?.state = TorrentState.paused;
    await _persistEntries();
    notifyListeners();
  }

  /// Resume a paused download (re-attaching to native engine after app restart).
  Future<void> resume(String id) async {
    final entry = _entries[id];
    if (entry == null) return;
    try {
      await _mc.invokeMethod<void>('resumeTorrent', {'id': id});
      entry.state = TorrentState.downloading;
      await _persistEntries();
      notifyListeners();
    } on PlatformException catch (e) {
      if (e.code == 'NOT_FOUND') {
        await _reattachToNative(entry);
      } else {
        rethrow;
      }
    }
  }

  Future<void> _reattachToNative(TorrentEntry entry) async {
    if (entry.magnetOrPath.isEmpty || entry.stagingDir.isEmpty) return;
    try {
      await Directory(entry.stagingDir).create(recursive: true);
      await _mc.invokeMethod<Map<dynamic, dynamic>>('startTorrent', {
        'id': entry.id,
        'title': entry.title,
        'magnetOrPath': entry.magnetOrPath,
        'stagingDir': entry.stagingDir,
        'allowedExtensions': entry.allowedExtensions.toList(),
        if (entry.selectedFileIndices != null)
          'selectedFileIndices': entry.selectedFileIndices,
      });
      entry.state = TorrentState.downloading;
      entry.error = null;
      await _persistEntries();
      notifyListeners();
    } catch (e) {
      debugPrint('[TorrentService] reattach ${entry.id} failed: $e');
      entry.state = TorrentState.paused;
      await _persistEntries();
      notifyListeners();
    }
  }

  /// Cancel and optionally delete staged files.
  Future<void> cancel(String id, {bool deleteFiles = true}) async {
    try {
      await _mc.invokeMethod<void>('cancelTorrent', {
        'id': id,
        'deleteFiles': deleteFiles,
      });
    } on PlatformException catch (e) {
      if (e.code != 'NOT_FOUND') rethrow;
    }
    if (deleteFiles) {
      final entry = _entries[id];
      if (entry != null) {
        try {
          await Directory(entry.stagingDir).delete(recursive: true);
        } catch (_) {}
      }
    }
    _entries.remove(id);
    await _persistEntries();
    notifyListeners();
  }

  /// Remove a completed/imported entry from history (no file deletion).
  Future<void> removeCompleted(String id) async {
    final entry = _entries[id];
    if (entry == null) return;
    if (entry.state == TorrentState.downloading ||
        entry.state == TorrentState.queued) {
      return; // use cancel() for active torrents
    }
    _entries.remove(id);
    await _persistEntries();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Initial intent (magnet: / .torrent launched from outside the app)
  // ---------------------------------------------------------------------------

  /// Returns the magnet URI or .torrent file path delivered via launch intent,
  /// if any.  Returns `null` when the app was not opened via a torrent intent.
  ///
  /// The returned map has keys `'value'` (String) and `'isFile'` (bool).
  Future<Map<String, dynamic>?> getInitialTorrentIntent() async {
    final raw = await _intentMc.invokeMethod<Map<dynamic, dynamic>>(
      'getInitialTorrentIntent',
    );
    if (raw == null) return null;
    return {
      'value': raw['value'] as String?,
      'isFile': raw['isFile'] as bool? ?? false,
      'openTorrents': raw['openTorrents'] as bool? ?? false,
    };
  }

  // ---------------------------------------------------------------------------
  // Staging directory
  // ---------------------------------------------------------------------------

  /// Creates `<appSupport>/torrent_staging/<id>/` with a `.nomedia` file and
  /// returns the absolute path.
  Future<String> _createStagingDir(String id) async {
    final appSupport = await getApplicationSupportDirectory();
    final stagingRoot = Directory('${appSupport.path}/torrent_staging/$id');
    await stagingRoot.create(recursive: true);
    final nomedia = File('${stagingRoot.path}/.nomedia');
    if (!nomedia.existsSync()) await nomedia.writeAsString('');
    return stagingRoot.path;
  }

  // ---------------------------------------------------------------------------
  // Atomic library import
  // ---------------------------------------------------------------------------

  /// Moves completed allowed media files from [stagingDirPath] into
  /// `<LocalBooksDir>/<SanitizedTitle>/`, downloads the cover if needed, and
  /// registers the book with [LocalLibraryService].
  ///
  /// Called automatically when the native engine emits a `completed` event.
  Future<void> _commitToLibrary(TorrentEntry entry) async {
    final sanitizedTitle = _sanitizeTitle(entry.title);

    // Determine the destination directory: use the same appSupport path
    // that LocalLibraryService uses for local imports.
    final appSupport = await getApplicationSupportDirectory();
    final destDir = Directory('${appSupport.path}/local_books/$sanitizedTitle');
    await destDir.create(recursive: true);

    final stagingDir = Directory(entry.stagingDir);
    if (!await stagingDir.exists()) {
      debugPrint('[TorrentService] staging dir missing for ${entry.id}');
      return;
    }

    // Collect allowed files from the staging tree.
    final filesToMove = <File>[];
    bool hasCoverFile = false;
    await for (final entity in stagingDir.list(recursive: true)) {
      if (entity is! File) continue;
      if (entity.path.endsWith('.nomedia')) continue;
      final name = entity.path.split(Platform.pathSeparator).last;
      final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
      if (entry.allowedExtensions.contains(ext)) {
        filesToMove.add(entity);
        if (defaultCoverExtensions.contains(ext)) hasCoverFile = true;
      }
    }

    if (filesToMove.isEmpty) {
      debugPrint('[TorrentService] no allowed files in staging for ${entry.id}');
      await _cleanStaging(entry.stagingDir);
      return;
    }

    // Move files atomically (rename within same fs; fallback to copy+delete).
    final movedPaths = <String>[];
    for (final file in filesToMove) {
      final name = file.path.split(Platform.pathSeparator).last;
      final dest = File('${destDir.path}/$name');
      try {
        await file.rename(dest.path);
      } catch (_) {
        // Cross-filesystem: copy then delete.
        await dest.writeAsBytes(await file.readAsBytes());
        await file.delete();
      }
      movedPaths.add(dest.path);
    }

    // Download the ABB cover as cover.jpg if no cover image came with the torrent.
    if (!hasCoverFile && entry.coverUrl != null && entry.coverUrl!.isNotEmpty) {
      try {
        final url = entry.coverUrl!.replaceFirst('http://', 'https://');
        final resp = await http
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
          final coverFile = File('${destDir.path}/cover.jpg');
          await coverFile.writeAsBytes(resp.bodyBytes);
        }
      } catch (e) {
        debugPrint('[TorrentService] cover download failed: $e');
      }
    }

    // Delete the now-empty staging directory.
    await _cleanStaging(entry.stagingDir);

    // Register the shared `local_books/` root folder once into "Local Books"
    // (never create a separate library or per-book folder entry).
    final localBooksRoot = Directory('${appSupport.path}/local_books').path;
    final libs = await LocalLibraryService.instance.getLocalLibraries();
    var localLib = libs
        .where((l) =>
            l['id'] == 'local_lib_device' ||
            (l['name'] as String?)?.toLowerCase() == 'local books')
        .firstOrNull;
    localLib ??= await LocalLibraryService.instance.addLocalFiles(
      filePaths: const [],
      libraryName: 'Local Books',
    );
    await LocalLibraryService.instance.addLocalFolder(
      name: (localLib['name'] as String?) ?? 'Local Books',
      folderPath: localBooksRoot,
      libraryId: localLib['id'] as String?,
    );

    entry.state = TorrentState.imported;
    await _persistEntries();
    notifyListeners();

    debugPrint('[TorrentService] imported "${entry.title}" → ${destDir.path}');
  }

  Future<void> _cleanStaging(String stagingDirPath) async {
    try {
      await Directory(stagingDirPath).delete(recursive: true);
    } catch (e) {
      debugPrint('[TorrentService] staging cleanup failed: $e');
    }
  }

  /// Removes any leftover staging directories that no longer belong to a
  /// persisted torrent entry (e.g. after a crash or interrupted cancel).
  Future<void> _cleanupOrphanedStaging() async {
    try {
      final appSupport = await getApplicationSupportDirectory();
      final stagingRoot = Directory('${appSupport.path}/torrent_staging');
      if (!await stagingRoot.exists()) return;
      final activeIds = _entries.keys.toSet();
      await for (final entity in stagingRoot.list()) {
        if (entity is! Directory) continue;
        final dirName = entity.path.split(Platform.pathSeparator).last;
        if (!activeIds.contains(dirName)) {
          await _cleanStaging(entity.path);
        }
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // EventChannel listener
  // ---------------------------------------------------------------------------

  void _attachEventChannel() {
    _eventSub = _ec
        .receiveBroadcastStream()
        .listen(_handleEvent, onError: _handleEventError);
  }

  void _handleEvent(dynamic rawEvent) {
    if (rawEvent is! Map) return;
    final event = Map<String, dynamic>.from(rawEvent);
    final type = event['type'] as String?;
    final id = event['id'] as String?;

    final entry = id != null ? _entries[id] : null;

    switch (type) {
      case 'progress':
        if (entry == null) return;
        entry.progress = (event['progress'] as num?)?.toDouble() ?? entry.progress;
        entry.downloadRate = (event['downloadRate'] as num?)?.toInt() ?? entry.downloadRate;
        entry.uploadRate = (event['uploadRate'] as num?)?.toInt() ?? entry.uploadRate;
        entry.numSeeds = (event['numSeeds'] as num?)?.toInt() ?? entry.numSeeds;
        entry.numPeers = (event['numPeers'] as num?)?.toInt() ?? entry.numPeers;
        entry.totalDone = (event['totalDone'] as num?)?.toInt() ?? entry.totalDone;
        entry.totalWanted = (event['totalWanted'] as num?)?.toInt() ?? entry.totalWanted;
        notifyListeners();

      case 'metadata':
        if (entry == null) return;
        final metaTitle = (event['title'] as String?)?.trim();
        if (metaTitle != null &&
            metaTitle.isNotEmpty &&
            (entry.title.isEmpty || entry.title == 'Untitled')) {
          entry.title = metaTitle;
          _persistEntries();
          notifyListeners();
        }

      case 'state':
        if (entry == null) return;
        final stateName = event['state'] as String?;
        if (stateName != null) {
          final newState = TorrentState.values.firstWhere(
            (s) => s.name == stateName,
            orElse: () => entry.state,
          );
          final err = event['error'] as String?;
          if (err != null) entry.error = err;
          if (entry.state != newState || err != null) {
            entry.state = newState;
            _persistEntries();
            notifyListeners();
          }
        }

      case 'completed':
        if (entry == null) return;
        entry.progress = 1.0;
        entry.state = TorrentState.completed;
        // Trigger atomic library import in the background.
        _commitToLibrary(entry).catchError((e) {
          debugPrint('[TorrentService] library import failed for $id: $e');
          entry.state = TorrentState.error;
          entry.error = 'Library import failed: $e';
          _persistEntries();
          notifyListeners();
        });
        notifyListeners();

      case 'error':
        if (entry == null) return;
        entry.state = TorrentState.error;
        entry.error = event['error'] as String?;
        _persistEntries();
        notifyListeners();

      case 'cancelled':
        if (entry != null) {
          _entries.remove(id);
          _persistEntries();
          notifyListeners();
        }
    }
  }

  void _handleEventError(dynamic error) {
    debugPrint('[TorrentService] event channel error: $error');
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  Future<void> _persistEntries() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = _entries.values.map((e) => e.toJson()).toList();
      await prefs.setString(_prefsKey, jsonEncode(list));
    } catch (e) {
      debugPrint('[TorrentService] persist failed: $e');
    }
  }

  Future<List<TorrentEntry>> _loadPersistedEntries() async {
    final toAutoResume = <TorrentEntry>[];
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return toAutoResume;
      final list = jsonDecode(raw) as List<dynamic>;
      for (final item in list) {
        final entry = TorrentEntry.fromJson(
          Map<String, dynamic>.from(item as Map),
        );
        _entries[entry.id] = entry;
        if (entry.state == TorrentState.downloading ||
            entry.state == TorrentState.queued) {
          toAutoResume.add(entry);
        }
      }
    } catch (e) {
      debugPrint('[TorrentService] load persisted entries failed: $e');
    }
    return toAutoResume;
  }

  Future<void> _persistWishlist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = _wishlist.values.map((e) => e.toJson()).toList();
      await prefs.setString(_wishlistPrefsKey, jsonEncode(list));
    } catch (e) {
      debugPrint('[TorrentService] persist wishlist failed: $e');
    }
  }

  Future<void> _loadWishlist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_wishlistPrefsKey);
      if (raw == null) return;
      final list = jsonDecode(raw) as List<dynamic>;
      for (final item in list) {
        final entry = TorrentWishlistItem.fromJson(
          Map<String, dynamic>.from(item as Map),
        );
        if (entry.id.isNotEmpty) _wishlist[entry.id] = entry;
      }
    } catch (e) {
      debugPrint('[TorrentService] load persisted wishlist failed: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // Wishlist cloud sync (Firestore, mirrors podcast_feed_service)
  // ---------------------------------------------------------------------------

  /// Merges the signed-in user's cloud wishlist into the local wishlist.
  ///
  /// Additive only: local entries always win; cloud entries are skipped when
  /// a local tombstone (a removal on this device) is at least as recent as the
  /// cloud write, so removed/cleared items never resurrect.  Runs without
  /// blocking local UI — callers fire it via `unawaited` on init/login.
  Future<void> mergeWishlistFromCloud({bool force = false}) async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null || uid.isEmpty) return;
    if (!force && _wishlistCloudSyncedUid == uid) return;
    _wishlistCloudSyncedUid = uid;

    try {
      final snapshot = await sync.firestore
          ?.collection('users')
          .doc(uid)
          .collection('torrent_wishlist')
          .get();
      if (snapshot == null) return;

      final cloudIds = <String>{};
      var changed = false;
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final rawId = data['id'] as String?;
        final id = (rawId != null && rawId.isNotEmpty) ? rawId : doc.id;
        if (id.isEmpty) continue;
        cloudIds.add(id);

        final removedAt = _wishlistTombstones[id];
        if (removedAt != null) {
          final updatedAt = _cloudWishlistUpdatedAt(data);
          if (updatedAt == null ||
              removedAt >= updatedAt.millisecondsSinceEpoch) {
            // Local removal wins — drop the stale cloud copy as well.
            unawaited(doc.reference.delete().catchError((_) {}));
            continue;
          }
        }

        final cloudItem = TorrentWishlistItem.fromJson({...data, 'id': id});
        final matches = _matchingWishlistIds(
          id: cloudItem.id,
          detailsLink: cloudItem.detailsLink,
          magnetUri: cloudItem.magnetUri,
          infoHash: cloudItem.infoHash,
        );
        if (matches.isEmpty) {
          _wishlist[id] = cloudItem;
          changed = true;
        }
      }

      // Push local-only entries up so a fresh cloud account picks them up.
      for (final item in _wishlist.values) {
        if (!cloudIds.contains(item.id)) {
          unawaited(_syncWishlistItemToCloud(item));
        }
      }

      if (changed) {
        await _persistWishlist();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[TorrentService] wishlist cloud merge failed: $e');
    }
  }

  Future<void> _syncWishlistItemToCloud(TorrentWishlistItem item) async {
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null || uid.isEmpty) return;
    try {
      final payload = item.toJson();
      payload['updatedAt'] = DateTime.now().toIso8601String();
      await sync.firestore
          ?.collection('users')
          .doc(uid)
          .collection('torrent_wishlist')
          .doc(sync.sanitizeDocId(item.id))
          .set(payload);
      await _clearWishlistTombstone(item.id);
    } catch (e) {
      debugPrint('[TorrentService] wishlist cloud sync failed for ${item.id}: $e');
    }
  }

  /// Deletes the cloud docs for [ids] and records local tombstones so the
  /// docs don't resurrect via a later merge while the deletes are pending.
  Future<void> _removeWishlistFromCloud(List<String> ids) async {
    if (ids.isEmpty) return;
    await _recordWishlistTombstones(ids);
    final sync = FirebaseSyncService.instance;
    final uid = sync.currentUid;
    if (!sync.isReady || uid == null || uid.isEmpty) return;
    final col = sync.firestore
        ?.collection('users')
        .doc(uid)
        .collection('torrent_wishlist');
    if (col == null) return;
    for (final id in ids) {
      try {
        await col.doc(sync.sanitizeDocId(id)).delete();
      } catch (_) {}
    }
  }

  DateTime? _cloudWishlistUpdatedAt(Map<String, dynamic> data) {
    final raw = data['updatedAt'];
    if (raw is Timestamp) return raw.toDate();
    if (raw is String) return DateTime.tryParse(raw);
    return null;
  }

  Future<void> _recordWishlistTombstones(Iterable<String> ids) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    var changed = false;
    for (final id in ids) {
      _wishlistTombstones[id] = now;
      changed = true;
    }
    if (changed) await _persistWishlistTombstones();
  }

  Future<void> _clearWishlistTombstone(String id) async {
    if (_wishlistTombstones.remove(id) == null) return;
    await _persistWishlistTombstones();
  }

  Future<void> _persistWishlistTombstones() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _wishlistTombstonesPrefsKey,
        jsonEncode(_wishlistTombstones),
      );
    } catch (_) {}
  }

  Future<void> _loadWishlistTombstones() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_wishlistTombstonesPrefsKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      _wishlistTombstones
        ..clear()
        ..addAll(map.map((k, v) => MapEntry(k, (v as num?)?.toInt() ?? 0)));
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /// Strips characters that are not safe in directory names.
  static String _sanitizeTitle(String title) {
    return title
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^\.+'), '_');
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    super.dispose();
  }
}
