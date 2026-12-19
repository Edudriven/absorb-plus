import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'achievements.dart';
import 'api_service.dart';
import 'direct_cloud_api_mixin.dart';
import 'direct_cloud_features.dart';
import 'direct_cloud_item_query.dart';
import 'download_service.dart';
import 'firebase_sync_service.dart';
import 'gdrive_media_proxy.dart';
import 'gdrive_metadata_parser.dart';
import 'local_library_service.dart';
import 'log_service.dart';
import 'metadata_override_service.dart';
import 'podcast_feed_service.dart';
import '../models/podcast_models.dart';
import 'player_settings.dart';
import 'server_backend.dart';
import 'server_notifications.dart';
import 'session_cache.dart';
import 'socket_service.dart';

/// Represents a folder or shortcut item in Google Drive for picking.
class GDriveFolderItem {
  final String id;
  final String name;
  final String targetFolderId;
  final bool isShortcut;
  final bool isShared;

  GDriveFolderItem({
    required this.id,
    required this.name,
    required this.targetFolderId,
    this.isShortcut = false,
    this.isShared = false,
  });
}

/// Tracks background metadata enrichment and scanning progress across libraries.
class EnrichmentProgress {
  final bool isScanning;
  final bool isEnriching;
  final String stage; // 'idle', 'scanning', 'audio', 'audible'
  final int done;
  final int total;
  final String? libraryId;

  const EnrichmentProgress({
    this.isScanning = false,
    this.isEnriching = false,
    this.stage = 'idle',
    this.done = 0,
    this.total = 0,
    this.libraryId,
  });

  bool get isActive => isScanning || isEnriching;
  bool get isMatching => stage == 'audible';

  String get displayLabel {
    if (isScanning) return 'Scanning ($done)';
    if (isMatching) return 'Matching $done/$total';
    if (isEnriching) return 'Enriching $done/$total';
    return '';
  }

  static const idle = EnrichmentProgress();
}

/// Represents a scanned audiobook item from Google Drive or Local Storage.
class GDriveBook {
  final String id;
  final String folderId;
  final String? rootFolderId;
  final String title;
  final String author;
  final String? narrator;
  final String? description;
  final String? publishedYear;
  final String? publisher;
  final String? series;
  final String? seriesPart;
  final List<String> genres;
  final String? asin;
  final String? coverFileId;
  final List<GDriveTrack> tracks;
  final List<Map<String, dynamic>> chapters;
  final double duration;
  final DateTime addedAt;
  final bool isLocal;
  final String? localPath;
  final bool isEnriched;
  final bool editedByUser;
  final String? fingerprint;
  final bool isDeviceOnly;
  final DateTime? cloudModifiedTime;
  final Map<String, dynamic>? ebookFile;

  GDriveBook({
    required this.id,
    required this.folderId,
    this.rootFolderId,
    required this.title,
    required this.author,
    this.narrator,
    this.description,
    this.publishedYear,
    this.publisher,
    this.series,
    this.seriesPart,
    this.genres = const [],
    this.asin,
    this.coverFileId,
    required this.tracks,
    this.chapters = const [],
    this.duration = 0.0,
    required this.addedAt,
    this.isLocal = false,
    this.localPath,
    this.isEnriched = false,
    this.editedByUser = false,
    this.fingerprint,
    this.isDeviceOnly = false,
    this.cloudModifiedTime,
    this.ebookFile,
  });

  String computeFingerprint() {
    final ids = tracks.map((t) => t.isLocal ? (t.localPath ?? t.filename) : t.fileId).join(',');
    final totalSize = tracks.fold<int>(0, (sum, t) => sum + t.size);
    return '${tracks.length}:$ids:$totalSize';
  }

  String? get coverUrl {
    final overrideCover = MetadataOverrideService().coverUrlFor(id);
    if (overrideCover != null && overrideCover.isNotEmpty) return overrideCover;
    if (isLocal && coverFileId != null) return coverFileId!;
    if (coverFileId != null) return GDriveMediaProxy.instance.urlForFile(coverFileId!);
    if (tracks.isNotEmpty && !isLocal) {
      return GDriveMediaProxy.instance.urlForCover(tracks.first.fileId);
    }
    return null;
  }

  GDriveBook copyWith({
    String? id,
    String? folderId,
    String? rootFolderId,
    String? title,
    String? author,
    String? narrator,
    String? description,
    String? publishedYear,
    String? publisher,
    String? series,
    String? seriesPart,
    List<String>? genres,
    String? asin,
    String? coverFileId,
    List<GDriveTrack>? tracks,
    List<Map<String, dynamic>>? chapters,
    double? duration,
    DateTime? addedAt,
    bool? isLocal,
    String? localPath,
    bool? isEnriched,
    bool? editedByUser,
    String? fingerprint,
    bool? isDeviceOnly,
    DateTime? cloudModifiedTime,
    Map<String, dynamic>? ebookFile,
    bool clearSeries = false,
  }) {
    return GDriveBook(
      id: id ?? this.id,
      folderId: folderId ?? this.folderId,
      rootFolderId: rootFolderId ?? this.rootFolderId,
      title: title ?? this.title,
      author: author ?? this.author,
      narrator: narrator ?? this.narrator,
      description: description ?? this.description,
      publishedYear: publishedYear ?? this.publishedYear,
      publisher: publisher ?? this.publisher,
      series: clearSeries ? null : (series ?? this.series),
      seriesPart: clearSeries ? null : (seriesPart ?? this.seriesPart),
      genres: genres ?? this.genres,
      asin: asin ?? this.asin,
      coverFileId: coverFileId ?? this.coverFileId,
      tracks: tracks ?? this.tracks,
      chapters: chapters ?? this.chapters,
      duration: duration ?? this.duration,
      addedAt: addedAt ?? this.addedAt,
      isLocal: isLocal ?? this.isLocal,
      localPath: localPath ?? this.localPath,
      isEnriched: isEnriched ?? this.isEnriched,
      editedByUser: editedByUser ?? this.editedByUser,
      fingerprint: fingerprint ?? this.fingerprint,
      isDeviceOnly: isDeviceOnly ?? this.isDeviceOnly,
      cloudModifiedTime: cloudModifiedTime ?? this.cloudModifiedTime,
      ebookFile: ebookFile ?? this.ebookFile,
    );
  }

  Map<String, dynamic> toAbsItem(String libraryId) {
    final overrideCover = MetadataOverrideService().coverUrlFor(id);
    final totalSize = tracks.fold<int>(0, (sum, t) => sum + t.size);
    var cumulativeOffset = 0.0;
    final absTracks = <Map<String, dynamic>>[];
    for (final t in tracks) {
      absTracks.add(t.toAbsAudioTrack(startOffset: cumulativeOffset));
      cumulativeOffset += t.duration;
    }
    final effDuration = duration > 0 ? duration : cumulativeOffset;

    final coverPath = (overrideCover != null && overrideCover.isNotEmpty)
        ? overrideCover
        : (isLocal && coverFileId != null
            ? coverFileId!
            : (coverFileId != null
                ? GDriveMediaProxy.instance.urlForFile(coverFileId!)
                : (tracks.isNotEmpty
                    ? (isLocal ? null : GDriveMediaProxy.instance.urlForCover(tracks.first.fileId))
                    : null)));

    final item = <String, dynamic>{
      'id': id,
      'ino': id,
      'libraryId': libraryId,
      'mediaType': 'book',
      'isLocal': isLocal,
      'isDeviceOnly': isDeviceOnly,
      if (localPath != null) 'localPath': localPath,
      'addedAt': addedAt.millisecondsSinceEpoch,
      'media': {
        'coverPath': coverPath,
        'metadata': {
          'title': title,
          'authorName': author,
          'authors': (author.isNotEmpty)
              ? GDriveApiService._splitNames(author)
                  .map((a) => {
                        'id': 'author_${base64Url.encode(utf8.encode(a))}',
                        'name': a,
                      })
                  .toList()
              : const [],
          'narratorName': narrator ?? '',
          'description': description ?? '',
          'publishedYear': publishedYear ?? '',
          'publisher': publisher ?? '',
          'asin': asin ?? '',
          'genres': genres,
          'series': () {
            final norm = _normalizeSeries(series, seriesPart);
            if (norm.name == null || norm.name!.isEmpty) return const <Map<String, dynamic>>[];
            return [
              {
                'id': 'series_${base64Url.encode(utf8.encode(norm.name!))}',
                'name': norm.name,
                'sequence': norm.sequence ?? '',
              }
            ];
          }(),
        },
        'audioFiles': tracks.map((t) => t.toAbsAudioFile()).toList(),
        'tracks': absTracks,
        'chapters': chapters,
        'duration': effDuration,
        'size': totalSize,
        'numAudioFiles': tracks.length,
        if (ebookFile != null) 'ebookFile': ebookFile,
      },
    };

    if (overrideCover != null && overrideCover.isNotEmpty) {
      item['_localCoverUrl'] = overrideCover;
    } else if (isLocal && coverPath != null) {
      item['_localCoverUrl'] = coverPath;
    }

    return item;
  }

  static ({String? name, String? sequence}) _normalizeSeries(
    String? rawSeries,
    String? rawSeq,
  ) {
    if (rawSeries == null) return (name: null, sequence: rawSeq);
    var name = rawSeries.trim();
    if (name.isEmpty) return (name: null, sequence: null);
    var seq = rawSeq?.trim();
    if (seq != null && seq.isEmpty) seq = null;
    final hashMatch = RegExp(r'^(.*?)\s*#\s*([\d.]+)\s*$').firstMatch(name);
    if (hashMatch != null) {
      final clean = hashMatch.group(1)?.trim() ?? '';
      final extracted = hashMatch.group(2)?.trim();
      if (clean.isNotEmpty) name = clean;
      seq ??= extracted;
    }
    if (seq != null && name.endsWith('#$seq')) {
      name = name.substring(0, name.length - seq.length - 1).trim();
    }
    return (name: name, sequence: seq);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'folderId': folderId,
        if (rootFolderId != null) 'rootFolderId': rootFolderId,
        'title': title,
        'author': author,
        'narrator': narrator,
        'description': description,
        'publishedYear': publishedYear,
        'publisher': publisher,
        'series': series,
        'seriesPart': seriesPart,
        'genres': genres,
        'asin': asin,
        'coverFileId': coverFileId,
        'tracks': tracks.map((t) => t.toJson()).toList(),
        'chapters': chapters,
        'duration': duration,
        'addedAt': addedAt.toIso8601String(),
        'isLocal': isLocal,
        if (localPath != null) 'localPath': localPath,
        'isEnriched': isEnriched,
        'editedByUser': editedByUser,
        if (fingerprint != null) 'fingerprint': fingerprint,
        'isDeviceOnly': isDeviceOnly,
        if (cloudModifiedTime != null)
          'cloudModifiedTime': cloudModifiedTime!.toIso8601String(),
        if (ebookFile != null) 'ebookFile': ebookFile,
      };

  factory GDriveBook.fromJson(Map<String, dynamic> json) {
    return GDriveBook(
      id: json['id'] as String,
      folderId: json['folderId'] as String,
      rootFolderId: json['rootFolderId'] as String?,
      title: json['title'] as String,
      author: json['author'] as String,
      narrator: json['narrator'] as String?,
      description: json['description'] as String?,
      publishedYear: json['publishedYear'] as String?,
      publisher: json['publisher'] as String?,
      series: json['series'] as String?,
      seriesPart: json['seriesPart'] as String?,
      genres: (json['genres'] as List<dynamic>?)?.cast<String>() ?? const [],
      asin: json['asin'] as String?,
      coverFileId: json['coverFileId'] as String?,
      tracks: (json['tracks'] as List<dynamic>? ?? [])
          .map((t) => GDriveTrack.fromJson(t as Map<String, dynamic>))
          .toList(),
      chapters: (json['chapters'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>(),
      duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
      addedAt: json['addedAt'] != null
          ? DateTime.tryParse(json['addedAt'] as String) ?? DateTime.now()
          : DateTime.now(),
      isLocal: json['isLocal'] as bool? ?? false,
      localPath: json['localPath'] as String?,
      isEnriched: json['isEnriched'] as bool? ?? false,
      editedByUser: json['editedByUser'] as bool? ?? false,
      fingerprint: json['fingerprint'] as String?,
      isDeviceOnly: json['isDeviceOnly'] as bool? ?? false,
      cloudModifiedTime: json['cloudModifiedTime'] != null
          ? DateTime.tryParse(json['cloudModifiedTime'] as String)
          : null,
      ebookFile: json['ebookFile'] != null
          ? Map<String, dynamic>.from(json['ebookFile'] as Map)
          : null,
    );
  }
}

class GDriveTrack {
  final int index;
  final String fileId;
  final String filename;
  final String mimeType;
  final double duration;
  final int size;
  final int? trackNumber;
  final int? discNumber;
  final String? title;
  final bool isLocal;
  final String? localPath;

  GDriveTrack({
    required this.index,
    required this.fileId,
    required this.filename,
    required this.mimeType,
    this.duration = 0.0,
    this.size = 0,
    this.trackNumber,
    this.discNumber,
    this.title,
    this.isLocal = false,
    this.localPath,
  });

  GDriveTrack copyWith({
    int? index,
    String? fileId,
    String? filename,
    String? mimeType,
    double? duration,
    int? size,
    int? trackNumber,
    int? discNumber,
    String? title,
    bool? isLocal,
    String? localPath,
  }) =>
      GDriveTrack(
        index: index ?? this.index,
        fileId: fileId ?? this.fileId,
        filename: filename ?? this.filename,
        mimeType: mimeType ?? this.mimeType,
        duration: duration ?? this.duration,
        size: size ?? this.size,
        trackNumber: trackNumber ?? this.trackNumber,
        discNumber: discNumber ?? this.discNumber,
        title: title ?? this.title,
        isLocal: isLocal ?? this.isLocal,
        localPath: localPath ?? this.localPath,
      );

  Map<String, dynamic> toAbsAudioFile() => {
        'index': index,
        'ino': fileId,
        'metadata': {
          'filename': filename,
          'ext': filename.contains('.') ? '.${filename.split('.').last}' : '',
          'size': size,
        },
        'mimeType': mimeType,
        'duration': duration,
        'size': size,
      };

  Map<String, dynamic> toAbsAudioTrack({double startOffset = 0.0}) => {
        'index': index,
        'startOffset': startOffset,
        'duration': duration,
        'title': (title != null && title!.isNotEmpty) ? title! : filename,
        'contentUrl': isLocal && localPath != null
            ? localPath!
            : GDriveMediaProxy.instance.urlForFile(fileId, filename: filename),
        'mimeType': mimeType,
      };

  Map<String, dynamic> toJson() => {
        'index': index,
        'fileId': fileId,
        'filename': filename,
        'mimeType': mimeType,
        'duration': duration,
        'size': size,
        if (trackNumber != null) 'trackNumber': trackNumber,
        if (discNumber != null) 'discNumber': discNumber,
        if (title != null && title!.isNotEmpty) 'title': title,
        'isLocal': isLocal,
        if (localPath != null) 'localPath': localPath,
      };

  factory GDriveTrack.fromJson(Map<String, dynamic> json) => GDriveTrack(
        index: json['index'] as int? ?? 1,
        fileId: json['fileId'] as String,
        filename: json['filename'] as String,
        mimeType: json['mimeType'] as String? ?? 'audio/mpeg',
        duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
        size: (json['size'] as num?)?.toInt() ?? 0,
        trackNumber: json['trackNumber'] as int?,
        discNumber: json['discNumber'] as int?,
        title: json['title'] as String?,
        isLocal: json['isLocal'] as bool? ?? false,
        localPath: json['localPath'] as String?,
      );
}

class _SafeMetadata {
  final String? title;
  final String? author;
  final String? narrator;
  final String? description;
  final String? publishedYear;
  final String? publisher;
  final String? series;
  final String? seriesPart;
  final List<String> genres;
  final String? asin;
  final double duration;
  final List<Map<String, dynamic>> chapters;

  const _SafeMetadata({
    this.title,
    this.author,
    this.narrator,
    this.description,
    this.publishedYear,
    this.publisher,
    this.series,
    this.seriesPart,
    this.genres = const [],
    this.asin,
    this.duration = 0.0,
    this.chapters = const [],
  });
}

/// ApiService implementation for Google Drive.
class GDriveApiService extends ApiService
    with DirectCloudApiMixin
    implements GDriveTokenSource {
  static const String driveScope =
      'https://www.googleapis.com/auth/drive.readonly';
  static GoogleSignInAccount? _currentUser;

  static const String libraryId = 'gdrive_audiobooks';
  static const String _progressKeyPrefix = 'gdrive_progress_';
  @override
  String get progressKeyPrefix => _progressKeyPrefix;
  @override
  String get bookmarkKeyPrefix => 'gdrive_bookmarks_';
  static const String _statsDaysKey = 'gdrive_stats_days';
  static const String _statsTotalKey = 'gdrive_stats_total';
  static const String _statsItemsKey = 'gdrive_stats_items';
  static const String _statsSessionsKey = 'gdrive_stats_sessions';
  static GDriveApiService? currentInstance;

  GDriveApiService({
    required super.baseUrl,
    required super.token,
    super.refreshToken,
    super.isLegacyToken,
    super.customHeaders,
    super.onTokensRefreshed,
    super.loadPersistedTokens,
    super.onAuthExpired,
    super.httpClient,
  }) {
    currentInstance = this;
    GDriveMediaProxy.instance.attach(this);
    GDriveMediaProxy.instance.coverUrlResolver = (id) => getCoverUrl(id);
    GDriveMediaProxy.instance.siblingTracksResolver = (fId) {
      final book = findBookForTrack(fId);
      return book?.tracks.map((t) => t.fileId).toList() ?? const [];
    };
    unawaited(GDriveMediaProxy.instance.ensureRunning());
    unawaited(_warmCacheAndResumeEnrichment());
  }

  static Future<void> _warmCacheFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedRemoved = prefs.getStringList('gdrive_removed_books');
      if (savedRemoved != null) {
        _locallyRemovedBookIds.addAll(savedRemoved);
      }
      final libs = await loadSavedLibraries();
      for (final lib in libs) {
        final libId = lib['id'] as String;
        if (!_cachedBooksByLibrary.containsKey(libId)) {
          final cachedJson = prefs.getString('gdrive_cached_books_$libId');
          if (cachedJson != null) {
            final list = (jsonDecode(cachedJson) as List<dynamic>)
                .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
                .toList();
            list.removeWhere((b) => _locallyRemovedBookIds.contains(b.id));
            _cachedBooksByLibrary[libId] = list;
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _warmCacheAndResumeEnrichment() async {
    try {
      await _warmCacheFromPrefs();
      for (final entry in _cachedBooksByLibrary.entries) {
        final libId = entry.key;
        final list = entry.value;
        if (list.isNotEmpty) {
          final prefs = await SharedPreferences.getInstance();
          final isScanComplete = prefs.getBool('gdrive_scan_completed_$libId') ?? false;
          if (!isScanComplete) continue; // Let the resumed scan finish before enriching.
          final unenriched = list.where((b) => !b.isEnriched).toList();
          if (unenriched.isNotEmpty && !_enrichingLibraries.contains(libId) && !_scanningLibraries.contains(libId)) {
            _enrichBooksInBackground(libId, list);
          }
        }
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error warming cache and resuming enrichment: $e');
    }
  }

  @override
  ServerBackend get backend => ServerBackend.gdrive;

  static final GoogleSignIn _googleSignIn = GoogleSignIn(
    scopes: const [
      driveScope,
      'https://www.googleapis.com/auth/drive.file',
    ],
  );

  static GoogleSignInAccount? get currentUser => _currentUser;
  static final ValueNotifier<String?> photoUrlNotifier = ValueNotifier<String?>(null);

  static void _cacheGoogleUserMeta(GoogleSignInAccount user, GoogleSignInAuthentication auth) {
    final photoUrl = user.photoUrl;
    if (photoUrl != null && photoUrl.isNotEmpty) {
      photoUrlNotifier.value = photoUrl;
      unawaited(SharedPreferences.getInstance().then((p) {
        if ((p.getString('gdrive_photo_url') ?? '') != photoUrl) {
          p.setString('gdrive_photo_url', photoUrl);
        }
      }));
    }
    unawaited(FirebaseSyncService.instance.signInWithGoogleTokens(
      idToken: auth.idToken,
      accessToken: auth.accessToken,
    ));
  }

  static Future<GoogleSignInAccount?> signIn() async {
    try {
      final account = await _googleSignIn.signIn();
      _currentUser = account;
      return account;
    } catch (e) {
      debugPrint('[GDriveAPI] signIn error: $e');
      rethrow;
    }
  }

  static Future<void> signOut() async {
    try {
      await _googleSignIn.signOut();
    } catch (e) {
      debugPrint('[GDriveAPI] signOut error: $e');
    }
    _currentUser = null;
    photoUrlNotifier.value = null;
  }

  static Future<String?> getAccessTokenForAccount(
      GoogleSignInAccount account) async {
    try {
      final auth = await account.authentication;
      return auth.accessToken;
    } catch (e) {
      debugPrint('[GDriveAPI] getAccessToken error: $e');
      return null;
    }
  }

  // ─── GDriveTokenSource ─────────────────────────────────────────────

  @override
  Future<String?> currentAccessToken() async {
    try {
      final user = _currentUser ?? await _googleSignIn.signInSilently();
      if (user != null) {
        _currentUser = user;
        final auth = await user.authentication;
        _cacheGoogleUserMeta(user, auth);
        if (auth.accessToken != null) return auth.accessToken;
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error getting current access token: $e');
    }
    return token.isNotEmpty ? token : null;
  }

  @override
  Future<String?> tokenAfterRejection() async {
    try {
      final user = _currentUser ?? await _googleSignIn.signInSilently();
      if (user != null) {
        _currentUser = user;
        await user.clearAuthCache();
        final auth = await user.authentication;
        return auth.accessToken;
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Failed to refresh Google OAuth token: $e');
    }
    return null;
  }

  @override
  Future<void> ensureMediaReady() async {
    GDriveMediaProxy.instance.attach(this);
    await GDriveMediaProxy.instance.ensureRunning();
  }

  // ─── Static Folder & Shortcut Discovery ─────────────────────────────

  static Future<String?> currentUserAccessToken() async {
    try {
      final user = _currentUser ?? await _googleSignIn.signInSilently();
      if (user != null) {
        _currentUser = user;
        final auth = await user.authentication;
        _cacheGoogleUserMeta(user, auth);
        return auth.accessToken;
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error getting user access token: $e');
    }
    return null;
  }

  /// Lists folders and shortcuts accessible by the user.
  /// If [parentId] is null: lists root folders, root shortcuts, and shared-with-me folders.
  /// If [parentId] is provided: lists children folders and shortcuts under that parent.
  static Future<List<GDriveFolderItem>> listDriveFolders({
    String? parentId,
    String? authToken,
  }) async {
    final token = authToken ?? await currentUserAccessToken();
    if (token == null || token.isEmpty) return [];

    final client = http.Client();
    final headers = {'Authorization': 'Bearer $token'};
    final items = <GDriveFolderItem>[];
    final seenTargetIds = <String>{};

    try {
      if (parentId == null) {
        final qMy =
            "'root' in parents and (mimeType = 'application/vnd.google-apps.folder' or mimeType = 'application/vnd.google-apps.shortcut') and trashed = false";
        final qShared =
            "sharedWithMe = true and (mimeType = 'application/vnd.google-apps.folder' or mimeType = 'application/vnd.google-apps.shortcut') and trashed = false";

        final results = await Future.wait([
          _fetchFolderQuery(client, headers, qMy, isShared: false),
          _fetchFolderQuery(client, headers, qShared, isShared: true),
        ]);

        for (final list in results) {
          for (final item in list) {
            if (seenTargetIds.add(item.targetFolderId)) {
              items.add(item);
            }
          }
        }
      } else {
        final q =
            "'$parentId' in parents and (mimeType = 'application/vnd.google-apps.folder' or mimeType = 'application/vnd.google-apps.shortcut') and trashed = false";
        final list = await _fetchFolderQuery(client, headers, q, isShared: false);
        for (final item in list) {
          if (seenTargetIds.add(item.targetFolderId)) {
            items.add(item);
          }
        }
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error listing drive folders: $e');
    } finally {
      client.close();
    }

    items.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return items;
  }

  static Future<List<GDriveFolderItem>> _fetchFolderQuery(
    http.Client client,
    Map<String, String> headers,
    String query, {
    required bool isShared,
  }) async {
    final list = <GDriveFolderItem>[];
    String? pageToken;
    try {
      do {
        final queryParams = <String, String>{
          'q': query,
          'fields': 'nextPageToken,files(id,name,mimeType,shortcutDetails,sharedWithMeTime)',
          'supportsAllDrives': 'true',
          'includeItemsFromAllDrives': 'true',
          'pageSize': '100',
        };
        if (pageToken != null && pageToken.isNotEmpty) {
          queryParams['pageToken'] = pageToken;
        }
        final url = Uri.https('www.googleapis.com', '/drive/v3/files', queryParams);
        final res = await client.get(url, headers: headers);
        if (res.statusCode == 200) {
          final data = jsonDecode(res.body);
          final files = data['files'] as List<dynamic>? ?? [];
          for (final f in files) {
            final id = f['id'] as String;
            final name = f['name'] as String? ?? 'Untitled';
            final mime = f['mimeType'] as String? ?? '';
            final isShortcut = mime == 'application/vnd.google-apps.shortcut';
            final shortcutDetails = f['shortcutDetails'] as Map<String, dynamic>?;
            final targetMime = shortcutDetails?['targetMimeType'] as String?;
            final targetId = shortcutDetails?['targetId'] as String?;

            if (isShortcut && targetMime != 'application/vnd.google-apps.folder') {
              continue;
            }

            list.add(
              GDriveFolderItem(
                id: id,
                name: name,
                targetFolderId: isShortcut ? (targetId ?? id) : id,
                isShortcut: isShortcut,
                isShared: isShared || f['sharedWithMeTime'] != null,
              ),
            );
          }
          pageToken = data['nextPageToken'] as String?;
          if (list.length >= 500) break;
        } else {
          break;
        }
      } while (pageToken != null && pageToken.isNotEmpty);
    } catch (e) {
      debugPrint('[GDriveAPI] _fetchFolderQuery failed: $e');
    }
    return list;
  }

  /// Resolves any folder ID or Google Drive URL (including shortcut resolution).
  static Future<GDriveFolderItem?> resolveFolderOrShortcut(
    String input, {
    String? authToken,
  }) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;

    String folderId = trimmed;
    final urlMatch = RegExp(r'/folders/([a-zA-Z0-9_-]+)').firstMatch(trimmed);
    if (urlMatch != null) {
      folderId = urlMatch.group(1)!;
    } else if (trimmed.contains('id=')) {
      final idMatch = RegExp(r'[?&]id=([a-zA-Z0-9_-]+)').firstMatch(trimmed);
      if (idMatch != null) folderId = idMatch.group(1)!;
    }

    final token = authToken ?? await currentUserAccessToken();
    if (token == null || token.isEmpty) return null;

    final client = http.Client();
    try {
      final url = Uri.parse(
        'https://www.googleapis.com/drive/v3/files/$folderId?'
        'fields=id,name,mimeType,shortcutDetails&supportsAllDrives=true',
      );
      final res =
          await client.get(url, headers: {'Authorization': 'Bearer $token'});
      if (res.statusCode == 200) {
        final f = jsonDecode(res.body) as Map<String, dynamic>;
        final id = f['id'] as String;
        final name = f['name'] as String? ?? 'Audiobooks';
        final mime = f['mimeType'] as String? ?? '';
        final isShortcut = mime == 'application/vnd.google-apps.shortcut';
        final shortcutDetails = f['shortcutDetails'] as Map<String, dynamic>?;
        final targetId = shortcutDetails?['targetId'] as String? ?? id;

        return GDriveFolderItem(
          id: id,
          name: name,
          targetFolderId: targetId,
          isShortcut: isShortcut,
        );
      }
    } catch (e) {
      debugPrint('[GDriveAPI] resolveFolderOrShortcut error: $e');
    } finally {
      client.close();
    }
    return null;
  }

  // ─── Multi-Library Storage & Endpoints ──────────────────────────────

  static const String _librariesPrefsKey = 'gdrive_saved_libraries';
  static const String allLibrariesId = 'all_libraries';
  static final Map<String, List<GDriveBook>> _cachedBooksByLibrary = {};
  static final Set<String> _scanningLibraries = {};
  @override
  bool isLibraryScanning(String libraryId) => _scanningLibraries.contains(libraryId);
  static final Set<String> _pendingRescanLibraries = {};
  static final Set<String> _cancelledScanLibraryIds = {};
  static final Set<String> _locallyRemovedBookIds = {};
  static final Map<String, List<GDriveBook>> _rediscoveredBooksByLibrary = {};
  static final ValueNotifier<Map<String, List<GDriveBook>>> rediscoveredBooksNotifier =
      ValueNotifier({});
  static VoidCallback? onLibraryBooksUpdated;
  static void Function(Map<String, dynamic>)? onProgressUpdated;
  static final ValueNotifier<EnrichmentProgress> enrichmentNotifier =
      ValueNotifier(EnrichmentProgress.idle);
  static final ValueNotifier<String?> onBookUpdatedNotifier = ValueNotifier(null);

  static Future<String?> _saveLocalCoverBytes(String bookId, Uint8List bytes) async {
    try {
      final appDocDir = await getApplicationDocumentsDirectory();
      final coversDir = Directory('${appDocDir.path}/local_covers');
      if (!await coversDir.exists()) {
        await coversDir.create(recursive: true);
      }
      final file = File('${coversDir.path}/cover_$bookId.jpg');
      await file.writeAsBytes(bytes);
      return file.path;
    } catch (e) {
      debugPrint('[GDriveAPI] Error saving local cover: $e');
      return null;
    }
  }

  static List<GDriveBook> getRediscoveredBooks(String libraryId) {
    return _rediscoveredBooksByLibrary[libraryId] ?? const [];
  }

  static bool isBookInCachedLibrary(String libraryId, String itemId) {
    return _cachedBooksByLibrary[libraryId]?.any((b) => b.id == itemId) ?? false;
  }

  static Future<void> dismissRediscoveredBooks(String libraryId, [List<String>? bookIds]) async {
    if (bookIds == null) {
      _rediscoveredBooksByLibrary.remove(libraryId);
    } else {
      final list = _rediscoveredBooksByLibrary[libraryId];
      if (list != null) {
        list.removeWhere((b) => bookIds.contains(b.id));
        if (list.isEmpty) {
          _rediscoveredBooksByLibrary.remove(libraryId);
        }
      }
    }
    rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);
  }

  /// Updates rediscovered removed books for a local device library so the
  /// LibraryScreen pill offers to restore them just like cloud libraries.
  static void setLocalRediscoveredBooks(
    String libraryId,
    List<Map<String, dynamic>> rawBooks,
  ) {
    if (rawBooks.isEmpty) {
      _rediscoveredBooksByLibrary.remove(libraryId);
    } else {
      _rediscoveredBooksByLibrary[libraryId] = rawBooks
          .map<GDriveBook>((b) {
            final media = b['media'] as Map?;
            final meta = media?['metadata'] as Map?;
            return GDriveBook(
              id: b['id'] as String? ?? '',
              folderId: '',
              rootFolderId: libraryId,
              title: (meta?['title'] as String?) ?? 'Unknown',
              author: (meta?['authorName'] as String?) ?? '',
              tracks: const [],
              addedAt: DateTime.now(),
              isLocal: true,
            );
          })
          .where((b) => b.id.isNotEmpty)
          .toList();
    }
    rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);
  }

  static Future<void> restoreRemovedBooks(String libraryId, List<String> bookIds) async {
    if (bookIds.isEmpty) return;
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.restoreRemovedBooks(libraryId, bookIds);
      final list = _rediscoveredBooksByLibrary[libraryId];
      if (list != null) {
        list.removeWhere((b) => bookIds.contains(b.id));
        if (list.isEmpty) _rediscoveredBooksByLibrary.remove(libraryId);
      }
      rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final toRestore = <GDriveBook>[];
    final list = _rediscoveredBooksByLibrary[libraryId] ?? [];
    for (final id in bookIds) {
      _locallyRemovedBookIds.remove(id);
      final book = list.where((b) => b.id == id).firstOrNull;
      if (book != null) {
        toRestore.add(book);
      }
    }
    await prefs.setStringList('gdrive_removed_books', _locallyRemovedBookIds.toList());

    final current = _cachedBooksByLibrary[libraryId] ?? <GDriveBook>[];
    for (final b in toRestore) {
      if (!current.any((existing) => existing.id == b.id)) {
        current.add(b);
      }
    }
    _cachedBooksByLibrary[libraryId] = current;
    final cacheKey = 'gdrive_cached_books_$libraryId';
    await prefs.setString(cacheKey, jsonEncode(current.map((b) => b.toJson()).toList()));

    list.removeWhere((b) => bookIds.contains(b.id));
    if (list.isEmpty) {
      _rediscoveredBooksByLibrary.remove(libraryId);
    }
    rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);

    onLibraryBooksUpdated?.call();
  }

  static String _trackChapterTitle(GDriveTrack t, int index) {
    if (t.title != null && t.title!.trim().isNotEmpty) {
      return t.title!.trim();
    }
    final base = t.filename.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '').trim();
    return base.isNotEmpty ? base : 'Track ${index + 1}';
  }

  static GDriveBook? findBook(String bookId) {
    for (final books in _cachedBooksByLibrary.values) {
      for (final b in books) {
        if (b.id == bookId) return b;
      }
    }
    return null;
  }

  static GDriveBook? findBookForTrack(String fileId) {
    for (final books in _cachedBooksByLibrary.values) {
      for (final b in books) {
        if (b.tracks.any((t) => t.fileId == fileId)) {
          return b;
        }
      }
    }
    return null;
  }

  static List<String> _splitNames(String raw) {
    if (raw.isEmpty) return const [];
    return raw
        .split(RegExp(r'\s*(?:,|&|/|\band\b)\s*', caseSensitive: false))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s.toLowerCase() != 'unknown author')
        .toList();
  }

  static String _cleanMultipartTitle(String title) {
    var t = title
        .replaceAll(RegExp(r'\s*[-–—:]*\s*(?:part|pt|disc|cd|disk|vol|volume|episode|ch|chapter)\s*\d+.*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s*\((?:part|pt|disc|cd|disk|vol|volume|episode|ch|chapter)\s*\d+[^)]*\)', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s*\[(?:part|pt|disc|cd|disk|vol|volume|episode|ch|chapter)\s*\d+[^\]]*\]', caseSensitive: false), '')
        .trim();
    return t.isNotEmpty ? t : title;
  }

  static bool _isGarbled(String? s) {
    if (s == null || s.trim().isEmpty) return false;
    if (s.contains('\x00') || s.contains('\uFFFD')) return true;
    int controlChars = 0;
    for (final cu in s.codeUnits) {
      if (cu < 32 && cu != 10 && cu != 13) controlChars++;
    }
    if (controlChars > 0 && (controlChars / s.length) > 0.05) return true;
    return false;
  }

  static String _recoverGarbledTitle(
    String rawTitle,
    List<GDriveTrack> tracks,
    String defaultName,
  ) {
    final stripped =
        rawTitle.replaceAll(RegExp(r'[\x00\uFFFD\uFEFF]'), '').trim();
    if (stripped.length >= 3 && !_isGarbled(stripped)) {
      return stripped;
    }
    if (tracks.isNotEmpty) {
      final fname = tracks.first.filename
          .replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '')
          .replaceAll(RegExp(r'^[0-9]+[-_\s]*'), '')
          .trim();
      if (fname.isNotEmpty && !_isGarbled(fname)) {
        return _cleanMultipartTitle(fname);
      }
    }
    final cleanDefault =
        defaultName.replaceAll(RegExp(r'[\x00\uFFFD\uFEFF]'), '').trim();
    if (cleanDefault.isNotEmpty && !_isGarbled(cleanDefault)) {
      return cleanDefault;
    }
    return rawTitle;
  }

  static bool _isGenericTrackTitle(String s) {
    final low = s.toLowerCase().trim();
    if (low.isEmpty || low == 'audiobook' || low == 'opening credits' || low == 'closing credits') {
      return true;
    }
    if (RegExp(r'^(?:chapter|part|track|episode|cd|disc|disk|pt|vol|volume|section)\s*\d+.*$', caseSensitive: false).hasMatch(low)) {
      return true;
    }
    if (RegExp(r'^\d+[\s._-]*$').hasMatch(low)) {
      return true;
    }
    return false;
  }

  static String _normalizeSeriesName(String s) {
    var name = s.trim();
    name = name.replaceAll(RegExp(r'\s*[,:]*\s*(?:book|bk|volume|vol|part|pt|#)\s*\d+.*$', caseSensitive: false), '');
    name = name.replaceAll(RegExp(r'\s*\((?:series|audiobook|book\s*\d+)\)', caseSensitive: false), '');
    name = name.replaceAll(RegExp(r'\s+series$', caseSensitive: false), '');
    return name.trim();
  }

  static void clearCache({String? libraryId}) {
    // Stale-While-Revalidate: do NOT wipe the in-memory or on-disk cache here!
    // Wiping the cache causes getLibraryItem and getCoverUrl to return null/empty
    // while the network scan is in progress. Instead, mark the library for rescan.
    if (libraryId != null) {
      _pendingRescanLibraries.add(libraryId);
    } else {
      _pendingRescanLibraries.addAll(_cachedBooksByLibrary.keys);
    }
  }

  static bool _isOffline = false;
  static bool get isOffline => _isOffline;
  static final Map<String, String> _libraryErrors = {};
  static String? getLibraryError(String libraryId) => _libraryErrors[libraryId];
  static void clearLibraryError(String libraryId) => _libraryErrors.remove(libraryId);
  static DateTime? _lastCloudLibsSyncAt;
  static bool _syncingCloudLibs = false;

  static void initConnectivity() {
    Connectivity().onConnectivityChanged.listen((results) {
      final isNowOffline = results.contains(ConnectivityResult.none) ||
          results.every((r) => r == ConnectivityResult.none);
      _isOffline = isNowOffline;
      debugPrint('[GDriveAPI] Connectivity changed: isOffline=$_isOffline');
    });
  }

  static Future<List<Map<String, dynamic>>> loadSavedLibraries() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_librariesPrefsKey);
    var list = <Map<String, dynamic>>[];
    if (raw != null) {
      try {
        list = (jsonDecode(raw) as List<dynamic>)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
      } catch (e) {
        debugPrint('[GDriveAPI] Error decoding saved libraries: $e');
      }
    }

    final shouldSync = FirebaseSyncService.instance.isReady &&
        !_syncingCloudLibs &&
        (_lastCloudLibsSyncAt == null ||
            DateTime.now().difference(_lastCloudLibsSyncAt!) >
                const Duration(seconds: 30));

    if (shouldSync) {
      _syncingCloudLibs = true;
      _lastCloudLibsSyncAt = DateTime.now();
      try {
        unawaited(
          FirebaseSyncService.instance.restoreDirectCloudFeaturesFromCloud().then(
            (d) => d != null ? DirectCloudFeatures.instance.importSyncPayload(d) : null,
          ),
        );
        final cloudLibs =
            await FirebaseSyncService.instance.restoreLibrariesFromCloud();
        if (cloudLibs.isNotEmpty) {
          var changed = false;
          for (final cloud in cloudLibs) {
            final cloudId = cloud['id'] as String?;
            if (cloudId == null || cloudId.isEmpty) continue;
            final idx = list.indexWhere((l) => l['id'] == cloudId);
            if (idx == -1) {
              list.add(cloud);
              changed = true;
            } else {
              final local = list[idx];
              final updatedName = cloud['name'];
              final updatedFolders = cloud['folders'];
              if (updatedName != null && updatedName != local['name']) {
                list[idx] = Map<String, dynamic>.from(local)
                  ..['name'] = updatedName
                  ..['folders'] = updatedFolders ?? local['folders'];
                changed = true;
              } else if (updatedFolders != null &&
                  updatedFolders.toString() != local['folders'].toString()) {
                list[idx] = Map<String, dynamic>.from(local)
                  ..['folders'] = updatedFolders;
                changed = true;
              }
            }
          }
          final hasPodcast =
              list.any((l) => l['id'] == PodcastFeedService.podcastLibraryId);
          if (!hasPodcast) {
            list.add({
              'id': PodcastFeedService.podcastLibraryId,
              'name': 'Podcasts',
              'mediaType': 'podcast',
              'icon': 'podcast',
              'folders': [],
            });
            changed = true;
          }
          if (changed) {
            await saveLibraries(list);
          }
          return list;
        }
      } finally {
        _syncingCloudLibs = false;
      }
    }

    if (list.isNotEmpty) {
      final hasPodcast =
          list.any((l) => l['id'] == PodcastFeedService.podcastLibraryId);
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

    return [
      {
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': [],
      }
    ];
  }

  static Future<void> saveLibraries(List<Map<String, dynamic>> libs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_librariesPrefsKey, jsonEncode(libs));
  }

  static Future<Map<String, dynamic>> addLibraryFolder({
    required String name,
    required String folderId,
  }) async {
    final libs = await loadSavedLibraries();
    final id = 'gdrive_lib_$folderId';
    libs.removeWhere((l) => l['id'] == id || l['folderId'] == folderId);
    final newLib = {
      'id': id,
      'name': name,
      'folderId': folderId,
      'type': 'gdrive',
      'mediaType': 'book',
      'folders': [
        {'id': folderId, 'name': name}
      ],
    };
    libs.add(newLib);
    await saveLibraries(libs);
    _pendingRescanLibraries.add(id);
    _cachedBooksByLibrary.remove(id);
    unawaited(FirebaseSyncService.instance.syncLibrary(newLib));
    return newLib;
  }

  static Future<Map<String, dynamic>> addLocalLibraryFolder({
    required String name,
    required String folderPath,
  }) async {
    final lib = await LocalLibraryService.instance.addLocalFolder(
      name: name,
      folderPath: folderPath,
    );
    onLibraryBooksUpdated?.call();
    return lib;
  }

  static Future<Map<String, dynamic>> addLocalAudioFiles({
    required List<String> filePaths,
    String? libraryId,
    String? libraryName,
  }) async {
    final lib = await LocalLibraryService.instance.addLocalFiles(
      filePaths: filePaths,
      libraryId: libraryId,
      libraryName: libraryName,
    );
    onLibraryBooksUpdated?.call();
    return lib;
  }

  static Future<void> addFolderToLibrary({
    required String libraryId,
    required String folderId,
    required String folderName,
  }) async {
    final libs = await loadSavedLibraries();
    final lib = libs.where((l) => l['id'] == libraryId).firstOrNull;
    if (lib != null) {
      final folders = (lib['folders'] as List<dynamic>? ?? [])
          .map((f) => Map<String, dynamic>.from(f as Map))
          .toList();
      if (!folders.any((f) => f['id'] == folderId)) {
        folders.add({'id': folderId, 'name': folderName});
        lib['folders'] = folders;
        await saveLibraries(libs);
        _pendingRescanLibraries.add(libraryId);
        unawaited(FirebaseSyncService.instance.syncLibrary(lib));
      }
    }
  }

  static Future<int> getLibraryBooksCount(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance.getLocalLibraryBooksCount(libraryId);
    }
    if (_cachedBooksByLibrary.containsKey(libraryId)) {
      return _cachedBooksByLibrary[libraryId]!.length;
    }
    final prefs = await SharedPreferences.getInstance();
    final cachedJson = prefs.getString('gdrive_cached_books_$libraryId');
    if (cachedJson != null) {
      try {
        final list = jsonDecode(cachedJson) as List;
        return list.length;
      } catch (_) {}
    }
    return 0;
  }

  static Future<int> getFolderBooksCount(String libraryId, String folderId) async {
    List<GDriveBook>? books = _cachedBooksByLibrary[libraryId];
    if (books == null) {
      final prefs = await SharedPreferences.getInstance();
      final cachedJson = prefs.getString('gdrive_cached_books_$libraryId');
      if (cachedJson != null) {
        try {
          books = (jsonDecode(cachedJson) as List)
              .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
              .toList();
        } catch (_) {}
      }
    }
    if (books == null) return 0;
    return books.where((b) {
      if (b.rootFolderId != null && b.rootFolderId == folderId) return true;
      if (b.folderId == folderId) return true;
      if (b.isLocal && (b.localPath?.startsWith(folderId) == true || b.folderId.startsWith(folderId))) return true;
      return false;
    }).length;
  }

  static Future<void> removeFolderFromLibrary({
    required String libraryId,
    required String folderId,
  }) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.removeLocalFolder(libraryId, folderId);
      onLibraryBooksUpdated?.call();
      return;
    }
    final libs = await loadSavedLibraries();
    final lib = libs.where((l) => l['id'] == libraryId).firstOrNull;
    if (lib != null) {
      final folders = (lib['folders'] as List<dynamic>? ?? [])
          .map((f) => Map<String, dynamic>.from(f as Map))
          .toList();
      folders.removeWhere((f) => f['id'] == folderId);
      lib['folders'] = folders;
      await saveLibraries(libs);
      unawaited(FirebaseSyncService.instance.syncLibrary(lib));

      final current = _cachedBooksByLibrary[libraryId];
      if (current != null) {
        current.removeWhere((b) {
          if (b.rootFolderId != null && b.rootFolderId == folderId) return true;
          if (b.folderId == folderId) return true;
          if (b.isLocal && (b.localPath?.startsWith(folderId) == true || b.folderId.startsWith(folderId))) return true;
          return false;
        });
        _cachedBooksByLibrary[libraryId] = List<GDriveBook>.from(current);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'gdrive_cached_books_$libraryId',
          jsonEncode(current.map((b) => b.toJson()).toList()),
        );
        onLibraryBooksUpdated?.call();
      }
    }
  }

  static Future<void> removeLibraryFolder(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.removeLocalLibrary(libraryId);
      onLibraryBooksUpdated?.call();
      return;
    }
    _cancelledScanLibraryIds.add(libraryId);
    _scanningLibraries.remove(libraryId);
    _enrichingLibraries.remove(libraryId);
    _pendingRescanLibraries.remove(libraryId);
    if (_scanningLibraries.isEmpty && _enrichingLibraries.isEmpty) {
      enrichmentNotifier.value = EnrichmentProgress.idle;
    }
    final libs = await loadSavedLibraries();
    libs.removeWhere((l) => l['id'] == libraryId);
    await saveLibraries(libs);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('gdrive_cached_books_$libraryId');
    await prefs.remove('gdrive_scan_completed_$libraryId');
    await prefs.remove('gdrive_last_scan_completed_at_$libraryId');
    _cachedBooksByLibrary.remove(libraryId);
    _libraryErrors.remove(libraryId);
    onLibraryBooksUpdated?.call();
    unawaited(FirebaseSyncService.instance.removeLibraryFromCloud(libraryId));
  }

  @override
  Future<bool> scanLibrary(String libraryId, {bool force = false}) async {
    if (libraryId == allLibrariesId) {
      final libs = await getLibraries();
      for (final l in libs) {
        final id = l['id'] as String?;
        if (id == null ||
            id == PodcastFeedService.podcastLibraryId ||
            id == allLibrariesId) {
          continue;
        }
        await scanLibrary(id, force: force);
      }
      return true;
    }
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      await LocalLibraryService.instance.scanLocalLibrary(libraryId);
      onLibraryBooksUpdated?.call();
      return true;
    }
    _cancelledScanLibraryIds.remove(libraryId);
    if (force) {
      await _scanAndEnrichLibrary(libraryId, forceRescan: true);
    } else {
      unawaited(_scanAndEnrichLibrary(libraryId, forceRescan: false));
    }
    return true;
  }

  @override
  Future<bool> rescanBook(String itemId) async {
    if (LocalLibraryService.isLocalItem(itemId)) {
      final item = await LocalLibraryService.instance.getLocalItem(itemId);
      final libId = item?['libraryId'] as String?;
      if (libId != null) {
        await LocalLibraryService.instance.scanLocalLibrary(libId);
        onLibraryBooksUpdated?.call();
        return true;
      }
      return false;
    }

    String? targetLibraryId;
    GDriveBook? existingBook;
    for (final entry in _cachedBooksByLibrary.entries) {
      final found = entry.value.where((b) => b.id == itemId).firstOrNull;
      if (found != null) {
        targetLibraryId = entry.key;
        existingBook = found;
        break;
      }
    }

    final prefs = await SharedPreferences.getInstance();
    if (existingBook == null) {
      final libs = await loadSavedLibraries();
      for (final l in libs) {
        final libId = l['id'] as String? ?? '';
        if (libId.isEmpty) continue;
        final cachedJson = prefs.getString('gdrive_cached_books_$libId');
        if (cachedJson == null) continue;
        try {
          final list = (jsonDecode(cachedJson) as List<dynamic>)
              .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
              .toList();
          final found = list.where((b) => b.id == itemId).firstOrNull;
          if (found != null) {
            targetLibraryId = libId;
            existingBook = found;
            _cachedBooksByLibrary[libId] = list;
            break;
          }
        } catch (_) {}
      }
    }

    if (targetLibraryId == null || existingBook == null) return false;
    final token = await currentAccessToken();
    if (token == null || token.isEmpty) return false;

    final client = http.Client();
    final headers = {'Authorization': 'Bearer $token'};
    try {
      final folderId = existingBook.folderId;
      String folderName = existingBook.title;
      String parentName = existingBook.author == 'Unknown Author' ? '' : existingBook.author;
      try {
        final fResp = await client.get(
          Uri.parse('https://www.googleapis.com/drive/v3/files/$folderId?fields=name,parents&supportsAllDrives=true'),
          headers: headers,
        );
        if (fResp.statusCode == 200) {
          final fData = jsonDecode(fResp.body) as Map<String, dynamic>;
          final realName = (fData['name'] as String?)?.trim();
          if (realName != null && realName.isNotEmpty) folderName = realName;
          final parents = fData['parents'] as List<dynamic>?;
          final parentId = parents?.isNotEmpty == true ? parents!.first as String? : null;
          if (parentId != null &&
              parentId.isNotEmpty &&
              parentId != existingBook.rootFolderId &&
              parentId != targetLibraryId) {
            final pResp = await client.get(
              Uri.parse('https://www.googleapis.com/drive/v3/files/$parentId?fields=name&supportsAllDrives=true'),
              headers: headers,
            );
            if (pResp.statusCode == 200) {
              final pData = jsonDecode(pResp.body) as Map<String, dynamic>;
              final pName = (pData['name'] as String?)?.trim();
              if (pName != null && pName.isNotEmpty) parentName = pName;
            }
          }
        }
      } catch (_) {}

      final scanned = await _scanDirectory(
        client: client,
        headers: headers,
        folderId: folderId,
        rootFolderId: existingBook.rootFolderId ?? folderId,
        libraryId: targetLibraryId,
        folderName: folderName,
        parentName: parentName,
        visited: <String>{folderId},
        depth: 2,
        existingBooksMap: const {},
        forceRescan: true,
      );

      if (scanned.isEmpty) return false;

      final currentList = List<GDriveBook>.from(
        _cachedBooksByLibrary[targetLibraryId] ?? const [],
      );
      currentList.removeWhere((b) => b.id == itemId || b.folderId == folderId);
      for (final newB in scanned) {
        final target = existingBook.editedByUser && newB.id == existingBook.id
            ? _mergeBookMetadata(newBook: newB, oldBook: existingBook)
            : newB.copyWith(isEnriched: false);
        final enriched = await _enrichSingleBook(
          target,
          currentList,
          ignoreCloudCache: true,
        );
        final finalBook = (enriched ?? target).copyWith(isEnriched: true);
        currentList.add(finalBook);
        if (!finalBook.isLocal) {
          unawaited(FirebaseSyncService.instance.saveGDriveBookMetadata(finalBook.toJson()));
        }
      }
      _cachedBooksByLibrary[targetLibraryId] = currentList;
      await prefs.setString(
        'gdrive_cached_books_$targetLibraryId',
        jsonEncode(currentList.map((b) => b.toJson()).toList()),
      );
      onLibraryBooksUpdated?.call();
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] rescanBook($itemId) failed: $e');
      return false;
    } finally {
      client.close();
    }
  }

  @override
  Future<bool> matchLibrary(String libraryId) async {
    final books = _cachedBooksByLibrary[libraryId] ?? [];
    if (books.isEmpty) return false;
    unawaited(_matchBooksInBackground(libraryId, books));
    return true;
  }

  static Future<void> prioritizeBook(String bookId) async {
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final list = entry.value;
      final idx = list.indexWhere((b) => b.id == bookId);
      if (idx != -1) {
        final b = list[idx];
        if (b.isEnriched) return;

        debugPrint('[GDriveAPI] Prioritizing book on-demand: ${b.title} ($bookId)');
        final api = currentInstance ?? GDriveApiService(baseUrl: 'gdrive://direct', token: '');
        final enriched = await api._enrichSingleBook(b, list);
        if (enriched != null) {
          list[idx] = enriched;
          _cachedBooksByLibrary[libId] = List<GDriveBook>.from(list);
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            'gdrive_cached_books_$libId',
            jsonEncode(list.map((bk) => bk.toJson()).toList()),
          );
          onBookUpdatedNotifier.value = bookId;
          onLibraryBooksUpdated?.call();
          if (!enriched.isLocal) {
            unawaited(FirebaseSyncService.instance.saveGDriveBookMetadata(enriched.toJson()));
          }
        }
        return;
      }
    }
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
    if (libraryId == allLibrariesId) {
      return {
        'id': allLibrariesId,
        'name': 'All Books',
        'mediaType': 'book',
        'icon': 'collections_bookmark',
        'folders': [],
      };
    }
    if (libraryId == PodcastFeedService.podcastLibraryId) {
      return {
        'id': PodcastFeedService.podcastLibraryId,
        'name': 'Podcasts',
        'mediaType': 'podcast',
        'icon': 'podcast',
        'folders': [],
      };
    }
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final localLibs = await LocalLibraryService.instance.getLocalLibraries();
      return localLibs.where((l) => l['id'] == libraryId).firstOrNull;
    }
    final libs = await loadSavedLibraries();
    return libs.where((l) => l['id'] == libraryId).firstOrNull;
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

    final books = await _loadOrScanBooksForLibrary(libraryId);
    var list = List<GDriveBook>.from(books);

    // Apply filter
    if (filter != null && filter.isNotEmpty) {
      final dotIdx = filter.indexOf('.');
      if (dotIdx != -1) {
        final filterType = filter.substring(0, dotIdx);
        final encodedVal = filter.substring(dotIdx + 1);
        String targetVal = encodedVal;
        try {
          targetVal = utf8.decode(base64Decode(encodedVal));
        } catch (_) {}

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
        } else if (filterType == 'ebooks') {
          list = list.where((b) => b.ebookFile != null).toList();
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
      final seriesGroups = <String, List<GDriveBook>>{};
      final seriesDisplayNames = <String, String>{};

      for (final b in list) {
        if (b.series != null && b.series!.trim().isNotEmpty) {
          final norm = _normalizeSeriesName(b.series!).toLowerCase();
          seriesGroups.putIfAbsent(norm, () => []).add(b);
          seriesDisplayNames.putIfAbsent(norm, () => _normalizeSeriesName(b.series!));
        } else {
          nonSeriesItems.add(b.toAbsItem(libraryId == allLibrariesId ? b.folderId : libraryId));
        }
      }

      final collapsedList = <Map<String, dynamic>>[];
      for (final entry in seriesGroups.entries) {
        final sBooks = entry.value;
        final sName = seriesDisplayNames[entry.key] ?? entry.key;
        final sId = 'series_${base64Url.encode(utf8.encode(entry.key))}';
        final firstBook = sBooks.first;
        final coverPath = MetadataOverrideService().coverUrlFor(firstBook.id) ??
            (firstBook.isLocal && firstBook.coverFileId != null
                ? firstBook.coverFileId!
                : (firstBook.coverFileId != null
                    ? GDriveMediaProxy.instance.urlForFile(firstBook.coverFileId!)
                    : (firstBook.tracks.isNotEmpty
                        ? (firstBook.isLocal ? null : GDriveMediaProxy.instance.urlForCover(firstBook.tracks.first.fileId))
                        : null)));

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
      };
    }

    final allProg = await getAllProgress() ?? const [];
    final progMap = {
      for (final p in allProg)
        if ((p['libraryItemId'] as String?)?.isNotEmpty == true)
          p['libraryItemId'] as String: p,
    };
    final absItems = list
        .map((b) => b.toAbsItem(libraryId == allLibrariesId ? b.folderId : libraryId))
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
    };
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

    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final localItems = await LocalLibraryService.instance.getLocalBooks(libraryId);
      final continueListening = <Map<String, dynamic>>[];
      final continueReading = <Map<String, dynamic>>[];
      final recentlyAdded = <Map<String, dynamic>>[];
      for (final item in localItems) {
        final itemId = item['id'] as String? ?? '';
        final progress = await getItemProgress(itemId);
        if (progress != null) {
          final cur = (progress['currentTime'] as num?)?.toDouble() ?? 0.0;
          final ebookProg = (progress['ebookProgress'] as num?)?.toDouble() ?? 0.0;
          final isFinished = progress['isFinished'] as bool? ?? false;
          final isHidden = progress['hideFromContinueListening'] == true;
          if (!isFinished && !isHidden) {
            item['userMediaProgress'] = progress;
            if (cur > 0) {
              continueListening.add(item);
            }
            if (ebookProg > 0 && ebookProg < 1.0) {
              continueReading.add(item);
            }
          }
        }
        recentlyAdded.add(item);
      }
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
          'entities': recentlyAdded,
        });
      }
      return sections;
    }

    final books = await _loadOrScanBooksForLibrary(libraryId);
    final continueListening = <Map<String, dynamic>>[];
    final continueReading = <Map<String, dynamic>>[];
    final recentlyAdded = <Map<String, dynamic>>[];

    for (final book in books) {
      final item = book.toAbsItem(libraryId == allLibrariesId ? book.folderId : libraryId);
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
        'entities': recentlyAdded,
      });
    }
    return sections;
  }

  @override
  Future<Map<String, dynamic>?> getLibraryFilterData(String libraryId) async {
    final books = await _loadOrScanBooksForLibrary(libraryId);
    final authors = <String>{};
    final genres = <String>{};
    final narrators = <String>{};
    final series = <String>{};

    for (final b in books) {
      for (final a in _splitNames(b.author)) {
        authors.add(a);
      }
      for (final n in _splitNames(b.narrator ?? '')) {
        narrators.add(n);
      }
      if (b.series != null && b.series!.trim().isNotEmpty) {
        series.add(b.series!.trim());
      }
      for (final g in b.genres) {
        if (g.isNotEmpty) genres.add(g);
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

  // ─── Playlists ───────────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>> _loadPlaylists(String libraryId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('gdrive_playlists_$libraryId');
    if (raw != null) {
      try {
        return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    return [];
  }

  Future<void> _savePlaylists(
      String libraryId, List<Map<String, dynamic>> pls) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gdrive_playlists_$libraryId', jsonEncode(pls));
  }

  @override
  Future<List<dynamic>?> getLibraryPlaylists(String libraryId) async =>
      _loadPlaylists(libraryId);

  @override
  Future<Map<String, dynamic>?> getPlaylist(String playlistId) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final pls = await _loadPlaylists(libId);
      final match = pls.where((p) => p['id'] == playlistId).firstOrNull;
      if (match != null) return match;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> createPlaylist(
    String libraryId,
    String name, {
    List<Map<String, dynamic>> items = const [],
  }) async {
    final pls = await _loadPlaylists(libraryId);
    final playlistItems = <Map<String, dynamic>>[];
    for (final it in items) {
      final bId = it['libraryItemId'] as String? ?? it['id'] as String? ?? '';
      final item = await getLibraryItem(bId);
      playlistItems.add({
        'libraryItemId': bId,
        'libraryItem': item,
        'episodeId': it['episodeId'],
      });
    }
    final newPl = {
      'id': 'pl_${DateTime.now().millisecondsSinceEpoch}',
      'libraryId': libraryId,
      'name': name,
      'description': '',
      'items': playlistItems,
      'numItems': playlistItems.length,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
    pls.add(newPl);
    await _savePlaylists(libraryId, pls);
    return newPl;
  }

  @override
  Future<Map<String, dynamic>?> updatePlaylist(
    String playlistId, {
    String? name,
    List<Map<String, dynamic>>? items,
  }) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final pls = await _loadPlaylists(libId);
      final idx = pls.indexWhere((p) => p['id'] == playlistId);
      if (idx >= 0) {
        final pl = pls[idx];
        if (name != null) pl['name'] = name;
        if (items != null) {
          final playlistItems = <Map<String, dynamic>>[];
          for (final it in items) {
            final bId =
                it['libraryItemId'] as String? ?? it['id'] as String? ?? '';
            final item = await getLibraryItem(bId);
            playlistItems.add({
              'libraryItemId': bId,
              'libraryItem': item,
              'episodeId': it['episodeId'],
            });
          }
          pl['items'] = playlistItems;
          pl['numItems'] = playlistItems.length;
        }
        pl['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        await _savePlaylists(libId, pls);
        return pl;
      }
    }
    return null;
  }

  @override
  Future<bool> deletePlaylist(String playlistId) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final pls = await _loadPlaylists(libId);
      pls.removeWhere((p) => p['id'] == playlistId);
      await _savePlaylists(libId, pls);
    }
    return true;
  }

  @override
  Future<Map<String, dynamic>?> addItemToPlaylist(
    String playlistId,
    String libraryItemId, {
    String? episodeId,
  }) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final pls = await _loadPlaylists(libId);
      final idx = pls.indexWhere((p) => p['id'] == playlistId);
      if (idx >= 0) {
        final pl = pls[idx];
        final currentItems = (pl['items'] as List<dynamic>? ?? [])
            .cast<Map<String, dynamic>>();
        final already = currentItems.any((it) =>
            it['libraryItemId'] == libraryItemId &&
            it['episodeId'] == episodeId);
        if (!already) {
          final item = await getLibraryItem(libraryItemId);
          currentItems.add({
            'libraryItemId': libraryItemId,
            'libraryItem': item,
            'episodeId': episodeId,
          });
          pl['items'] = currentItems;
          pl['numItems'] = currentItems.length;
          pl['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
          await _savePlaylists(libId, pls);
        }
        return pl;
      }
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> removeItemFromPlaylist(
    String playlistId,
    String libraryItemId, {
    String? episodeId,
  }) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final pls = await _loadPlaylists(libId);
      final idx = pls.indexWhere((p) => p['id'] == playlistId);
      if (idx >= 0) {
        final pl = pls[idx];
        final currentItems = (pl['items'] as List<dynamic>? ?? [])
            .cast<Map<String, dynamic>>();
        currentItems.removeWhere((it) =>
            it['libraryItemId'] == libraryItemId &&
            (episodeId == null || it['episodeId'] == episodeId));
        pl['items'] = currentItems;
        pl['numItems'] = currentItems.length;
        pl['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        await _savePlaylists(libId, pls);
        return pl;
      }
    }
    return null;
  }

  // ─── Collections ─────────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>> _loadCollections(String libraryId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('gdrive_collections_$libraryId');
    if (raw != null) {
      try {
        return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    return [];
  }

  Future<void> _saveCollections(
      String libraryId, List<Map<String, dynamic>> cols) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gdrive_collections_$libraryId', jsonEncode(cols));
  }

  @override
  Future<List<dynamic>?> getLibraryCollections(String libraryId) async =>
      _loadCollections(libraryId);

  @override
  Future<Map<String, dynamic>?> getCollection(String collectionId) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cols = await _loadCollections(libId);
      final match = cols.where((c) => c['id'] == collectionId).firstOrNull;
      if (match != null) return match;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> createCollection(
    String libraryId,
    String name, {
    String? description,
    List<String> books = const [],
  }) async {
    final cols = await _loadCollections(libraryId);
    final bookItems = <Map<String, dynamic>>[];
    for (final bId in books) {
      final item = await getLibraryItem(bId);
      if (item != null) bookItems.add(item);
    }
    final newCol = {
      'id': 'col_${DateTime.now().millisecondsSinceEpoch}',
      'libraryId': libraryId,
      'name': name,
      'description': description ?? '',
      'books': bookItems,
      'numBooks': bookItems.length,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
    cols.add(newCol);
    await _saveCollections(libraryId, cols);
    return newCol;
  }

  @override
  Future<Map<String, dynamic>?> updateCollection(
    String collectionId, {
    String? name,
    String? description,
    List<String>? books,
  }) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cols = await _loadCollections(libId);
      final idx = cols.indexWhere((c) => c['id'] == collectionId);
      if (idx >= 0) {
        final col = cols[idx];
        if (name != null) col['name'] = name;
        if (description != null) col['description'] = description;
        if (books != null) {
          final bookItems = <Map<String, dynamic>>[];
          for (final bId in books) {
            final item = await getLibraryItem(bId);
            if (item != null) bookItems.add(item);
          }
          col['books'] = bookItems;
          col['numBooks'] = bookItems.length;
        }
        col['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        await _saveCollections(libId, cols);
        return col;
      }
    }
    return null;
  }

  @override
  Future<int> deleteCollection(String collectionId) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cols = await _loadCollections(libId);
      cols.removeWhere((c) => c['id'] == collectionId);
      await _saveCollections(libId, cols);
    }
    return 200;
  }

  @override
  Future<Map<String, dynamic>?> addBookToCollection(
    String collectionId,
    String libraryItemId,
  ) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cols = await _loadCollections(libId);
      final idx = cols.indexWhere((c) => c['id'] == collectionId);
      if (idx >= 0) {
        final col = cols[idx];
        final currentBooks = (col['books'] as List<dynamic>? ?? [])
            .cast<Map<String, dynamic>>();
        if (!currentBooks.any((b) => b['id'] == libraryItemId)) {
          final item = await getLibraryItem(libraryItemId);
          if (item != null) {
            currentBooks.add(item);
            col['books'] = currentBooks;
            col['numBooks'] = currentBooks.length;
            col['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
            await _saveCollections(libId, cols);
          }
        }
        return col;
      }
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> removeBookFromCollection(
    String collectionId,
    String libraryItemId,
  ) async {
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cols = await _loadCollections(libId);
      final idx = cols.indexWhere((c) => c['id'] == collectionId);
      if (idx >= 0) {
        final col = cols[idx];
        final currentBooks = (col['books'] as List<dynamic>? ?? [])
            .cast<Map<String, dynamic>>();
        currentBooks.removeWhere((b) => b['id'] == libraryItemId);
        col['books'] = currentBooks;
        col['numBooks'] = currentBooks.length;
        col['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
        await _saveCollections(libId, cols);
        return col;
      }
    }
    return null;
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
    final books = await _loadOrScanBooksForLibrary(libraryId);
    final seriesMap = <String, List<GDriveBook>>{};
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
  Future<List<Map<String, dynamic>>> getLibraryAuthors(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      final list = await LocalLibraryService.instance.getLocalAuthors(libraryId);
      return list.cast<Map<String, dynamic>>();
    }
    final books = await _loadOrScanBooksForLibrary(libraryId);
    final authorMap = <String, int>{};
    for (final b in books) {
      for (final a in _splitNames(b.author)) {
        authorMap[a] = (authorMap[a] ?? 0) + 1;
      }
    }
    final authors = authorMap.entries.map((e) {
      return {
        'id': 'author_${e.key}',
        'name': e.key,
        'numBooks': e.value,
      };
    }).toList();
    authors
        .sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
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
    // Delegate to local library service for local libraries or local author ids.
    if ((libraryId != null && LocalLibraryService.isLocalLibrary(libraryId)) ||
        authorId.startsWith('author_')) {
      final localResult = await LocalLibraryService.instance
          .getLocalAuthorById(authorId, libraryId: libraryId);
      if (localResult != null) return localResult;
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

    await _warmCacheFromPrefs();

    final allBooks = <GDriveBook>[];
    if (libraryId != null && libraryId.isNotEmpty) {
      final books = await _loadOrScanBooksForLibrary(libraryId);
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
        : (matching.isNotEmpty ? matching.first.folderId : '');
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
    final books = await _loadOrScanBooksForLibrary(libraryId);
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
    final books = await _loadOrScanBooksForLibrary(libraryId);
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
    final books = await _loadOrScanBooksForLibrary(libraryId);
    final matching = books.where((b) {
      return _splitNames(b.narrator ?? '').any(
        (n) => n.toLowerCase() == narratorName.toLowerCase(),
      );
    }).toList();
    return matching.take(limit).map((b) => b.toAbsItem(libraryId)).toList();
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
  Future<Map<String, dynamic>?> getSeries(
    String seriesId, {
    String? libraryId,
    void Function(List<dynamic> books, int total, {double? totalDuration})?
        onPageLoaded,
  }) async {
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
    final allBooks = <GDriveBook>[];
    if (libraryId != null && libraryId.isNotEmpty) {
      final books = await _loadOrScanBooksForLibrary(libraryId);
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
        libraryId ?? (matched.isNotEmpty ? matched.first.folderId : '');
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
      final item = podShow.toAbsItem(PodcastFeedService.podcastLibraryId);
      final prefs = await SharedPreferences.getInstance();
      final settingsRaw = prefs.getString('podcast_media_settings_$itemId');
      if (settingsRaw != null) {
        try {
          final settings = jsonDecode(settingsRaw) as Map<String, dynamic>;
          final media = item['media'] as Map<String, dynamic>;
          media.addAll(settings);
        } catch (_) {}
      }
      return item;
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
    for (final books in _cachedBooksByLibrary.values) {
      final book = books.where((b) => b.id == itemId).firstOrNull;
      if (book != null) {
        var activeBook = book;
        final needsTrackMeta = activeBook.tracks.length > 1 &&
            (activeBook.tracks.any((t) => t.trackNumber == null || t.title == null) ||
                activeBook.tracks
                        .map((t) => t.trackNumber)
                        .whereType<int>()
                        .toSet()
                        .length !=
                    activeBook.tracks.length);
        final totalBytes = activeBook.tracks.fold<int>(0, (s, t) => s + t.size);
        final hasBogusDuration = activeBook.duration < 60 && totalBytes > 500000;
        final needsSingleMeta = activeBook.tracks.length == 1 &&
            (activeBook.duration < 60 || activeBook.chapters.isEmpty);
        if ((needsTrackMeta || needsSingleMeta || hasBogusDuration) && (!activeBook.isEnriched || hasBogusDuration)) {
          try {
            final enriched = await _enrichSingleBook(activeBook, books);
            if (enriched != null) {
              activeBook = enriched;
              await _updateBook(itemId, (current, _) => enriched);
            }
          } catch (e) {
            debugPrint('[GDriveAPI] On-demand enrichment in getLibraryItem failed: $e');
          }
        }
        var item = activeBook.toAbsItem(activeBook.folderId);
        final override = await MetadataOverrideService().get(itemId);
        if (override != null) {
          item = MetadataOverrideService().applyOverrides(item, override);
        }
        return item;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final libs = await loadSavedLibraries();
    for (final lib in libs) {
      final libId = lib['id'] as String;
      final cachedJson = prefs.getString('gdrive_cached_books_$libId');
      if (cachedJson != null) {
        try {
          final list = (jsonDecode(cachedJson) as List<dynamic>)
              .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
              .toList();
          final book = list.where((b) => b.id == itemId).firstOrNull;
          if (book != null) {
            var activeBook = book;
            final needsTrackMeta = activeBook.tracks.length > 1 &&
                (activeBook.tracks.any((t) => t.trackNumber == null || t.title == null) ||
                    activeBook.tracks
                            .map((t) => t.trackNumber)
                            .whereType<int>()
                            .toSet()
                            .length !=
                        activeBook.tracks.length);
            final totalBytes = activeBook.tracks.fold<int>(0, (s, t) => s + t.size);
            final hasBogusDuration = activeBook.duration < 60 && totalBytes > 500000;
            final needsSingleMeta = activeBook.tracks.length == 1 &&
                (activeBook.duration < 60 || activeBook.chapters.isEmpty);
            if ((needsTrackMeta || needsSingleMeta || hasBogusDuration) && (!activeBook.isEnriched || hasBogusDuration)) {
              try {
                final enriched = await _enrichSingleBook(activeBook, list);
                if (enriched != null) {
                  activeBook = enriched;
                  await _updateBook(itemId, (current, _) => enriched);
                }
              } catch (e) {
                debugPrint('[GDriveAPI] On-demand enrichment in getLibraryItem (prefs) failed: $e');
              }
            }
            var item = activeBook.toAbsItem(libId);
            final override = await MetadataOverrideService().get(itemId);
            if (override != null) {
              item = MetadataOverrideService().applyOverrides(item, override);
            }
            return item;
          }
        } catch (_) {}
      }
    }
    return null;
  }

  @override
  String getCoverUrl(String itemId,
      {int? width = 400, int? updatedAt, String? coverSlot}) {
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
      if (book != null) {
        if (book.coverFileId != null && book.coverFileId!.isNotEmpty) {
          if (book.isLocal || book.coverFileId!.startsWith('/') || book.coverFileId!.startsWith('file://')) {
            return book.coverFileId!;
          }
          return GDriveMediaProxy.instance.urlForFile(book.coverFileId!);
        } else if (book.tracks.isNotEmpty && !book.isLocal) {
          return GDriveMediaProxy.instance.urlForCover(book.tracks.first.fileId);
        }
      }
      for (final b in books) {
        if (b.coverFileId == itemId) {
          if (b.isLocal || itemId.startsWith('/') || itemId.startsWith('file://')) {
            return itemId;
          }
          return GDriveMediaProxy.instance.urlForFile(itemId);
        }
        if (b.tracks.any((t) => t.fileId == itemId) && !b.isLocal) {
          return GDriveMediaProxy.instance.urlForCover(itemId);
        }
      }
    }
    // Check if itemId looks like a local file path
    if (itemId.startsWith('/') || itemId.startsWith('file://')) {
      return itemId;
    }
    // Check if itemId looks like a Google Drive file ID
    if (RegExp(r'^[a-zA-Z0-9_-]{20,}$').hasMatch(itemId)) {
      return GDriveMediaProxy.instance.urlForFile(itemId);
    }
    return '';
  }

  @override
  String buildFileUrl(String itemId, String ino) {
    if (ino.startsWith('/') || ino.startsWith('file://')) return ino;
    final book = findBookForTrack(ino);
    if (book != null && book.isLocal) {
      final t = book.tracks.where((t) => t.fileId == ino).firstOrNull;
      if (t != null && t.localPath != null) return t.localPath!;
    }
    return GDriveMediaProxy.instance.urlForFile(ino);
  }

  @override
  String buildDownloadFileUrl(String itemId, String ino) =>
      GDriveMediaProxy.instance.urlForFile(ino);

  @override
  Future<void> prepareDownload(String itemId) async {
    await ensureMediaReady();
  }

  @override
  String buildTrackUrl(
    String contentUrl, {
    String? sessionId,
    int? trackIndex,
    int? playMethod,
  }) {
    if (GDriveMediaProxy.instance.owns(contentUrl)) return contentUrl;
    return contentUrl;
  }

  @override
  Future<Map<String, dynamic>?> startPlaybackSession(
    String itemId, {
    String? episodeId,
    bool forceDirectPlay = false,
    bool forceTranscode = false,
    double? startOffset,
  }) async {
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

    GDriveBook? book;
    for (final books in _cachedBooksByLibrary.values) {
      book = books.where((b) => b.id == itemId).firstOrNull;
      if (book != null) break;
    }
    if (book == null) {
      final prefs = await SharedPreferences.getInstance();
      final libs = await loadSavedLibraries();
      for (final lib in libs) {
        final libId = lib['id'] as String;
        final cachedJson = prefs.getString('gdrive_cached_books_$libId');
        if (cachedJson != null) {
          try {
            final list = (jsonDecode(cachedJson) as List<dynamic>)
                .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>));
            book = list.where((b) => b.id == itemId).firstOrNull;
            if (book != null) break;
          } catch (_) {}
        }
      }
    }
    if (book == null) return null;
    var activeBook = book;

    final needsTrackOrder = activeBook.tracks.length > 1 &&
        (activeBook.tracks.any((t) => t.trackNumber == null || t.title == null) ||
            activeBook.tracks
                    .map((t) => t.trackNumber)
                    .whereType<int>()
                    .toSet()
                    .length !=
                activeBook.tracks.length);
    final needsChapters =
        (activeBook.tracks.length == 1 && activeBook.chapters.isEmpty) ||
        activeBook.duration < 60;
    final totalBytes = activeBook.tracks.fold<int>(0, (s, t) => s + t.size);
    final hasBogusDuration = activeBook.duration < 60 && totalBytes > 500000;
    final isProperlyEnriched = activeBook.isEnriched && !hasBogusDuration;
    if ((needsTrackOrder || needsChapters || hasBogusDuration) && !isProperlyEnriched) {
      try {
        final libBooks =
            _cachedBooksByLibrary[activeBook.folderId] ?? [activeBook];
        final enriched = await _enrichSingleBook(activeBook, libBooks);
        if (enriched != null) {
          activeBook = enriched;
          await _updateBook(itemId, (current, _) => enriched);
        }
      } catch (e) {
        debugPrint('[GDriveAPI] On-demand enrichment before play failed: $e');
      }
    }

    final progress = await getItemProgress(itemId);
    final currentTime = startOffset ??
        (progress?['currentTime'] as num?)?.toDouble() ??
        0.0;

    final absTracks = <Map<String, dynamic>>[];
    var cumulativeOffset = 0.0;
    for (final t in activeBook.tracks) {
      absTracks.add(t.toAbsAudioTrack(startOffset: cumulativeOffset));
      cumulativeOffset += t.duration;
    }
    final effectiveDuration = activeBook.duration > 0
        ? activeBook.duration
        : (cumulativeOffset > 0 ? cumulativeOffset : 0.0);

    return {
      'id': 'session_$itemId',
      'libraryItemId': itemId,
      'episodeId': null,
      'mediaType': 'book',
      'mediaMetadata': {
        'title': activeBook.title,
        'authorName': activeBook.author,
      },
      'audioTracks': absTracks,
      'chapters': activeBook.chapters,
      'duration': effectiveDuration,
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
  Future<Map<String, dynamic>?> getEpisodeProgress(
      String itemId, String episodeId) async {
    final hyphenKey = '$itemId-$episodeId';
    final progress = await getItemProgress(hyphenKey);
    if (progress != null) return progress;
    return getItemProgress('${itemId}_$episodeId');
  }

  @override
  Future<bool> updateEpisodeProgress(
    String itemId,
    String episodeId, {
    required double currentTime,
    required double duration,
    bool? isFinished,
  }) async {
    final hyphenKey = '$itemId-$episodeId';
    final underKey = '${itemId}_$episodeId';
    await updateProgress(
      underKey,
      currentTime: currentTime,
      duration: duration,
      isFinished: isFinished,
    );
    return updateProgress(
      hyphenKey,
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
    final hyphenKey = '$itemId-$episodeId';
    final underKey = '${itemId}_$episodeId';
    await updateProgress(
      underKey,
      currentTime: 0.0,
      duration: duration,
      isFinished: false,
    );
    return updateProgress(
      hyphenKey,
      currentTime: 0.0,
      duration: duration,
      isFinished: false,
    );
  }

  // ─── Playback Progress & Listening Stats ───────────────────────────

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

    final cloud = FirebaseSyncService.instance.getProgress(bookId: itemId);
    if (cloud != null && cloud.updatedAt.millisecondsSinceEpoch > localUpdate) {
      final hasCloudEbook = cloud.ebookLocation != null ||
          cloud.ebookProgress > 0 ||
          (cloud.currentTime == 0 && cloud.progress == 0 && !cloud.isFinished);
      final data = {
        ...?localData,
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
      await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
      onProgressUpdated?.call(data);
      return data;
    }
    return localData;
  }

  Future<void> _recordListeningTime(
      String itemId, double seconds, double duration) async {
    if (seconds <= 0) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final dayKey =
          '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

      // 1. Total time
      final curTotal = prefs.getDouble(_statsTotalKey) ?? 0.0;
      await prefs.setDouble(_statsTotalKey, curTotal + seconds);

      // 2. Day map
      final daysRaw = prefs.getString(_statsDaysKey);
      final days = daysRaw != null
          ? (jsonDecode(daysRaw) as Map<String, dynamic>)
          : <String, dynamic>{};
      final curDay = (days[dayKey] as num?)?.toDouble() ?? 0.0;
      days[dayKey] = curDay + seconds;
      await prefs.setString(_statsDaysKey, jsonEncode(days));

      final item = await getLibraryItem(itemId);
      final media = item?['media'] as Map<String, dynamic>?;
      final meta = media?['metadata'] as Map<String, dynamic>?;

      final title = meta?['title'] as String? ?? itemId;
      final author = meta?['authorName'] as String? ?? '';
      final coverPath = meta?['coverPath'] as String? ?? '';

      // 3. Items map
      final itemsRaw = prefs.getString(_statsItemsKey);
      final items = itemsRaw != null
          ? (jsonDecode(itemsRaw) as Map<String, dynamic>)
          : <String, dynamic>{};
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

      // 4. Recent sessions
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
      if (sessions.length > 100) {
        sessions.removeRange(100, sessions.length);
      }
      await prefs.setString(_statsSessionsKey, jsonEncode(sessions));

      unawaited(FirebaseSyncService.instance.syncListeningStats(
        totalTime: curTotal + seconds,
        days: days,
        items: items,
      ));
      if (sessions.isNotEmpty) {
        unawaited(FirebaseSyncService.instance.syncListeningSession(sessions.first));
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error recording listening time: $e');
    }
  }

  @override
  Future<bool> syncPlaybackSession(
    String sessionId, {
    required double currentTime,
    required double duration,
    int timeListened = 60,
  }) async {
    final itemId = sessionId.startsWith('session_')
        ? sessionId.substring('session_'.length)
        : sessionId;
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId);
    final isFinished = duration > 0 && currentTime >= duration - 15;
    final progress = duration > 0 ? (currentTime / duration).clamp(0.0, 1.0) : 0.0;
    final data = {
      ...?existing,
      'libraryItemId': itemId,
      'currentTime': currentTime,
      'timeListened': timeListened,
      'duration': duration,
      'progress': progress,
      'isFinished': isFinished,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
    onProgressUpdated?.call(data);
    if (LocalLibraryService.isLocalItem(itemId)) {
      unawaited(LocalLibraryService.instance.saveLocalProgressHybrid(itemId, data));
    } else {
      FirebaseSyncService.instance.recordProgress(
        bookId: itemId,
        currentTime: currentTime,
        duration: duration,
        progress: progress,
        isFinished: isFinished,
        immediate: false,
      );
    }

    if (timeListened > 0) {
      unawaited(_recordListeningTime(itemId, timeListened.toDouble(), duration));
    }
    return true;
  }

  @override
  Future<bool> updateProgress(
    String itemId, {
    required double currentTime,
    required double duration,
    bool? isFinished,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? {};
    final prevTime = (existing['currentTime'] as num?)?.toDouble() ?? 0.0;
    final delta = currentTime - prevTime;
    if (delta > 0 && delta <= 300) {
      unawaited(_recordListeningTime(itemId, delta, duration));
    }

    final finished = isFinished ?? (duration > 0 && currentTime >= duration - 15);
    final progress = duration > 0 ? (currentTime / duration).clamp(0.0, 1.0) : 0.0;
    final data = {
      ...existing,
      'libraryItemId': itemId,
      'currentTime': currentTime,
      'duration': duration,
      'progress': progress,
      'isFinished': finished,
      'lastUpdate': DateTime.now().millisecondsSinceEpoch,
    };
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(data));
    onProgressUpdated?.call(data);
    if (LocalLibraryService.isLocalItem(itemId)) {
      unawaited(LocalLibraryService.instance.saveLocalProgressHybrid(itemId, data));
    } else {
      FirebaseSyncService.instance.recordProgress(
        bookId: itemId,
        currentTime: currentTime,
        duration: duration,
        progress: progress,
        isFinished: finished,
        immediate: true,
      );
    }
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
      FirebaseSyncService.instance.recordEbookProgress(
        bookId: itemId,
        ebookLocation: ebookLocation,
        ebookProgress: clamped,
        isFinished: data['isFinished'] == true,
        immediate: false,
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
      FirebaseSyncService.instance.resetProgress(itemId);
    }
    return true;
  }

  @override
  Future<bool> updateProgressStartDate(String itemId, int startedAt) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? {'libraryItemId': itemId};
    existing['startedAt'] = startedAt;
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(existing));
    return true;
  }

  @override
  Future<bool> updateProgressFinishedDate(String itemId, int finishedAt) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = await getItemProgress(itemId) ?? {'libraryItemId': itemId};
    existing['finishedAt'] = finishedAt;
    existing['isFinished'] = true;
    await prefs.setString('$_progressKeyPrefix$itemId', jsonEncode(existing));
    return true;
  }

  @override
  Future<void> closePlaybackSession(String sessionId) async {
    // No-op for Google Drive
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
    var total = prefs.getDouble(_statsTotalKey) ?? 0.0;
    final daysRaw = prefs.getString(_statsDaysKey);
    var days = daysRaw != null
        ? (jsonDecode(daysRaw) as Map<String, dynamic>)
        : <String, dynamic>{};
    final itemsRaw = prefs.getString(_statsItemsKey);
    var items = itemsRaw != null
        ? (jsonDecode(itemsRaw) as Map<String, dynamic>)
        : <String, dynamic>{};

    if (total == 0 && days.isEmpty) {
      final cloudStats = await FirebaseSyncService.instance.restoreListeningStatsFromCloud();
      if (cloudStats != null) {
        final cloudTotal = (cloudStats['totalTime'] as num?)?.toDouble() ?? 0.0;
        final cloudDays = (cloudStats['days'] as Map<String, dynamic>?) ?? {};
        final cloudItems = (cloudStats['items'] as Map<String, dynamic>?) ?? {};
        if (cloudTotal > 0 || cloudDays.isNotEmpty) {
          total = cloudTotal;
          days = cloudDays;
          items = cloudItems;
          await prefs.setDouble(_statsTotalKey, total);
          await prefs.setString(_statsDaysKey, jsonEncode(days));
          await prefs.setString(_statsItemsKey, jsonEncode(items));
        }
      }
    }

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
    final allBooks = _cachedBooksByLibrary.values.expand((e) => e).map((b) => (
          hasEbook: b.ebookFile != null,
          genres: b.genres,
          author: b.author,
          series: b.series,
          narrator: b.narrator,
          publishedYear: b.publishedYear,
          durationSeconds: b.duration,
        ));
    return DirectCloudFeatures.instance.computeAchievementsFromRawData(
      stats: stats,
      progressList: progressList,
      sessions: sessions,
      podcastShowsCount: PodcastFeedService.instance.shows.length,
      books: allBooks,
    );
  }

  @override
  Future<Map<String, dynamic>?> getListeningSessions({
    int page = 0,
    int itemsPerPage = 20,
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
    };
  }

  @override
  Future<List<Map<String, dynamic>>?> getListeningSessionsForDay(
      DateTime day) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    if (raw == null) return const [];
    final list =
        (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    final dayKey =
        '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    return list.where((s) {
      final ca = (s['createdAt'] as num?)?.toInt();
      if (ca == null) return false;
      final dt = DateTime.fromMillisecondsSinceEpoch(ca);
      final sKey =
          '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      return sKey == dayKey;
    }).toList();
  }

  @override
  Future<List<dynamic>> getMyItemListeningSessions(
    String itemId, {
    String? episodeId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    if (raw == null) return const [];
    final list =
        (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    return list.where((s) => s['libraryItemId'] == itemId).toList();
  }

  @override
  Future<bool> deleteListeningSession(String sessionId, {String? itemId}) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    if (raw == null) return false;
    final list = (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    final initialLen = list.length;
    list.removeWhere((s) => s['id'] == sessionId);
    if (list.length != initialLen) {
      await prefs.setString(_statsSessionsKey, jsonEncode(list));
      return true;
    }
    return false;
  }

  @override
  Future<bool> updateListeningSession(Map<String, dynamic> session) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    if (raw == null) return false;
    final list = (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    final idx = list.indexWhere((s) => s['id'] == session['id']);
    if (idx >= 0) {
      list[idx] = Map<String, dynamic>.from(session);
      await prefs.setString(_statsSessionsKey, jsonEncode(list));
      return true;
    }
    return false;
  }

  // ─── Bookmarks ───────────────────────────────────────────────────────

  @override
  Future<List<Map<String, dynamic>>?> getAllBookmarks() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where((k) => k.startsWith('gdrive_bookmarks_'));
    final list = <Map<String, dynamic>>[];
    for (final k in keys) {
      final raw = prefs.getString(k);
      if (raw != null) {
        try {
          final bms = (jsonDecode(raw) as List<dynamic>)
              .cast<Map<String, dynamic>>();
          list.addAll(bms);
        } catch (_) {}
      }
    }
    return list;
  }

  @override
  Future<List<Map<String, dynamic>>?> getServerBookmarks(String itemId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('gdrive_bookmarks_$itemId');
      if (raw != null) {
        return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
      }
    } catch (_) {}
    return const [];
  }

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
      final key = 'gdrive_bookmarks_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      list.add({
        'id': 'bm_${DateTime.now().millisecondsSinceEpoch}',
        'time': time,
        'title': title,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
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
      final key = 'gdrive_bookmarks_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final idx = list.indexWhere((b) =>
          (((b['time'] as num?)?.toDouble() ?? -999.0) - time).abs() < 0.5);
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
      final key = 'gdrive_bookmarks_$itemId';
      final list = (jsonDecode(prefs.getString(key) ?? '[]') as List<dynamic>)
          .cast<Map<String, dynamic>>();
      list.removeWhere((b) =>
          (((b['time'] as num?)?.toDouble() ?? -999.0) - time).abs() < 0.5);
      await prefs.setString(key, jsonEncode(list));
      return true;
    } catch (_) {}
    return false;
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

    final books = await _loadOrScanBooksForLibrary(libraryId);
    final q = query.toLowerCase().trim();
    if (q.isEmpty) {
      return {'book': [], 'series': [], 'authors': []};
    }

    final bookMatches = <Map<String, dynamic>>[];
    final authorMap = <String, List<GDriveBook>>{};
    final seriesMap = <String, List<GDriveBook>>{};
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

  // ─── Search Metadata ────────────────────────────────────────────────

  @override
  Future<List<Map<String, dynamic>>> searchBooks({
    required String title,
    String? author,
    String provider = 'audible',
  }) async {
    return searchCatalogBooks(title: title, author: author, provider: provider);
  }

  static Future<List<Map<String, dynamic>>> searchCatalogBooks({
    required String title,
    String? author,
    String provider = 'audible',
  }) async {
    final results = <Map<String, dynamic>>[];
    try {
      final client = http.Client();
      try {
        final prov = provider.toLowerCase();
        if (prov == 'audible') {
          // 1. Audible Catalog API
          final asinMatch =
              RegExp(r'^[A-Za-z0-9]{10}$').firstMatch(title.trim());
          if (asinMatch != null) {
            // Direct ASIN lookup
            final asin = asinMatch.group(0)!;
            final uri = Uri.https(
                'api.audible.com', '/1.0/catalog/products/$asin', {
              'response_groups':
                  'product_desc,contributors,media,product_attrs,series',
            });
            final res =
                await client.get(uri).timeout(const Duration(seconds: 6));
            if (res.statusCode == 200) {
              final data = jsonDecode(res.body) as Map<String, dynamic>?;
              final product = data?['product'] as Map<String, dynamic>?;
              if (product != null) {
                final item = _parseAudibleProduct(product);
                if (item != null) results.add(item);
              }
            }
          }

          if (results.isEmpty) {
            final uri = Uri.https('api.audible.com', '/1.0/catalog/products', {
              'title': title,
              if (author != null && author.isNotEmpty) 'author': author,
              'num_results': '25',
              'response_groups':
                  'product_desc,contributors,media,product_attrs,series',
            });
            final res =
                await client.get(uri).timeout(const Duration(seconds: 6));
            if (res.statusCode == 200) {
              final data = jsonDecode(res.body) as Map<String, dynamic>?;
              final products = data?['products'] as List<dynamic>? ?? [];
              for (final p in products) {
                if (p is Map<String, dynamic>) {
                  final item = _parseAudibleProduct(p);
                  if (item != null) results.add(item);
                }
              }
            }
          }

          // Fallback 1: If searching with author returned 0 products, try title only
          if (results.isEmpty && author != null && author.isNotEmpty) {
            final uri = Uri.https('api.audible.com', '/1.0/catalog/products', {
              'title': title,
              'num_results': '25',
              'response_groups':
                  'product_desc,contributors,media,product_attrs,series',
            });
            final res =
                await client.get(uri).timeout(const Duration(seconds: 6));
            if (res.statusCode == 200) {
              final data = jsonDecode(res.body) as Map<String, dynamic>?;
              final products = data?['products'] as List<dynamic>? ?? [];
              for (final p in products) {
                if (p is Map<String, dynamic>) {
                  final item = _parseAudibleProduct(p);
                  if (item != null) results.add(item);
                }
              }
            }
          }

          // Fallback 2: Clean title (remove brackets, parenthesis, edition suffixes)
          if (results.isEmpty) {
            final cleanTitle = title
                .replaceAll(RegExp(r'\s*[\(\[][^()\[\]]*[\)\]]'), '')
                .replaceAll(RegExp(r'\b(unabridged|abridged|edition)\b', caseSensitive: false), '')
                .trim();
            if (cleanTitle.isNotEmpty && cleanTitle.toLowerCase() != title.toLowerCase()) {
              final uri = Uri.https('api.audible.com', '/1.0/catalog/products', {
                'title': cleanTitle,
                if (author != null && author.isNotEmpty) 'author': author,
                'num_results': '25',
                'response_groups':
                    'product_desc,contributors,media,product_attrs,series',
              });
              final res =
                  await client.get(uri).timeout(const Duration(seconds: 6));
              if (res.statusCode == 200) {
                final data = jsonDecode(res.body) as Map<String, dynamic>?;
                final products = data?['products'] as List<dynamic>? ?? [];
                for (final p in products) {
                  if (p is Map<String, dynamic>) {
                    final item = _parseAudibleProduct(p);
                    if (item != null) results.add(item);
                  }
                }
              }
            }
          }
        } else if (prov == 'openlibrary') {
          // 2. Open Library API
          final uri = Uri.https('openlibrary.org', '/search.json', {
            'title': title,
            if (author != null && author.isNotEmpty) 'author': author,
            'limit': '25',
          });
          final res =
              await client.get(uri).timeout(const Duration(seconds: 15));
          if (res.statusCode == 200) {
            final data = jsonDecode(res.body) as Map<String, dynamic>?;
            final docs = data?['docs'] as List<dynamic>? ?? [];
            for (final doc in docs) {
              if (doc is Map<String, dynamic>) {
                final dTitle = doc['title'] as String? ?? '';
                final dAuthors = (doc['author_name'] as List<dynamic>?)
                        ?.map((a) => a.toString())
                        .join(', ') ??
                    '';
                final coverI = doc['cover_i'];
                final cover = coverI != null
                    ? 'https://covers.openlibrary.org/b/id/$coverI-L.jpg'
                    : '';
                final year = doc['first_publish_year']?.toString() ?? '';
                final isbns = doc['isbn'] as List<dynamic>?;
                final isbn = isbns?.firstOrNull?.toString();
                final seriesList = doc['series_name'] as List<dynamic>?;
                final seriesPosList = doc['series_position'] as List<dynamic>?;
                final seriesName = seriesList?.firstOrNull?.toString();
                final seriesPos = seriesPosList?.firstOrNull?.toString();

                results.add({
                  'title': dTitle,
                  'author': dAuthors,
                  'authorName': dAuthors,
                  'description': '',
                  'cover': cover,
                  'image': cover,
                  'publishedYear': year,
                  if (isbn != null) 'isbn': isbn,
                  if (seriesName != null) 'series': seriesName,
                  if (seriesPos != null) 'volumeNumber': seriesPos,
                  'genres': const <String>[],
                });
              }
            }
          }
        } else {
          // 3. iTunes API (audiobook specific)
          final query = [title, if (author != null && author.isNotEmpty) author]
              .join(' ');
          final uri = Uri.https('itunes.apple.com', '/search', {
            'media': 'audiobook',
            'entity': 'audiobook',
            'term': query,
            'limit': '25',
          });
          final res =
              await client.get(uri).timeout(const Duration(seconds: 15));
          if (res.statusCode == 200) {
            final data = jsonDecode(res.body) as Map<String, dynamic>?;
            final list = data?['results'] as List<dynamic>? ?? [];
            for (final item in list) {
              if (item is Map<String, dynamic>) {
                final bookTitle = item['collectionName'] as String? ??
                    item['trackName'] as String? ??
                    '';
                final artist = item['artistName'] as String? ?? '';
                final desc = item['description'] as String? ?? '';
                final rawArt = item['artworkUrl100'] as String?;
                final cover = rawArt != null
                    ? rawArt.replaceAll('100x100bb.jpg', '600x600bb.jpg')
                    : '';
                final relDate = item['releaseDate'] as String?;
                final year = relDate != null ? relDate.split('-').first : '';
                final genre = item['primaryGenreName'] as String?;

                results.add({
                  'title': bookTitle,
                  'author': artist,
                  'authorName': artist,
                  'description': desc,
                  'cover': cover,
                  'image': cover,
                  'publishedYear': year,
                  'genres': [if (genre != null && genre.isNotEmpty) genre],
                });
              }
            }
          }
        }
      } finally {
        client.close();
      }
    } catch (e) {
      debugPrint('[GDriveAPI] searchBooks error: $e');
    }
    return results;
  }

  static Map<String, dynamic>? _parseAudibleProduct(Map<String, dynamic> p) {
    final title = p['title'] as String? ?? '';
    if (title.isEmpty) return null;
    final authors = (p['authors'] as List<dynamic>?)
            ?.map((a) => (a as Map<String, dynamic>)['name'] as String? ?? '')
            .where((s) => s.isNotEmpty)
            .join(', ') ??
        '';
    final narrators = (p['narrators'] as List<dynamic>?)
            ?.map((n) => (n as Map<String, dynamic>)['name'] as String? ?? '')
            .where((s) => s.isNotEmpty)
            .join(', ') ??
        '';
    final rawDesc = p['merchandising_summary'] as String? ??
        p['publisher_summary'] as String? ??
        '';
    final desc = rawDesc
        .replaceAll(r'\r\n', '\n')
        .replaceAll(r'\n', '\n')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</?p\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .trim();
    final publisher = p['publisher_name'] as String? ?? '';
    final relDate = p['release_date'] as String? ?? p['issue_date'] as String?;
    final year = relDate != null ? relDate.split('-').first : '';
    final asin = p['asin'] as String? ?? '';
    final images = p['product_images'] as Map<String, dynamic>?;
    final cover = images?['500'] as String? ??
        images?['1024'] as String? ??
        (images?.isNotEmpty == true ? images!.values.last.toString() : '');
    final seriesList = p['series'] as List<dynamic>?;
    final firstSeries = seriesList?.firstOrNull as Map<String, dynamic>?;
    final seriesTitle = firstSeries?['title'] as String?;
    final seriesSeq = firstSeries?['sequence'] as String?;

    return {
      'title': title,
      'author': authors,
      'authorName': authors,
      'narrator': narrators,
      'narratorName': narrators,
      'description': desc,
      'publisher': publisher,
      'publishedYear': year,
      'asin': asin,
      'cover': cover,
      'image': cover,
      if (seriesTitle != null) 'series': seriesTitle,
      if (seriesSeq != null) 'volumeNumber': seriesSeq,
      'genres': const <String>[],
    };
  }

  GDriveBook? getBookById(String itemId) {
    for (final books in _cachedBooksByLibrary.values) {
      final b = books.where((b) => b.id == itemId).firstOrNull;
      if (b != null) return b;
    }
    return null;
  }

  Future<bool> _updateBook(String itemId,
      GDriveBook Function(GDriveBook current, String libraryId) updater) async {
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final books = entry.value;
      final idx = books.indexWhere((b) => b.id == itemId);
      if (idx != -1) {
        final updatedBook = updater(books[idx], libId).copyWith(editedByUser: true);
        books[idx] = updatedBook;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'gdrive_cached_books_$libId',
          jsonEncode(books.map((b) => b.toJson()).toList()),
        );
        onBookUpdatedNotifier.value = itemId;
        onLibraryBooksUpdated?.call();
        if (!updatedBook.isLocal) {
          final payload = updatedBook.toJson();
          final overrideCover = MetadataOverrideService().coverUrlFor(updatedBook.id);
          if (overrideCover != null && overrideCover.isNotEmpty) {
            payload['overrideCoverUrl'] = overrideCover;
          }
          unawaited(FirebaseSyncService.instance.saveGDriveBookMetadata(payload));
        }
        return true;
      }
    }
    await _warmCacheFromPrefs();
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final books = entry.value;
      final idx = books.indexWhere((b) => b.id == itemId);
      if (idx != -1) {
        final updatedBook = updater(books[idx], libId).copyWith(editedByUser: true);
        books[idx] = updatedBook;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'gdrive_cached_books_$libId',
          jsonEncode(books.map((b) => b.toJson()).toList()),
        );
        onBookUpdatedNotifier.value = itemId;
        onLibraryBooksUpdated?.call();
        if (!updatedBook.isLocal) {
          final payload = updatedBook.toJson();
          final overrideCover = MetadataOverrideService().coverUrlFor(updatedBook.id);
          if (overrideCover != null && overrideCover.isNotEmpty) {
            payload['overrideCoverUrl'] = overrideCover;
          }
          unawaited(FirebaseSyncService.instance.saveGDriveBookMetadata(payload));
        }
        return true;
      }
    }
    return false;
  }

  @override
  Future<bool> updateItemMedia(
    String itemId,
    Map<String, dynamic> media, {
    List<String>? tags,
  }) async {
    debugPrint('[GDriveAPI] updateItemMedia for $itemId: ${media.keys}');
    if (PodcastFeedService.instance.isSubscribed(itemId)) {
      final show = PodcastFeedService.instance.findShow(itemId);
      if (show != null) {
        final newTitle = media['title'] as String? ?? show.title;
        final newAuthor = (media['author'] ?? media['authorName'] ?? media['artistName']) as String? ?? show.author;
        final newDesc = media['description'] as String? ?? show.description;
        final updatedShow = show.copyWith(
          title: newTitle,
          author: newAuthor,
          description: newDesc,
        );
        await PodcastFeedService.instance.subscribe(updatedShow);
        return true;
      }
    }
    final title = media['title'] as String?;
    final desc = media['description'] as String?;
    final pub = media['publisher'] as String?;
    final year = media['publishedYear'] as String?;
    final asin = media['asin'] as String?;

    String? author;
    if (media['authors'] is List) {
      final list = media['authors'] as List;
      author = list.map((a) => a is Map ? a['name'] : a.toString()).join(', ');
    } else if (media['author'] != null) {
      author = media['author'] as String?;
    } else if (media['authorName'] != null) {
      author = media['authorName'] as String?;
    }

    String? narrator;
    if (media['narrators'] is List) {
      final list = media['narrators'] as List;
      narrator =
          list.map((n) => n is Map ? n['name'] : n.toString()).join(', ');
    } else if (media['narrator'] != null) {
      narrator = media['narrator'] as String?;
    } else if (media['narratorName'] != null) {
      narrator = media['narratorName'] as String?;
    }

    String? seriesName;
    String? seriesPart;
    if (media['series'] is List && (media['series'] as List).isNotEmpty) {
      final firstSeries = (media['series'] as List).first;
      if (firstSeries is Map) {
        seriesName = firstSeries['name'] as String?;
        seriesPart = firstSeries['sequence']?.toString();
      } else if (firstSeries is String) {
        seriesName = firstSeries;
      }
    } else if (media['series'] is String) {
      seriesName = media['series'] as String?;
      seriesPart =
          media['volumeNumber']?.toString() ?? media['seriesPart']?.toString();
    }

    List<String>? genres;
    if (media['genres'] is List) {
      genres = (media['genres'] as List)
          .map((g) => g.toString().trim())
          .where((g) => g.isNotEmpty)
          .toList();
    }

    final overrideMap = <String, dynamic>{
      if (title != null && title.isNotEmpty) 'title': title,
      if (author != null && author.isNotEmpty) 'author': author,
      if (narrator != null && narrator.isNotEmpty) 'narrator': narrator,
      if (desc != null && desc.isNotEmpty) 'description': desc,
      if (pub != null && pub.isNotEmpty) 'publisher': pub,
      if (year != null && year.isNotEmpty) 'publishedYear': year,
      if (asin != null && asin.isNotEmpty) 'asin': asin,
      if (genres != null && genres.isNotEmpty) 'genres': genres,
      if (seriesName != null && seriesName.isNotEmpty)
        'series': [
          {'name': seriesName, 'sequence': seriesPart ?? ''}
        ],
    };
    if (overrideMap.isNotEmpty) {
      await MetadataOverrideService().save(itemId, overrideMap);
    }

    final hasSeriesKey = media.containsKey('series');
    final success = await _updateBook(itemId, (current, libId) {
      return current.copyWith(
        title: (title != null && title.isNotEmpty) ? title : current.title,
        author: (author != null && author.isNotEmpty) ? author : current.author,
        narrator: narrator ?? current.narrator,
        description: desc ?? current.description,
        publisher: pub ?? current.publisher,
        publishedYear: year ?? current.publishedYear,
        asin: asin ?? current.asin,
        series: hasSeriesKey ? seriesName : current.series,
        seriesPart: hasSeriesKey ? seriesPart : current.seriesPart,
        clearSeries: hasSeriesKey && (seriesName == null || seriesName.isEmpty),
        genres: genres ?? current.genres,
      );
    });

    return success;
  }

  @override
  Future<bool> updateItemCoverUrl(String itemId, String url,
      {String? coverSlot}) async {
    debugPrint('[GDriveAPI] updateItemCoverUrl for $itemId: $url');
    try {
      if (PodcastFeedService.instance.isSubscribed(itemId)) {
        final show = PodcastFeedService.instance.findShow(itemId);
        if (show != null) {
          final updatedShow = show.copyWith(coverUrl: url);
          await PodcastFeedService.instance.subscribe(updatedShow);
          return true;
        }
      }
      await MetadataOverrideService().save(itemId, {'coverUrl': url});
      await _updateBook(itemId, (current, libId) => current);
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] updateItemCoverUrl error: $e');
      return false;
    }
  }

  @override
  Future<bool> uploadItemCover(String itemId, String filePath,
      {String? coverSlot}) async {
    debugPrint('[GDriveAPI] uploadItemCover for $itemId from $filePath');
    try {
      final file = File(filePath);
      if (!await file.exists()) return false;
      final appDir = await getApplicationDocumentsDirectory();
      final coversDir = Directory('${appDir.path}/covers');
      if (!await coversDir.exists()) {
        await coversDir.create(recursive: true);
      }
      final ext = filePath.contains('.')
          ? filePath.substring(filePath.lastIndexOf('.'))
          : '.jpg';
      final destPath = '${coversDir.path}/${itemId}_cover$ext';
      await file.copy(destPath);
      final coverUri = 'file://$destPath';
      if (PodcastFeedService.instance.isSubscribed(itemId)) {
        final show = PodcastFeedService.instance.findShow(itemId);
        if (show != null) {
          final updatedShow = show.copyWith(coverUrl: coverUri);
          await PodcastFeedService.instance.subscribe(updatedShow);
          return true;
        }
      }
      await MetadataOverrideService().save(itemId, {'coverUrl': coverUri});
      await _updateBook(itemId, (current, libId) => current);
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] uploadItemCover error: $e');
      return false;
    }
  }

  @override
  Future<bool> removeItemCover(String itemId, {String? coverSlot}) async {
    debugPrint('[GDriveAPI] removeItemCover for $itemId');
    try {
      await MetadataOverrideService().save(itemId, {'coverUrl': ''});
      await _updateBook(itemId, (current, libId) {
        return current.copyWith(coverFileId: null);
      });
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] removeItemCover error: $e');
      return false;
    }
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
  Future<bool> deleteLibrary(String id) async {
    try {
      await removeLibraryFolder(id);
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] deleteLibrary error: $e');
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
      if (body.containsKey('folders')) {
        final newFolders = (body['folders'] as List<dynamic>?) ?? [];
        final updatedFolders = newFolders.map((f) {
          if (f is Map) {
            final fId = (f['id'] ?? f['fullPath'] ?? f['path'] ?? '').toString();
            final fName = (f['name'] ?? f['fullPath']?.toString().split('/').last ?? 'Folder').toString();
            return {
              'id': fId,
              'name': fName,
              if (f.containsKey('fullPath')) 'path': f['fullPath'],
            };
          }
          return {'id': f.toString(), 'name': f.toString()};
        }).toList();

        final oldFolders = (lib['folders'] as List<dynamic>? ?? [])
            .map((f) => Map<String, dynamic>.from(f as Map))
            .toList();
        final keptIds = updatedFolders.map((f) => f['id'] as String).toSet();
        for (final of in oldFolders) {
          final ofId = of['id'] as String? ?? '';
          if (ofId.isNotEmpty && !keptIds.contains(ofId)) {
            await removeFolderFromLibrary(libraryId: id, folderId: ofId);
          }
        }
        lib['folders'] = updatedFolders;
      }
      if (body.containsKey('settings')) lib['settings'] = body['settings'];
      libs[idx] = lib;
      await saveLibraries(libs);
      unawaited(FirebaseSyncService.instance.syncLibrary(lib));
      onLibraryBooksUpdated?.call();
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] updateLibrary error: $e');
      return false;
    }
  }

  @override
  Future<Map<String, dynamic>?> createLibrary(Map<String, dynamic> body) async {
    try {
      final name = body['name']?.toString() ?? 'New Library';
      final mediaType = body['mediaType']?.toString() ?? 'book';
      final icon = body['icon']?.toString() ?? (mediaType == 'podcast' ? 'podcast' : 'books');
      final foldersRaw = (body['folders'] as List<dynamic>?) ?? [];
      final libs = await loadSavedLibraries();

      final folders = foldersRaw.map((f) {
        if (f is Map) {
          final fId = (f['id'] ?? f['fullPath'] ?? f['path'] ?? '').toString();
          final fName = (f['name'] ?? f['fullPath']?.toString().split('/').last ?? 'Folder').toString();
          return {
            'id': fId,
            'name': fName,
            if (f.containsKey('fullPath')) 'path': f['fullPath'],
          };
        }
        return {'id': f.toString(), 'name': f.toString()};
      }).toList();

      String id;
      if (mediaType == 'podcast') {
        id = PodcastFeedService.podcastLibraryId;
        libs.removeWhere((l) => l['id'] == id);
      } else if (folders.isNotEmpty && folders.first['id'].toString().isNotEmpty) {
        final candidate = 'gdrive_lib_${folders.first['id']}';
        id = libs.any((l) => l['id'] == candidate)
            ? 'gdrive_lib_${DateTime.now().millisecondsSinceEpoch}'
            : candidate;
      } else {
        id = 'gdrive_lib_${DateTime.now().millisecondsSinceEpoch}';
      }
      final newLib = {
        'id': id,
        'name': name,
        'mediaType': mediaType,
        'icon': icon,
        'folders': folders,
        'settings': body['settings'] ?? {},
      };
      libs.add(newLib);
      await saveLibraries(libs);
      unawaited(FirebaseSyncService.instance.syncLibrary(newLib));
      onLibraryBooksUpdated?.call();
      return newLib;
    } catch (e) {
      debugPrint('[GDriveAPI] createLibrary error: $e');
      return null;
    }
  }

  @override
  Future<bool> reorderLibraries(List<Map<String, dynamic>> order) async {
    try {
      final libs = await loadSavedLibraries();
      final orderMap = <String, int>{};
      for (var i = 0; i < order.length; i++) {
        final id = order[i]['id']?.toString();
        if (id != null) {
          final newOrder = (order[i]['newOrder'] as num?)?.toInt() ?? (i + 1);
          orderMap[id] = newOrder;
        }
      }
      if (orderMap.containsKey(PodcastFeedService.podcastLibraryId) &&
          !libs.any((l) => l['id'] == PodcastFeedService.podcastLibraryId)) {
        libs.add({
          'id': PodcastFeedService.podcastLibraryId,
          'name': 'Podcasts',
          'mediaType': 'podcast',
          'icon': 'podcast',
          'folders': [],
        });
      }
      libs.sort((a, b) {
        final oA = orderMap[a['id']] ?? 9999;
        final oB = orderMap[b['id']] ?? 9999;
        return oA.compareTo(oB);
      });
      await saveLibraries(libs);
      return true;
    } catch (e) {
      debugPrint('[GDriveAPI] reorderLibraries error: $e');
      return false;
    }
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
      debugPrint('[GDriveAPI] createPodcast error: $e');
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
      debugPrint('[GDriveAPI] getPodcastFeed error: $e');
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
      debugPrint('[GDriveAPI] updatePodcastMedia error: $e');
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
  Future<int> deleteLibraryItems(List<String> itemIds, {bool hard = false}) async {
    int count = 0;
    for (final id in itemIds) {
      if (PodcastFeedService.instance.isSubscribed(id)) {
        await PodcastFeedService.instance.unsubscribe(id);
        count++;
        continue;
      }
      if (LocalLibraryService.isLocalItem(id)) {
        if (await LocalLibraryService.instance
            .removeLocalBook(id, deleteFiles: hard)) count++;
      } else if (await removeBookLocally(id)) {
        count++;
      }
    }
    return count > 0 ? 200 : 404;
  }

  Future<bool> removeBookLocally(String bookId) async {
    debugPrint('[GDriveAPI] removeBookLocally: $bookId');
    bool removed = false;
    _locallyRemovedBookIds.add(bookId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('gdrive_removed_books', _locallyRemovedBookIds.toList());

    for (final list in _rediscoveredBooksByLibrary.values) {
      list.removeWhere((b) => b.id == bookId);
    }
    rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);

    // 1. Remove from in-memory cache
    for (final entry in _cachedBooksByLibrary.entries) {
      final libId = entry.key;
      final books = entry.value;
      final initialCount = books.length;
      books.removeWhere((b) => b.id == bookId);
      if (books.length != initialCount) {
        removed = true;
        final cacheKey = 'gdrive_cached_books_$libId';
        await prefs.setString(
          cacheKey,
          jsonEncode(books.map((b) => b.toJson()).toList()),
        );
      }
    }

    // 2. Also inspect SharedPreferences directly for all library caches
    final keys = prefs.getKeys().where((k) => k.startsWith('gdrive_cached_books_'));
    for (final k in keys) {
      final raw = prefs.getString(k);
      if (raw != null && raw.contains(bookId)) {
        try {
          final list = (jsonDecode(raw) as List<dynamic>)
              .cast<Map<String, dynamic>>();
          final initialCount = list.length;
          list.removeWhere((item) => item['id'] == bookId);
          if (list.length != initialCount) {
            removed = true;
            await prefs.setString(k, jsonEncode(list));
          }
        } catch (_) {}
      }
    }

    await SessionCache.clear(itemId: bookId);
    SocketService().emitLocalItemRemoved({'id': bookId});

    return removed;
  }

  @override
  Future<List<String>> searchCovers(String title,
      {String? author, String provider = 'google', String? coverSlot}) async {
    final prov = provider.toLowerCase();
    String searchProv = 'audible';
    if (prov == 'openlibrary') {
      searchProv = 'openlibrary';
    } else if (prov == 'itunes') {
      searchProv = 'itunes';
    } else if (prov == 'audible' ||
        prov == 'best' ||
        prov == 'audiobookcovers') {
      searchProv = 'audible';
    }

    final books =
        await searchBooks(title: title, author: author, provider: searchProv);
    final urls = <String>[];
    for (final b in books) {
      final c = (b['cover'] ?? b['image']) as String?;
      if (c != null && c.isNotEmpty && !urls.contains(c)) {
        urls.add(c);
      }
    }
    if (urls.length < 5 && searchProv != 'itunes') {
      final itunesBooks =
          await searchBooks(title: title, author: author, provider: 'itunes');
      for (final b in itunesBooks) {
        final c = (b['cover'] ?? b['image']) as String?;
        if (c != null && c.isNotEmpty && !urls.contains(c)) {
          urls.add(c);
        }
      }
    }
    return urls;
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
      final book = getBookById(itemId);
      final searchTitle =
          (title != null && title.isNotEmpty) ? title : (book?.title ?? '');
      final searchAuthor =
          (author != null && author.isNotEmpty) ? author : (book?.author ?? '');
      final results = await searchBooks(
        title: searchTitle,
        author: searchAuthor.isNotEmpty ? searchAuthor : null,
        provider: provider ?? 'audible',
      );

      if (results.isEmpty) {
        return {
          'updated': false,
          'warning': 'No match found for "$searchTitle"'
        };
      }

      final match = results.first;
      final mTitle = match['title'] as String? ?? searchTitle;
      final mAuthor =
          (match['author'] ?? match['authorName']) as String? ?? searchAuthor;
      final mNarrator =
          (match['narrator'] ?? match['narratorName']) as String?;
      final mDesc = match['description'] as String?;
      final mPub = match['publisher'] as String?;
      final mYear = match['publishedYear'] as String?;
      final mAsin = match['asin'] as String?;
      final mCover = (match['cover'] ?? match['image']) as String?;
      final mGenres = (match['genres'] as List<dynamic>?)?.cast<String>();

      String? mSeries;
      String? mSeriesPart;
      if (match['series'] != null) {
        if (match['series'] is String) {
          mSeries = match['series'] as String;
          mSeriesPart = match['volumeNumber']?.toString() ??
              match['seriesPart']?.toString();
        } else if (match['series'] is List &&
            (match['series'] as List).isNotEmpty) {
          final s0 = (match['series'] as List).first;
          if (s0 is Map) {
            mSeries = s0['name'] as String?;
            mSeriesPart = s0['sequence']?.toString();
          }
        }
      }

      GDriveBook? updated;
      String? foundLibId;
      await _updateBook(itemId, (current, libId) {
        foundLibId = libId;
        updated = current.copyWith(
          title: (overrideDetails != false && mTitle.isNotEmpty)
              ? mTitle
              : current.title,
          author: (overrideDetails != false && mAuthor.isNotEmpty)
              ? mAuthor
              : current.author,
          narrator: (overrideDetails != false &&
                  mNarrator != null &&
                  mNarrator.isNotEmpty)
              ? mNarrator
              : current.narrator,
          description:
              (overrideDetails != false && mDesc != null && mDesc.isNotEmpty)
                  ? mDesc
                  : current.description,
          publisher:
              (overrideDetails != false && mPub != null && mPub.isNotEmpty)
                  ? mPub
                  : current.publisher,
          publishedYear:
              (overrideDetails != false && mYear != null && mYear.isNotEmpty)
                  ? mYear
                  : current.publishedYear,
          asin: (overrideDetails != false && mAsin != null && mAsin.isNotEmpty)
              ? mAsin
              : current.asin,
          series:
              (overrideDetails != false && mSeries != null && mSeries.isNotEmpty)
                  ? mSeries
                  : current.series,
          seriesPart: (overrideDetails != false &&
                  mSeriesPart != null &&
                  mSeriesPart.isNotEmpty)
              ? mSeriesPart
              : current.seriesPart,
          genres: (overrideDetails != false &&
                  mGenres != null &&
                  mGenres.isNotEmpty)
              ? mGenres
              : current.genres,
        );
        return updated!;
      });

      if (overrideCover != false && mCover != null && mCover.isNotEmpty) {
        await MetadataOverrideService().save(itemId, {'coverUrl': mCover});
      }

      if (updated != null) {
        return {
          'updated': true,
          'libraryItem': updated!.toAbsItem(foundLibId ?? updated!.folderId),
        };
      }
    } catch (e) {
      debugPrint('[GDriveAPI] matchLibraryItem error: $e');
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> searchChapters(String asin, String region,
      {String? itemId}) async {
    final id = asin.trim();
    if (!RegExp(r'^[A-Za-z0-9]{10}$').hasMatch(id)) {
      return {'error': 'Invalid ASIN', 'stringKey': 'MessageChaptersNotFound'};
    }
    final regionsToTry = [region.toLowerCase(), 'us', 'uk', 'de', 'ca', 'au'];
    final seen = <String>{};
    final client = http.Client();
    try {
      for (final reg in regionsToTry) {
        if (!seen.add(reg)) continue;
        try {
          final uri =
              Uri.https('api.audnex.us', '/books/$id/chapters', {'region': reg});
          final r =
              await client.get(uri).timeout(const Duration(seconds: 15));
          if (r.statusCode == 200) {
            final data = jsonDecode(r.body);
            if (data is Map<String, dynamic> &&
                data['chapters'] is List &&
                (data['chapters'] as List).isNotEmpty) {
              return data;
            }
          }
        } catch (e) {
          debugPrint('[GDriveAPI] searchChapters error for region $reg: $e');
        }
      }
    } finally {
      client.close();
    }
    return {
      'error': 'Chapters not found',
      'stringKey': 'MessageChaptersNotFound'
    };
  }

  @override
  Future<bool> updateChapters(
      String itemId, List<Map<String, dynamic>> chapters) async {
    if (LocalLibraryService.isLocalItem(itemId)) {
      return LocalLibraryService.instance.updateLocalChapters(itemId, chapters);
    }
    debugPrint(
        '[GDriveAPI] updateChapters for $itemId: ${chapters.length} chapters');
    try {
      final success = await _updateBook(itemId, (current, libId) {
        double maxEnd = current.duration;
        for (final c in chapters) {
          final end = (c['end'] as num?)?.toDouble() ?? 0.0;
          if (end > maxEnd) maxEnd = end;
        }
        return current.copyWith(
          chapters: chapters,
          duration: maxEnd > 0 ? maxEnd : current.duration,
        );
      });
      return success;
    } catch (e) {
      debugPrint('[GDriveAPI] updateChapters error: $e');
      return false;
    }
  }

  @override
  Future<List<dynamic>> getUsers() async {
    final uid = _currentUser?.id ?? 'gdrive_user';
    return [
      {
        'id': uid,
        'username': _currentUser?.displayName ?? 'Google Drive User',
        'email': _currentUser?.email ?? '',
        'type': 'root',
      }
    ];
  }

  @override
  Future<List<dynamic>> getOnlineUsers() async => const [];

  @override
  Future<List<dynamic>> getBackups() async => const [];

  @override
  Future<List<dynamic>> getAllSessions({int limit = 25}) async {
    final res = await getAllSessionsPaged(itemsPerPage: limit);
    return (res?['sessions'] as List<dynamic>?) ?? const [];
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

    final uid = _currentUser?.id ?? 'gdrive_user';
    final currentUserMap = {
      'id': uid,
      'username': _currentUser?.displayName ?? 'Google Drive User',
    };
    for (final s in list) {
      s['user'] ??= currentUserMap;
      s['userId'] ??= uid;
    }

    var filtered = list;
    if (userId != null && userId.isNotEmpty) {
      filtered = list.where((s) {
        final sid = s['userId'] as String? ??
            (s['user'] as Map<String, dynamic>?)?['id'] as String?;
        return sid == userId;
      }).toList();
    }

    final total = filtered.length;
    final start = (page * itemsPerPage).clamp(0, total);
    final end = (start + itemsPerPage).clamp(0, total);
    return {
      'sessions': filtered.sublist(start, end),
      'total': total,
      'numPages': (total / itemsPerPage).ceil(),
      'page': page,
    };
  }

  @override
  Future<List<Map<String, dynamic>>?> getServerLogs() async {
    return await LogService().getLogEntriesForServerLogs();
  }

  @override
  Future<List<Map<String, dynamic>>?> getServerTasks() async => const [];

  @override
  Future<Map<String, dynamic>?> getLibraryStats(String libraryId) async {
    if (LocalLibraryService.isLocalLibrary(libraryId)) {
      return LocalLibraryService.instance.getLibraryStats(libraryId);
    }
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
    final books = _cachedBooksByLibrary[libraryId] ?? [];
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
    final books = _cachedBooksByLibrary[libraryId] ?? [];
    return books
        .where((b) => b.duration <= 0 || b.tracks.isEmpty)
        .length;
  }

  @override
  Future<List<dynamic>> getIssueItems(String libraryId) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return const [];
    final books = _cachedBooksByLibrary[libraryId] ?? [];
    final issueBooks = books.where((b) => b.duration <= 0 || b.tracks.isEmpty).toList();
    return issueBooks.map((b) => {
      'id': b.id,
      'libraryId': libraryId,
      'media': {
        'metadata': {
          'title': b.title,
          'authorName': b.author,
        },
        'numTracks': b.tracks.length,
        'duration': b.duration,
      },
      'missingParts': b.tracks.isEmpty
          ? ['Audio files missing']
          : ['Missing audio duration'],
    }).toList();
  }

  @override
  Future<Map<String, dynamic>?> getServerStats() async {
    final libs = await loadSavedLibraries();
    final bookLibs = libs.where((l) => (l['mediaType'] as String? ?? 'book') != 'podcast').toList();
    int totalBooks = 0;
    int totalAudioFiles = 0;
    int totalBookBytes = 0;
    double totalBookDur = 0.0;
    for (final l in bookLibs) {
      final id = l['id'] as String?;
      if (id == null) continue;
      final books = _cachedBooksByLibrary[id] ?? [];
      totalBooks += books.length;
      for (final b in books) {
        totalBookDur += b.duration;
        totalAudioFiles += b.tracks.length;
        for (final t in b.tracks) {
          totalBookBytes += (t.size > 0 ? t.size : 0);
        }
      }
    }

    await PodcastFeedService.instance.loadSubscribedShows();
    final shows = PodcastFeedService.instance.shows;
    int totalShows = shows.length;
    int totalEpisodes = 0;
    int totalPodcastBytes = 0;
    double totalPodcastDur = 0.0;
    for (final s in shows) {
      totalEpisodes += s.episodes.length;
      for (final ep in s.episodes) {
        totalPodcastDur += ep.duration;
        totalPodcastBytes += (ep.enclosureLength > 0 ? ep.enclosureLength : 0);
      }
    }

    final totalItems = totalBooks + totalShows;
    final totalFiles = totalAudioFiles + totalEpisodes;
    final totalSize = totalBookBytes + totalPodcastBytes;
    final totalDuration = totalBookDur + totalPodcastDur;

    return {
      'total': {
        'numItems': totalItems,
        'numAudioFiles': totalFiles,
        'totalSize': totalSize,
        'totalDuration': totalDuration,
      },
      'books': {
        'numItems': totalBooks,
        'numAudioFiles': totalAudioFiles,
        'totalSize': totalBookBytes,
        'totalDuration': totalBookDur,
      },
      'podcasts': {
        'numItems': totalShows,
        'numAudioFiles': totalEpisodes,
        'totalSize': totalPodcastBytes,
        'totalDuration': totalPodcastDur,
      },
    };
  }

  @override
  Future<Map<String, dynamic>?> getServerYearStats(int year) async => getMyYearStats(year);

  @override
  Future<Map<String, dynamic>?> getMyYearStats(int year) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statsSessionsKey);
    final sessions = raw != null
        ? (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>()
        : <Map<String, dynamic>>[];

    double totalTime = 0.0;
    int sessionCount = 0;
    for (final s in sessions) {
      final ca = (s['createdAt'] as num?)?.toInt();
      if (ca == null) continue;
      final dt = DateTime.fromMillisecondsSinceEpoch(ca);
      if (dt.year == year) {
        totalTime += (s['timeListening'] as num?)?.toDouble() ?? 0.0;
        sessionCount++;
      }
    }

    int booksAdded = 0;
    final authors = <String>{};
    for (final books in _cachedBooksByLibrary.values) {
      for (final b in books) {
        if (b.addedAt.year == year) {
          booksAdded++;
          if (b.author.isNotEmpty) authors.add(b.author.toLowerCase());
        }
      }
    }

    return {
      'totalListeningTime': totalTime,
      'numListeningSessions': sessionCount,
      'numBooksAdded': booksAdded,
      'numAuthorsAdded': authors.length,
    };
  }

  // ─── Destructive Maintenance / Reset Operations ───────────────────

  /// Reset all playback progress, bookmarks, and listening stats locally and on Cloud.
  static Future<void> resetAllProgressAndStats() async {
    final prefs = await SharedPreferences.getInstance();
    final allKeys = prefs.getKeys().toList();
    for (final k in allKeys) {
      if (k == PodcastFeedService.storageKey) continue;
      if (k.startsWith(_progressKeyPrefix) ||
          k.contains('progress_') ||
          k.contains('bookmark') ||
          k.startsWith('podcast_media_settings_') ||
          k == _statsTotalKey ||
          k == _statsDaysKey ||
          k == _statsItemsKey ||
          k == _statsSessionsKey ||
          k.contains('cached_stats') ||
          k.contains('cached_sessions') ||
          k.contains('stats_') ||
          k.contains('listening_')) {
        await prefs.remove(k);
      }
    }
    await PlayerSettings.resetStatsTimeSaved();
    await DirectCloudFeatures.instance.clearProgressAndStats();
    await FirebaseSyncService.instance.clearAllProgressAndStatsFromCloud();
    await PodcastFeedService.instance.clearAllPodcastProgress();
    onLibraryBooksUpdated?.call();
  }

  /// Remove all connected libraries and cached books database locally and on Cloud.
  static Future<void> removeAllLibrariesAndDb() async {
    final prefs = await SharedPreferences.getInstance();
    final allKeys = prefs.getKeys().toList();
    for (final k in allKeys) {
      if (k == _librariesPrefsKey ||
          k.startsWith('gdrive_cached_books_') ||
          k.startsWith('gdrive_changes_token_') ||
          k.startsWith('gdrive_scan_history_') ||
          k == 'gdrive_removed_books') {
        await prefs.remove(k);
      }
    }
    _cachedBooksByLibrary.clear();
    _rediscoveredBooksByLibrary.clear();
    _locallyRemovedBookIds.clear();
    _pendingRescanLibraries.clear();
    final podcastLib = {
      'id': PodcastFeedService.podcastLibraryId,
      'name': 'Podcasts',
      'mediaType': 'podcast',
      'icon': 'podcast',
      'folders': [],
    };
    await prefs.setString(_librariesPrefsKey, jsonEncode([podcastLib]));
    await FirebaseSyncService.instance.clearAllLibrariesAndBooksFromCloud();
    onLibraryBooksUpdated?.call();
  }

  /// Factory reset: wipe all credentials, settings, cache, local covers, and Cloud Firestore data.
  static Future<void> factoryReset() async {
    await FirebaseSyncService.instance.wipeAllUserDataFromCloud();

    try {
      final appDocDir = await getApplicationDocumentsDirectory();
      final coversDir = Directory('${appDocDir.path}/local_covers');
      if (await coversDir.exists()) {
        await coversDir.delete(recursive: true);
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error deleting local covers in factoryReset: $e');
    }

    _cachedBooksByLibrary.clear();
    _rediscoveredBooksByLibrary.clear();
    _locallyRemovedBookIds.clear();
    _pendingRescanLibraries.clear();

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
  Future<Map<String, dynamic>?> getMe() async {
    return {
      'id': 'gdrive_user',
      'username': _currentUser?.displayName ?? 'Google Drive User',
      'email': _currentUser?.email ?? '',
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
  }

  // ─── Google Drive & Local Scanning ─────────────────────────────────

  static bool _sameTrackIds(List<GDriveTrack> a, List<GDriveTrack> b) {
    if (a.length != b.length) return false;
    final idsA = a.map((t) => t.fileId).toSet();
    final idsB = b.map((t) => t.fileId).toSet();
    return idsA.length == idsB.length && idsA.containsAll(idsB);
  }

  static GDriveBook _mergeBookMetadata({
    required GDriveBook newBook,
    required GDriveBook oldBook,
  }) {
    final oldTotalBytes = oldBook.tracks.fold<int>(0, (s, t) => s + t.size);
    final oldBogusDur = oldBook.duration < 60 && oldTotalBytes > 500000;
    final oldHasValidTracks = oldBook.tracks.isNotEmpty &&
        !oldBook.tracks.any((t) => t.duration < 5 && t.size > 500000);
    final tracksUnchanged = _sameTrackIds(oldBook.tracks, newBook.tracks);

    List<GDriveTrack> mergedTracks;
    double mergedDuration;
    List<Map<String, dynamic>> mergedChapters;
    bool mergedEnriched;

    if (tracksUnchanged && oldHasValidTracks && !oldBogusDur) {
      mergedTracks = oldBook.tracks;
      mergedDuration = (!oldBogusDur && oldBook.duration >= 60)
          ? oldBook.duration
          : (newBook.duration > 0 ? newBook.duration : oldBook.duration);
      mergedChapters = (oldBook.chapters.isNotEmpty && !oldBogusDur)
          ? oldBook.chapters
          : newBook.chapters;
      mergedEnriched = oldBook.isEnriched && !oldBogusDur;
    } else {
      final oldById = {for (final t in oldBook.tracks) t.fileId: t};
      mergedTracks = newBook.tracks.map((nt) {
        final ot = oldById[nt.fileId];
        if (ot != null && ot.duration >= 5) {
          return nt.copyWith(
            duration: ot.duration,
            title: ot.title ?? nt.title,
            trackNumber: ot.trackNumber ?? nt.trackNumber,
            discNumber: ot.discNumber ?? nt.discNumber,
          );
        }
        return nt;
      }).toList();
      final sumDur = mergedTracks.fold<double>(0.0, (s, t) => s + t.duration);
      mergedDuration = sumDur > 0 ? sumDur : newBook.duration;
      mergedChapters = newBook.chapters;
      mergedEnriched =
          mergedTracks.isNotEmpty && mergedTracks.every((t) => t.duration >= 5);
    }

    return newBook.copyWith(
      title: (oldBook.title.isNotEmpty &&
              oldBook.title != 'Audiobook' &&
              oldBook.title != newBook.folderId &&
              !_isGarbled(oldBook.title))
          ? oldBook.title
          : newBook.title,
      author: (oldBook.author.isNotEmpty &&
              oldBook.author != 'Unknown Author' &&
              !_isGarbled(oldBook.author))
          ? oldBook.author
          : newBook.author,
      narrator: oldBook.narrator ?? newBook.narrator,
      description: oldBook.description ?? newBook.description,
      publishedYear: oldBook.publishedYear ?? newBook.publishedYear,
      publisher: oldBook.publisher ?? newBook.publisher,
      series: oldBook.series ?? newBook.series,
      seriesPart: oldBook.seriesPart ?? newBook.seriesPart,
      genres: oldBook.genres.isNotEmpty ? oldBook.genres : newBook.genres,
      asin: oldBook.asin ?? newBook.asin,
      coverFileId: oldBook.coverFileId ?? newBook.coverFileId,
      chapters: mergedChapters,
      duration: mergedDuration,
      tracks: mergedTracks,
      isEnriched: mergedEnriched,
      editedByUser: oldBook.editedByUser || newBook.editedByUser,
      fingerprint: tracksUnchanged
          ? (oldBook.fingerprint ?? newBook.fingerprint)
          : newBook.fingerprint,
    );
  }

  /// Validates that a cached book contains complete and non-corrupt track information
  /// so it can safely be retained without querying children over the network during fast resume.
  static bool isValidBookInCache(GDriveBook? b) {
    if (b == null) return false;
    if (b.title.trim().isEmpty || b.title == 'Audiobook') return false;
    if (b.tracks.isEmpty) return b.ebookFile != null;
    return b.tracks.every((t) => t.fileId.isNotEmpty && (t.size > 0 || t.duration > 0));
  }

  /// Fetches a new startPageToken from Google Drive Changes API.
  Future<String?> _fetchStartPageToken(
      http.Client client, Map<String, String> headers) async {
    try {
      final uri = Uri.parse(
          'https://www.googleapis.com/drive/v3/changes/startPageToken?supportsAllDrives=true');
      final res = await client.get(uri, headers: headers);
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final token = data['startPageToken'] as String?;
        debugPrint('[GDriveAPI] Fetched new startPageToken: $token');
        return token;
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error fetching startPageToken: $e');
    }
    return null;
  }

  /// Checks Google Drive Changes API for any file/folder changes since [pageToken].
  Future<
      ({
        bool hasChanges,
        String? newStartPageToken,
        bool tokenExpired,
        Set<String> changedFolderIds,
      })> _checkForChanges(
    http.Client client,
    Map<String, String> headers,
    String pageToken,
  ) async {
    try {
      String? curPage = pageToken;
      String? newStartToken;
      bool hasChanges = false;
      final changedFolderIds = <String>{};
      int pagesChecked = 0;

      while (curPage != null && pagesChecked < 10) {
        pagesChecked++;
        final uri = Uri.parse(
          'https://www.googleapis.com/drive/v3/changes'
          '?pageToken=$curPage'
          '&pageSize=1000'
          '&supportsAllDrives=true'
          '&includeItemsFromAllDrives=true'
          '&fields=nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,mimeType,trashed,parents))',
        );
        final res = await client.get(uri, headers: headers);
        if (res.statusCode == 410 || res.statusCode == 400) {
          debugPrint('[GDriveAPI] Changes pageToken expired or gone (${res.statusCode})');
          return (
            hasChanges: true,
            newStartPageToken: null,
            tokenExpired: true,
            changedFolderIds: const <String>{},
          );
        }
        if (res.statusCode != 200) {
          debugPrint('[GDriveAPI] Changes list returned status ${res.statusCode}');
          return (
            hasChanges: true,
            newStartPageToken: null,
            tokenExpired: false,
            changedFolderIds: const <String>{},
          );
        }

        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final changesList = data['changes'] as List<dynamic>? ?? [];
        if (changesList.isNotEmpty) {
          hasChanges = true;
          for (final ch in changesList) {
            if (ch is! Map) continue;
            final fileId = ch['fileId'] as String?;
            if (fileId != null && fileId.isNotEmpty) {
              changedFolderIds.add(fileId);
            }
            final file = ch['file'];
            if (file is Map) {
              final fId = file['id'] as String?;
              if (fId != null && fId.isNotEmpty) {
                changedFolderIds.add(fId);
              }
              final parents = file['parents'] as List<dynamic>?;
              if (parents != null) {
                for (final p in parents) {
                  if (p is String && p.isNotEmpty) {
                    changedFolderIds.add(p);
                  }
                }
              }
            }
          }
        }
        newStartToken = data['newStartPageToken'] as String?;
        curPage = data['nextPageToken'] as String?;
      }

      // Drive Changes API sometimes omits the 'parents' field for newly
      // created files (as opposed to moved/modified ones). To ensure the
      // right book folder cache is invalidated (e.g. when a new epub is
      // added to an existing audiobook folder), resolve the parent folder
      // IDs for all changed file IDs in parallel.
      if (changedFolderIds.isNotEmpty) {
        try {
          final toResolve = changedFolderIds.take(50).toList();
          final parentFetches = await Future.wait(
            toResolve.map((fileId) async {
              try {
                final uri = Uri.parse(
                  'https://www.googleapis.com/drive/v3/files/$fileId'
                  '?fields=id,parents&supportsAllDrives=true',
                );
                final r = await client.get(uri, headers: headers);
                if (r.statusCode == 200) {
                  final d = jsonDecode(r.body) as Map<String, dynamic>;
                  final p = d['parents'] as List<dynamic>?;
                  if (p != null) {
                    return p.whereType<String>().where((s) => s.isNotEmpty).toList();
                  }
                }
              } catch (_) {}
              return <String>[];
            }),
          );
          final parentIds = parentFetches.expand((l) => l).toSet();
          changedFolderIds.addAll(parentIds);
          if (parentIds.isNotEmpty) {
            debugPrint('[GDriveAPI] Resolved ${parentIds.length} parent folder IDs from changed file metadata.');
          }
        } catch (_) {}
      }

      return (
        hasChanges: hasChanges,
        newStartPageToken: newStartToken,
        tokenExpired: false,
        changedFolderIds: changedFolderIds,
      );
    } catch (e) {
      debugPrint('[GDriveAPI] Error checking changes: $e');
      return (
        hasChanges: true,
        newStartPageToken: null,
        tokenExpired: false,
        changedFolderIds: const <String>{},
      );
    }
  }

  Future<void> _scanAndEnrichLibrary(String libraryId,
      {bool forceRescan = false}) async {
    if (libraryId == PodcastFeedService.podcastLibraryId) return;
    if (_cancelledScanLibraryIds.contains(libraryId)) return;
    if (_scanningLibraries.contains(libraryId)) return;
    _scanningLibraries.add(libraryId);

    try {
      final prefs = await SharedPreferences.getInstance();
      final cacheKey = 'gdrive_cached_books_$libraryId';
      final libs = await loadSavedLibraries();
      final lib = libs.where((l) => l['id'] == libraryId).firstOrNull;
      if (lib == null || _cancelledScanLibraryIds.contains(libraryId)) {
        _scanningLibraries.remove(libraryId);
        _cachedBooksByLibrary.remove(libraryId);
        if (_scanningLibraries.isEmpty && _enrichingLibraries.isEmpty) {
          enrichmentNotifier.value = EnrichmentProgress.idle;
        }
        return;
      }

      // Snapshot existing saved books before any scan overwrites the cache so that
      // all existing enriched metadata, covers, tracks, chapters, and fingerprints
      // are preserved and immediately applied to discovered books.
      List<GDriveBook> previousBooks = _cachedBooksByLibrary[libraryId] ?? [];
      if (previousBooks.isEmpty) {
        final cachedJson = prefs.getString(cacheKey);
        if (cachedJson != null) {
          try {
            previousBooks = (jsonDecode(cachedJson) as List<dynamic>)
                .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
                .toList();
          } catch (_) {}
        }
      }
      final existingBooksMap = {for (final b in previousBooks) b.id: b};
      await prefs.setBool('gdrive_scan_completed_$libraryId', false);

      // Handle Local Storage Library
      if (lib['type'] == 'local' || libraryId.startsWith('local_lib_')) {
        final folderList = (lib['folders'] as List<dynamic>? ?? [])
            .map((f) => Map<String, dynamic>.from(f as Map))
            .toList();
        final foldersToScan = folderList.isNotEmpty
            ? folderList
            : [{'id': lib['folderId'], 'name': lib['name'], 'path': lib['folderId']}];

        var lastDiscoveryNotify = DateTime.now();
        final allLocalScanned = <GDriveBook>[];
        for (final f in foldersToScan) {
          if (_cancelledScanLibraryIds.contains(libraryId)) return;
          final path = (f['path'] ?? f['id']) as String? ?? '';
          if (path.isNotEmpty) {
            final scanned = await _scanLocalFolder(
              path,
              libraryId,
              onBookDiscovered: (book) async {
                if (_cancelledScanLibraryIds.contains(libraryId)) return;
                if (_locallyRemovedBookIds.contains(book.id)) return;
                final existing = existingBooksMap[book.id];
                final bookToSave = (existing != null)
                    ? _mergeBookMetadata(newBook: book, oldBook: existing)
                    : book;
                final current = _cachedBooksByLibrary[libraryId] ?? <GDriveBook>[];
                final idx = current.indexWhere((b) => b.id == bookToSave.id);
                if (idx == -1) {
                  current.add(bookToSave);
                  if (previousBooks.isEmpty) {
                    _cachedBooksByLibrary[libraryId] = List<GDriveBook>.from(current);
                    await prefs.setString(
                      cacheKey,
                      jsonEncode(current.map((b) => b.toJson()).toList()),
                    );
                    final now = DateTime.now();
                    if (now.difference(lastDiscoveryNotify).inMilliseconds >= 500) {
                      lastDiscoveryNotify = now;
                      onLibraryBooksUpdated?.call();
                    }
                  }
                }
              },
            );
            allLocalScanned.addAll(scanned);
          }
        }

        final filePaths = ((lib['filePaths'] as List<dynamic>?) ?? []).cast<String>();
        for (final path in filePaths) {
          final f = File(path);
          if (!await f.exists()) continue;
          final fname = path.split(Platform.pathSeparator).last;
          final title = fname.contains('.') ? fname.substring(0, fname.lastIndexOf('.')) : fname;
          final ext = fname.contains('.') ? '.${fname.split('.').last.toLowerCase()}' : '';
          final len = await f.length();
          final bookId = 'local_${path.hashCode.abs()}';
          if (allLocalScanned.any((b) => b.id == bookId)) continue;

          GDriveAudioMetadata? meta;
          try {
            meta = await GDriveMetadataParser.parseMetadata(
              fileUrl: path,
              extractCoverBytes: true,
            );
          } catch (_) {}

          String? coverFilePath;
          if (meta?.coverBytes != null && meta!.coverBytes!.isNotEmpty) {
            coverFilePath = await _saveLocalCoverBytes(bookId, meta.coverBytes!);
          }

          final parsedTitle = (meta?.title != null && meta!.title!.isNotEmpty) ? meta.title! : title;
          final parsedAuthor = (meta?.author != null && meta!.author!.isNotEmpty) ? meta.author! : 'Unknown Author';

          final track = GDriveTrack(
            index: 1,
            fileId: 'local_file_${path.hashCode.abs()}',
            filename: fname,
            mimeType: ext == '.m4b' || ext == '.m4a' ? 'audio/mp4' : 'audio/mpeg',
            size: len,
            isLocal: true,
            localPath: path,
            title: parsedTitle,
            duration: meta?.duration ?? 0.0,
          );
          var book = GDriveBook(
            id: bookId,
            folderId: libraryId,
            title: parsedTitle,
            author: parsedAuthor,
            narrator: meta?.narrator,
            description: meta?.description,
            publishedYear: meta?.publishedYear,
            publisher: meta?.publisher,
            series: meta?.series,
            seriesPart: meta?.seriesPart,
            genres: meta?.genres ?? const [],
            asin: meta?.asin,
            coverFileId: coverFilePath,
            tracks: [track],
            chapters: meta?.chapters ?? const [],
            duration: meta?.duration ?? 0.0,
            addedAt: DateTime.now(),
            isLocal: true,
            localPath: path,
            isEnriched: meta != null && meta.duration > 0,
          );
          book = book.copyWith(fingerprint: book.computeFingerprint());
          allLocalScanned.add(book);
        }

        final merged = allLocalScanned
            .where((b) => !_locallyRemovedBookIds.contains(b.id))
            .map((newB) {
          final oldB = existingBooksMap[newB.id];
          return (oldB != null)
              ? _mergeBookMetadata(newBook: newB, oldBook: oldB)
              : newB;
        }).toList();
        final rediscovered = allLocalScanned
            .where((b) => _locallyRemovedBookIds.contains(b.id))
            .toList();
        if (rediscovered.isNotEmpty) {
          _rediscoveredBooksByLibrary[libraryId] = rediscovered;
        } else {
          _rediscoveredBooksByLibrary.remove(libraryId);
        }
        rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);

        _cachedBooksByLibrary[libraryId] = merged;
        await prefs.setString(
          cacheKey,
          jsonEncode(merged.map((b) => b.toJson()).toList()),
        );
        await prefs.setBool('gdrive_scan_completed_$libraryId', true);
        await prefs.setInt('gdrive_last_scan_completed_at_$libraryId', DateTime.now().millisecondsSinceEpoch);
        onLibraryBooksUpdated?.call();
        _enrichBooksInBackground(libraryId, merged);
        return;
      }

      // Handle Google Drive Multi-Folder Library
      final folderList = (lib['folders'] as List<dynamic>? ?? [])
          .map((f) => Map<String, dynamic>.from(f as Map))
          .toList();
      final foldersToScan = folderList.isNotEmpty
          ? folderList
          : [{'id': lib['folderId'], 'name': lib['name']}];

      final token = await currentAccessToken();
      if (token == null || token.isEmpty) return;

      final client = http.Client();
      final headers = {'Authorization': 'Bearer $token'};
      try {
        // ── Google Drive Changes API Fast-Path Check ──
        final savedChangesToken = prefs.getString('gdrive_changes_token_$libraryId');
        final scanPreviouslyCompleted = prefs.getBool('gdrive_scan_completed_$libraryId') == true;
        final changedFolderIds = <String>{};

        if (!forceRescan &&
            scanPreviouslyCompleted &&
            savedChangesToken != null &&
            savedChangesToken.isNotEmpty &&
            previousBooks.isNotEmpty) {
          final checkResult = await _checkForChanges(client, headers, savedChangesToken);
          if (checkResult.tokenExpired) {
            await prefs.remove('gdrive_changes_token_$libraryId');
          } else if (!checkResult.hasChanges) {
            debugPrint('[GDriveAPI] Changes API: 0 changes detected in library $libraryId. Fast path complete!');
            if (checkResult.newStartPageToken != null &&
                checkResult.newStartPageToken != savedChangesToken) {
              await prefs.setString(
                'gdrive_changes_token_$libraryId',
                checkResult.newStartPageToken!,
              );
            }
            await prefs.setBool('gdrive_scan_completed_$libraryId', true);
            await prefs.setInt(
              'gdrive_last_scan_completed_at_$libraryId',
              DateTime.now().millisecondsSinceEpoch,
            );
            onLibraryBooksUpdated?.call();
            if (previousBooks.any((b) => !b.isEnriched)) {
              _enrichBooksInBackground(libraryId, previousBooks);
            }
            return;
          } else {
            changedFolderIds.addAll(checkResult.changedFolderIds);
            debugPrint('[GDriveAPI] Changes detected (${changedFolderIds.length} changed folder/file IDs). Proceeding with targeted BFS scan.');
            if (checkResult.newStartPageToken != null) {
              await prefs.setString(
                'gdrive_changes_token_$libraryId',
                checkResult.newStartPageToken!,
              );
            }
          }
        }

        var lastDiscoveryNotify = DateTime.now();
        int unflushedDiscoveredCount = 0;
        final allScanned = <GDriveBook>[];
        final discoveredBooks = <GDriveBook>[];
        final seenDiscoveredIds = <String>{};

        enrichmentNotifier.value = EnrichmentProgress(
          isScanning: true,
          done: 0,
          total: 0,
          libraryId: libraryId,
        );

        for (final folderEntry in foldersToScan) {
          if (_cancelledScanLibraryIds.contains(libraryId)) return;
          final fId = folderEntry['id'] as String? ?? '';
          if (fId.isEmpty) continue;

          try {
            final scanned = await _scanFolder(
              client,
              headers,
              fId,
              libraryId,
              existingBooksMap: existingBooksMap,
              forceRescan: forceRescan,
              changedFolderIds: changedFolderIds,
              onBookDiscovered: (book) async {
                if (_cancelledScanLibraryIds.contains(libraryId)) return;
                if (_locallyRemovedBookIds.contains(book.id)) return;
                final existing = existingBooksMap[book.id];
                final bookToSave = (existing != null)
                    ? _mergeBookMetadata(newBook: book, oldBook: existing)
                    : book;
                if (seenDiscoveredIds.add(bookToSave.id)) {
                  discoveredBooks.add(bookToSave);
                  unflushedDiscoveredCount++;

                  // Only replace in-memory cache incrementally if this was an initial scan (no prior books)
                  if (previousBooks.isEmpty) {
                    _cachedBooksByLibrary[libraryId] = List<GDriveBook>.from(discoveredBooks);
                  }

                  final now = DateTime.now();
                  if (unflushedDiscoveredCount >= 20 ||
                      now.difference(lastDiscoveryNotify).inMilliseconds >= 1200) {
                    unflushedDiscoveredCount = 0;
                    lastDiscoveryNotify = now;
                    if (previousBooks.isEmpty) {
                      await prefs.setString(
                        cacheKey,
                        jsonEncode(discoveredBooks.map((b) => b.toJson()).toList()),
                      );
                      onLibraryBooksUpdated?.call();
                    }
                    enrichmentNotifier.value = EnrichmentProgress(
                      isScanning: true,
                      done: discoveredBooks.length,
                      total: discoveredBooks.length,
                      libraryId: libraryId,
                    );
                  }
                }
              },
            );
            allScanned.addAll(scanned);
            _libraryErrors.remove(libraryId);
          } catch (folderErr) {
            debugPrint('[GDriveAPI] Error scanning folder $fId in $libraryId: $folderErr');
            _libraryErrors[libraryId] = 'Folder unavailable or moved to trash';
          }
        }

        if (allScanned.isNotEmpty ||
            (_cachedBooksByLibrary[libraryId]?.isEmpty ?? true)) {
          final scannedIds = allScanned.map((b) => b.id).toSet();

          final merged = allScanned
              .where((newB) => !_locallyRemovedBookIds.contains(newB.id))
              .map((newB) {
            final oldB = existingBooksMap[newB.id];
            return (oldB != null)
                ? _mergeBookMetadata(newBook: newB, oldBook: oldB)
                : newB;
          }).toList();

          // Retain downloaded books if removed from Google Drive
          for (final oldB in existingBooksMap.values) {
            if (!scannedIds.contains(oldB.id) &&
                !_locallyRemovedBookIds.contains(oldB.id)) {
              if (DownloadService().isDownloaded(oldB.id)) {
                merged.add(oldB.copyWith(isDeviceOnly: true));
              }
            }
          }

          final rediscovered = allScanned
              .where((b) => _locallyRemovedBookIds.contains(b.id))
              .toList();
          if (rediscovered.isNotEmpty) {
            _rediscoveredBooksByLibrary[libraryId] = rediscovered;
          } else {
            _rediscoveredBooksByLibrary.remove(libraryId);
          }
          rediscoveredBooksNotifier.value = Map.from(_rediscoveredBooksByLibrary);

          final bool booksChanged = forceRescan ||
              merged.length != previousBooks.length ||
              merged.any((b) {
                final old = existingBooksMap[b.id];
                if (old == null) return true;
                if (old.ebookFile?['ino'] != b.ebookFile?['ino']) return true;
                if (old.coverFileId != b.coverFileId) return true;
                if (!_sameTrackIds(old.tracks, b.tracks)) return true;
                return false;
              });

          _cachedBooksByLibrary[libraryId] = merged;
          await prefs.setString(
            cacheKey,
            jsonEncode(merged.map((b) => b.toJson()).toList()),
          );
          final startToken = await _fetchStartPageToken(client, headers);
          if (startToken != null) {
            await prefs.setString('gdrive_changes_token_$libraryId', startToken);
          }
          await prefs.setBool('gdrive_scan_completed_$libraryId', true);
          await prefs.setInt('gdrive_last_scan_completed_at_$libraryId', DateTime.now().millisecondsSinceEpoch);
          if (booksChanged || previousBooks.isEmpty) {
            onLibraryBooksUpdated?.call();
          }
          _enrichBooksInBackground(libraryId, merged);
        }
      } finally {
        client.close();
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error scanning library $libraryId: $e');
      _libraryErrors[libraryId] = 'Error accessing Google Drive folder';
    } finally {
      _scanningLibraries.remove(libraryId);
      if (_scanningLibraries.isEmpty && _enrichingLibraries.isEmpty) {
        enrichmentNotifier.value = EnrichmentProgress.idle;
      } else if (_scanningLibraries.isEmpty && enrichmentNotifier.value.isScanning) {
        enrichmentNotifier.value = _enrichingLibraries.isNotEmpty
            ? EnrichmentProgress(
                isScanning: false,
                isEnriching: true,
                stage: 'audio',
                done: 0,
                total: enrichmentNotifier.value.total,
                libraryId: libraryId,
              )
            : EnrichmentProgress.idle;
      }
    }
  }

  Future<List<GDriveBook>> _scanLocalFolder(
    String rootPath,
    String libraryId, {
    Future<void> Function(GDriveBook book)? onBookDiscovered,
  }) async {
    final books = <GDriveBook>[];
    if (_cancelledScanLibraryIds.contains(libraryId)) return books;
    final rootDir = Directory(rootPath);
    if (!await rootDir.exists()) return books;

    final audioExtensions = {'.m4b', '.mp3', '.m4a', '.flac', '.opus', '.aac', '.ogg'};

    try {
      final allEntries = await rootDir.list(recursive: true, followLinks: false).toList();
      final allAudioFiles = allEntries.whereType<File>().where((f) {
        final ext = f.path.contains('.') ? '.${f.path.split('.').last.toLowerCase()}' : '';
        return audioExtensions.contains(ext);
      }).toList();

      if (allAudioFiles.isEmpty) return books;

      final folderToTracks = <String, List<File>>{};
      final standaloneRootFiles = <File>[];

      for (final f in allAudioFiles) {
        if (f.parent.path == rootDir.path) {
          standaloneRootFiles.add(f);
        } else {
          var bookDir = f.parent;
          final parentName = bookDir.path.split(Platform.pathSeparator).last.toLowerCase();
          if (RegExp(r'^(cd|disc|disk)\s*\d+$').hasMatch(parentName) && bookDir.parent.path != rootDir.path) {
            bookDir = bookDir.parent;
          }
          folderToTracks.putIfAbsent(bookDir.path, () => []).add(f);
        }
      }

      // 1. Process folder-based books
      for (final entry in folderToTracks.entries) {
        final bookFolderPath = entry.key;
        final files = entry.value;
        var folderName = bookFolderPath.split(Platform.pathSeparator).last;
        final tracks = <GDriveTrack>[];
        int trackIdx = 1;
        for (final f in files) {
          final fname = f.path.split(Platform.pathSeparator).last;
          final len = await f.length();
          tracks.add(GDriveTrack(
            index: trackIdx++,
            fileId: 'local_file_${f.path.hashCode.abs()}',
            filename: fname,
            mimeType: fname.endsWith('.m4b') || fname.endsWith('.m4a') ? 'audio/mp4' : 'audio/mpeg',
            size: len,
            isLocal: true,
            localPath: f.path,
          ));
        }
        tracks.sort(_compareGDriveTracks);
        for (var ti = 0; ti < tracks.length; ti++) {
          tracks[ti] = tracks[ti].copyWith(index: ti + 1);
        }

        final bookId = 'local_${bookFolderPath.hashCode.abs()}';

        // Check for local cover image in folder
        String? coverFilePath;
        try {
          final folderEntries = Directory(bookFolderPath).listSync(followLinks: false);
          for (final fe in folderEntries) {
            if (fe is File) {
              final lower = fe.path.toLowerCase();
              if (lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png') || lower.endsWith('.webp')) {
                coverFilePath = fe.path;
                break;
              }
            }
          }
        } catch (_) {}

        String author = 'Unknown Author';
        String? narrator;
        String? description;
        String? publishedYear;
        String? publisher;
        String? series;
        String? seriesPart;
        List<String> genres = const [];
        String? asin;
        List<Map<String, dynamic>> chapters = const [];
        double totalDuration = 0.0;

        // Try extracting metadata from first track
        if (files.isNotEmpty) {
          try {
            final m = await GDriveMetadataParser.parseMetadata(
              fileUrl: files.first.path,
              extractCoverBytes: coverFilePath == null,
            );
            if (m != null) {
              if (m.title != null && m.title!.isNotEmpty && files.length == 1) {
                folderName = m.title!;
              }
              if (m.author != null && m.author!.isNotEmpty) author = m.author!;
              narrator = m.narrator;
              description = m.description;
              publishedYear = m.publishedYear;
              publisher = m.publisher;
              series = m.series;
              seriesPart = m.seriesPart;
              genres = m.genres;
              asin = m.asin;
              chapters = m.chapters;
              totalDuration = m.duration;

              if (coverFilePath == null && m.coverBytes != null && m.coverBytes!.isNotEmpty) {
                coverFilePath = await _saveLocalCoverBytes(bookId, m.coverBytes!);
              }
            }
          } catch (_) {}
        }

        var book = GDriveBook(
          id: bookId,
          folderId: bookFolderPath,
          rootFolderId: rootPath,
          title: folderName,
          author: author,
          narrator: narrator,
          description: description,
          publishedYear: publishedYear,
          publisher: publisher,
          series: series,
          seriesPart: seriesPart,
          genres: genres,
          asin: asin,
          coverFileId: coverFilePath,
          tracks: tracks,
          chapters: chapters,
          duration: totalDuration,
          addedAt: DateTime.now(),
          isLocal: true,
          localPath: bookFolderPath,
          isEnriched: totalDuration > 0,
        );
        book = book.copyWith(fingerprint: book.computeFingerprint());
        books.add(book);
        await onBookDiscovered?.call(book);
      }

      // 2. Process standalone files directly in root directory
      for (final entry in standaloneRootFiles) {
        final ext = entry.path.contains('.') ? '.${entry.path.split('.').last.toLowerCase()}' : '';
        final fname = entry.path.split(Platform.pathSeparator).last;
        final title = fname.contains('.') ? fname.substring(0, fname.lastIndexOf('.')) : fname;
        final len = await entry.length();
        final bookId = 'local_${entry.path.hashCode.abs()}';

        GDriveAudioMetadata? meta;
        try {
          meta = await GDriveMetadataParser.parseMetadata(
            fileUrl: entry.path,
            extractCoverBytes: true,
          );
        } catch (_) {}

        String? coverFilePath;
        if (meta?.coverBytes != null && meta!.coverBytes!.isNotEmpty) {
          coverFilePath = await _saveLocalCoverBytes(bookId, meta.coverBytes!);
        }

        final parsedTitle = (meta?.title != null && meta!.title!.isNotEmpty) ? meta.title! : title;
        final parsedAuthor = (meta?.author != null && meta!.author!.isNotEmpty) ? meta.author! : 'Unknown Author';

        final track = GDriveTrack(
          index: 1,
          fileId: 'local_file_${entry.path.hashCode.abs()}',
          filename: fname,
          mimeType: ext == '.m4b' || ext == '.m4a' ? 'audio/mp4' : 'audio/mpeg',
          size: len,
          isLocal: true,
          localPath: entry.path,
          title: parsedTitle,
          duration: meta?.duration ?? 0.0,
        );

        var book = GDriveBook(
          id: bookId,
          folderId: rootPath,
          rootFolderId: rootPath,
          title: parsedTitle,
          author: parsedAuthor,
          narrator: meta?.narrator,
          description: meta?.description,
          publishedYear: meta?.publishedYear,
          publisher: meta?.publisher,
          series: meta?.series,
          seriesPart: meta?.seriesPart,
          genres: meta?.genres ?? const [],
          asin: meta?.asin,
          coverFileId: coverFilePath,
          tracks: [track],
          chapters: meta?.chapters ?? const [],
          duration: meta?.duration ?? 0.0,
          addedAt: DateTime.now(),
          isLocal: true,
          localPath: entry.path,
          isEnriched: meta != null && meta.duration > 0,
        );
        book = book.copyWith(fingerprint: book.computeFingerprint());
        books.add(book);
        await onBookDiscovered?.call(book);
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error scanning local folder $rootPath: $e');
    }
    return books;
  }

  /// Play an audio file (.m4b, .mp3, etc.) directly when opened from an external app.
  static Future<Map<String, dynamic>?> playDirectAudioFile(Uri uri) async {
    try {
      final path = uri.scheme == 'file' ? uri.toFilePath() : uri.toString();
      final meta = await GDriveMetadataParser.parseMetadata(fileUrl: path);
      final fname = path.split(Platform.pathSeparator).last;
      final title = (meta?.title != null && meta!.title!.isNotEmpty)
          ? meta.title!
          : (fname.contains('.') ? fname.substring(0, fname.lastIndexOf('.')) : fname);

      final track = GDriveTrack(
        index: 1,
        fileId: 'direct_${path.hashCode.abs()}',
        filename: fname,
        mimeType: path.endsWith('.mp3') ? 'audio/mpeg' : 'audio/mp4',
        duration: meta?.duration ?? 0.0,
        size: 0,
        isLocal: true,
        localPath: path,
        title: title,
      );

      final book = GDriveBook(
        id: 'direct_${path.hashCode.abs()}',
        folderId: 'direct_play',
        title: title,
        author: meta?.author ?? 'Unknown Author',
        narrator: meta?.narrator,
        tracks: [track],
        chapters: meta?.chapters ?? const [],
        duration: meta?.duration ?? 0.0,
        addedAt: DateTime.now(),
        isLocal: true,
        localPath: path,
        isEnriched: true,
      );

      final item = book.toAbsItem('local_direct');
      unawaited(addLocalAudioFiles(filePaths: [path]));
      return item;
    } catch (e) {
      debugPrint('[GDriveAPI] playDirectAudioFile error: $e');
      return null;
    }
  }

  Future<List<GDriveBook>> _loadOrScanAllLibraries() async {
    final libs = await loadSavedLibraries();
    final allBooks = <GDriveBook>[];
    final seenIds = <String>{};

    for (final lib in libs) {
      final id = lib['id'] as String;
      if (id == PodcastFeedService.podcastLibraryId || id == allLibrariesId) continue;
      final books = await _loadOrScanBooksForLibrary(id);
      for (final b in books) {
        if (seenIds.add(b.id)) {
          allBooks.add(b);
        }
      }
    }
    return allBooks;
  }

  Future<List<GDriveBook>> _loadOrScanBooksForLibrary(
    String libraryId, {
    bool forceRescan = false,
  }) async {
    if (libraryId == allLibrariesId) {
      return _loadOrScanAllLibraries();
    }
    if (libraryId == PodcastFeedService.podcastLibraryId ||
        LocalLibraryService.isLocalLibrary(libraryId)) {
      return [];
    }

    final libs = await loadSavedLibraries();
    final exists = libs.any((l) => l['id'] == libraryId) || libraryId == PodcastFeedService.podcastLibraryId;
    if (!exists) {
      debugPrint('[GDriveAPI] Library $libraryId is no longer in saved libraries. Aborting scan/load.');
      _scanningLibraries.remove(libraryId);
      _enrichingLibraries.remove(libraryId);
      if (_scanningLibraries.isEmpty && _enrichingLibraries.isEmpty) {
        enrichmentNotifier.value = EnrichmentProgress.idle;
      }
      return [];
    }
    _cancelledScanLibraryIds.remove(libraryId);

    final prefs = await SharedPreferences.getInstance();
    final savedRemoved = prefs.getStringList('gdrive_removed_books');
    if (savedRemoved != null) {
      _locallyRemovedBookIds.addAll(savedRemoved);
    }

    final isScanComplete = prefs.getBool('gdrive_scan_completed_$libraryId') ?? false;
    final shouldRescan =
        forceRescan || !isScanComplete || _pendingRescanLibraries.remove(libraryId);
    if (!shouldRescan && _cachedBooksByLibrary.containsKey(libraryId)) {
      final list = _cachedBooksByLibrary[libraryId]!;
      list.removeWhere((b) => _locallyRemovedBookIds.contains(b.id));
      final unenriched = list.where((b) => !b.isEnriched).toList();
      if (unenriched.isNotEmpty && !_enrichingLibraries.contains(libraryId) && !_scanningLibraries.contains(libraryId)) {
        _enrichBooksInBackground(libraryId, list);
      }
      return list;
    }

    final cacheKey = 'gdrive_cached_books_$libraryId';

    var currentBooks = _cachedBooksByLibrary[libraryId];
    if (currentBooks == null || currentBooks.isEmpty) {
      final cachedJson = prefs.getString(cacheKey);
      if (cachedJson != null) {
        try {
          currentBooks = (jsonDecode(cachedJson) as List<dynamic>)
              .map((e) => GDriveBook.fromJson(e as Map<String, dynamic>))
              .toList();
          currentBooks.removeWhere((b) => _locallyRemovedBookIds.contains(b.id));
          bool cacheResorted = false;
          for (var i = 0; i < currentBooks.length; i++) {
            var b = currentBooks[i];
            if (_isGarbled(b.title)) {
              final recovered = _recoverGarbledTitle(
                b.title,
                b.tracks,
                b.folderId,
              );
              b = b.copyWith(title: recovered);
              currentBooks[i] = b;
              cacheResorted = true;
            }
            if (_isGarbled(b.author)) {
              b = b.copyWith(
                author: b.author.replaceAll(RegExp(r'[\x00\uFFFD\uFEFF]'), '').trim(),
              );
              currentBooks[i] = b;
              cacheResorted = true;
            }
            // Heal bogus durations (e.g. from Xing frame bug)
            final totalBytes = b.tracks.fold<int>(0, (sum, t) => sum + t.size);
            final isBogusDur = b.duration < 60 && totalBytes > 500000;
            final hasBogusTracks = b.tracks.any((t) => t.duration < 5 && t.size > 500000);
            if (isBogusDur || hasBogusTracks) {
              final healedTracks = b.tracks.map((t) {
                if (t.duration < 5 && t.size > 0) {
                  return t.copyWith(
                    duration: _estimateDurationFromSize(t.size, t.filename),
                  );
                }
                return t;
              }).toList();
              final healedDur = healedTracks.fold<double>(0.0, (sum, t) => sum + t.duration);
              b = b.copyWith(
                tracks: healedTracks,
                duration: healedDur > 0 ? healedDur : b.duration,
                isEnriched: false,
              );
              currentBooks[i] = b;
              cacheResorted = true;
            }
            if (b.tracks.length > 1) {
              final sortedTracks = List<GDriveTrack>.from(b.tracks)
                ..sort(_compareGDriveTracks);
              for (var ti = 0; ti < sortedTracks.length; ti++) {
                sortedTracks[ti] = sortedTracks[ti].copyWith(index: ti + 1);
              }
              final newChaps = <Map<String, dynamic>>[];
              var curSec = 0.0;
              for (var ci = 0; ci < sortedTracks.length; ci++) {
                final t = sortedTracks[ci];
                final chapTitle = _trackChapterTitle(t, ci);
                final dur = t.duration >= 10.0
                    ? t.duration
                    : _estimateDurationFromSize(t.size, t.filename);
                newChaps.add({
                  'id': ci,
                  'start': curSec,
                  'end': curSec + dur,
                  'title': chapTitle,
                });
                curSec += dur;
              }
              final bool hasExplicitChapters = b.chapters.length == sortedTracks.length &&
                  b.chapters.every((c) =>
                      (c['title'] as String? ?? '').isNotEmpty &&
                      !(c['title'] as String).startsWith('Part '));
              currentBooks[i] = b.copyWith(
                tracks: sortedTracks,
                chapters: hasExplicitChapters ? b.chapters : newChaps,
              );
              cacheResorted = true;
              unawaited(SessionCache.clear(itemId: b.id));
            }
          }
          if (cacheResorted) {
            unawaited(prefs.setString(
              cacheKey,
              jsonEncode(currentBooks.map((b) => b.toJson()).toList()),
            ));
          }
          _cachedBooksByLibrary[libraryId] = currentBooks;
        } catch (e) {
          debugPrint(
              '[GDriveAPI] Error parsing cached books for $libraryId: $e');
        }
      }
    }

    if (currentBooks != null && currentBooks.isNotEmpty) {
      if (shouldRescan) {
        unawaited(_scanAndEnrichLibrary(libraryId));
      } else {
        // Resume background enrichment for any unenriched books on startup
        final unenriched = currentBooks.where((b) => !b.isEnriched).toList();
        if (unenriched.isNotEmpty && !_enrichingLibraries.contains(libraryId) && !_scanningLibraries.contains(libraryId)) {
          _enrichBooksInBackground(libraryId, currentBooks);
        }
      }
      return currentBooks;
    }

    if (_scanningLibraries.contains(libraryId)) {
      return _cachedBooksByLibrary[libraryId] ?? [];
    }

    // Initial load: start scan and wait up to 3 seconds for first batch to arrive
    unawaited(_scanAndEnrichLibrary(libraryId));
    for (var w = 0; w < 30; w++) {
      if ((_cachedBooksByLibrary[libraryId]?.isNotEmpty ?? false) ||
          !_scanningLibraries.contains(libraryId)) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    return _cachedBooksByLibrary[libraryId] ?? [];
  }

  static String? _parseStringField(dynamic value) {
    if (value == null) return null;
    if (value is String) {
      final t = value.trim();
      return t.isEmpty ? null : t;
    }
    if (value is List) {
      final items = value
          .map((e) {
            if (e == null) return null;
            if (e is Map) {
              return (e['name'] ?? e['title'] ?? e['id'])?.toString().trim();
            }
            return e.toString().trim();
          })
          .where((s) => s != null && s.isNotEmpty)
          .cast<String>()
          .toList();
      if (items.isNotEmpty) return items.join(', ');
      return null;
    }
    if (value is Map) {
      return (value['name'] ?? value['title'] ?? value['id'])?.toString().trim();
    }
    final s = value.toString().trim();
    return s.isEmpty ? null : s;
  }

  static List<String> _parseGenresField(dynamic value) {
    if (value == null) return const [];
    if (value is List) {
      return value
          .map((e) => e?.toString().trim() ?? '')
          .where((s) => s.isNotEmpty)
          .toList();
    }
    if (value is String) {
      return value
          .split(RegExp(r'[,;/]'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return const [];
  }

  static List<Map<String, dynamic>> _parseChaptersField(dynamic value) {
    if (value == null || value is! List) return const [];
    final list = <Map<String, dynamic>>[];
    for (final item in value) {
      if (item is Map) {
        list.add(Map<String, dynamic>.from(item));
      }
    }
    return list;
  }

  static _SafeMetadata _parseMetadataSafe(Map<String, dynamic>? json) {
    if (json == null) return const _SafeMetadata();

    final title = _parseStringField(json['title']);
    final author = _parseStringField(json['author']) ??
        _parseStringField(json['authors']);
    final narrator = _parseStringField(json['narrator']) ??
        _parseStringField(json['narrators']);
    final description = _parseStringField(json['description']);
    final publishedYear = json['publishedYear']?.toString() ??
        json['year']?.toString();
    final publisher = _parseStringField(json['publisher']);

    String? series = _parseStringField(json['series']);
    String? seriesPart = json['seriesPart']?.toString() ??
        json['sequence']?.toString() ??
        json['part']?.toString();

    final rawSeries = json['series'];
    if (rawSeries is List && rawSeries.isNotEmpty) {
      final first = rawSeries.first;
      if (first is Map) {
        series = _parseStringField(first['name'] ?? first['title']) ?? series;
        seriesPart ??=
            (first['sequence'] ?? first['part'])?.toString();
      } else if (first is String) {
        series = first.trim();
      }
    }

    final genres = _parseGenresField(json['genres'] ?? json['genre']);
    final asin = _parseStringField(json['asin']);
    final duration = (json['duration'] as num?)?.toDouble() ?? 0.0;
    final chapters = _parseChaptersField(json['chapters']);

    return _SafeMetadata(
      title: title,
      author: author,
      narrator: narrator,
      description: description,
      publishedYear: publishedYear,
      publisher: publisher,
      series: series,
      seriesPart: seriesPart,
      genres: genres,
      asin: asin,
      duration: duration,
      chapters: chapters,
    );
  }

  @visibleForTesting
  static bool isDiscFolderForTest(String name) => _isDiscFolder(name);

  static bool _isDiscFolder(String name) {
    final lower = name.toLowerCase().trim();
    // 1. Disc / CD / Disk: "cd 1", "cd1", "cd 01", "disc 1", "disc 1 of 2", "disk 2", "disc-1"
    if (RegExp(r'^(?:cd|disc|disk)[\s._-]*(?:\d+|[a-d])(?:\s*(?:of|_|-)\s*\d+)?$',
            caseSensitive: false)
        .hasMatch(lower)) {
      return true;
    }
    // 2. Part / Pt / Vol / Volume: "part 1", "part 1 of 2", "pt 2", "vol 1", "volume 2", "part i"
    if (RegExp(r'^(?:part|pt|vol|volume)[\s._-]*(?:\d+|[a-d]|[ivxlcdm]+)(?:\s*(?:of|_|-)\s*\d+)?$',
            caseSensitive: false)
        .hasMatch(lower)) {
      return true;
    }
    // 3. Chapter / Ch: "chapter 1", "ch 01", "chapter two", "chapter twelve - ...", "chapters 1-10"
    if (RegExp(r'^(?:chapter|ch)s?[\s._-]*(?:\d+|[a-z]+).*$',
            caseSensitive: false)
        .hasMatch(lower)) {
      return true;
    }
    // 4. Side / Act / Session: "side a", "act 1", "session 1"
    if (RegExp(r'^(?:side|act|session)[\s._-]*(?:\d+|[a-d]|[ivxlcdm]+)$',
            caseSensitive: false)
        .hasMatch(lower)) {
      return true;
    }
    // 5. Container folders for audio tracks: "audio", "mp3", "tracks", "audio files", "files"
    if (RegExp(r'^(?:audio|mp3|tracks|audio[\s._-]*files|files)$',
            caseSensitive: false)
        .hasMatch(lower)) {
      return true;
    }
    return false;
  }

  Future<GDriveBook> _createBookFromSingleAudio({
    required Map<String, dynamic> audioFile,
    required String parentFolderId,
    String? rootFolderId,
    required String defaultAuthor,
    String? coverFileId,
  }) async {
    final fileId = audioFile['id'] as String? ?? '';
    final fname = audioFile['name'] as String? ?? 'Untitled';
    final title = fname.contains('.')
        ? fname.substring(0, fname.lastIndexOf('.'))
        : fname;
    return _createBookFromAudio(
      id: fileId,
      folderId: parentFolderId,
      rootFolderId: rootFolderId,
      defaultTitle: title,
      defaultAuthor: defaultAuthor,
      coverFileId: coverFileId,
      audioFiles: [audioFile],
      fastScanOnly: true,
    );
  }

  Future<List<GDriveBook>> _scanFolder(
    http.Client client,
    Map<String, String> headers,
    String rootFolderId,
    String libraryId, {
    Map<String, GDriveBook> existingBooksMap = const {},
    bool forceRescan = false,
    Set<String> changedFolderIds = const {},
    Future<void> Function(GDriveBook book)? onBookDiscovered,
  }) async {
    if (_cancelledScanLibraryIds.contains(libraryId)) return [];
    try {
      debugPrint(
          '[GDriveAPI] Starting recursive scan for library $libraryId (root: $rootFolderId)');
      final visited = <String>{};
      final books = await _scanDirectory(
        client: client,
        headers: headers,
        folderId: rootFolderId,
        rootFolderId: rootFolderId,
        libraryId: libraryId,
        folderName: '',
        parentName: '',
        visited: visited,
        depth: 0,
        existingBooksMap: existingBooksMap,
        forceRescan: forceRescan,
        changedFolderIds: changedFolderIds,
        onBookDiscovered: onBookDiscovered,
      );
      debugPrint(
          '[GDriveAPI] Completed scan for library $libraryId: found ${books.length} books');
      return books;
    } catch (e, st) {
      debugPrint('[GDriveAPI] Error scanning root folder $rootFolderId: $e\n$st');
      return [];
    }
  }

  Future<List<GDriveBook>> _scanDirectory({
    required http.Client client,
    required Map<String, String> headers,
    required String folderId,
    required String rootFolderId,
    required String libraryId,
    required String folderName,
    required String parentName,
    required Set<String> visited,
    String? inheritedCoverId,
    int depth = 0,
    Map<String, GDriveBook> existingBooksMap = const {},
    bool forceRescan = false,
    Set<String> changedFolderIds = const {},
    Future<void> Function(GDriveBook book)? onBookDiscovered,
  }) async {
    final books = <GDriveBook>[];
    if (_cancelledScanLibraryIds.contains(libraryId)) return books;

    var currentQueue = <_ScanFolderItem>[
      _ScanFolderItem(
        id: folderId,
        name: folderName,
        parentName: parentName,
        coverId: inheritedCoverId,
        depth: depth,
      ),
    ];
    visited.add(folderId);

    const int batchSize = 25;

    while (currentQueue.isNotEmpty) {
      if (_cancelledScanLibraryIds.contains(libraryId)) return books;

      final nextQueue = <_ScanFolderItem>[];

      for (var i = 0; i < currentQueue.length; i += (batchSize * 4)) {
        if (_cancelledScanLibraryIds.contains(libraryId)) return books;

        final groupEnd = min(i + (batchSize * 4), currentQueue.length);
        final group = currentQueue.sublist(i, groupEnd);

        final batches = <List<_ScanFolderItem>>[];
        for (var bIdx = 0; bIdx < group.length; bIdx += batchSize) {
          batches.add(group.sublist(bIdx, min(bIdx + batchSize, group.length)));
        }

        final batchResults = await Future.wait(batches.map((batch) async {
          if (_cancelledScanLibraryIds.contains(libraryId)) return <GDriveBook>[];

          final itemsToQuery = <_ScanFolderItem>[];
          final localBatchBooks = <GDriveBook>[];

          for (final item in batch) {
            if (!forceRescan &&
                item.depth >= 1 &&
                existingBooksMap.containsKey(item.id) &&
                !changedFolderIds.contains(item.id)) {
              final cachedBook = existingBooksMap[item.id];
              if (isValidBookInCache(cachedBook)) {
                localBatchBooks.add(cachedBook!);
                if (onBookDiscovered != null) {
                  unawaited(onBookDiscovered(cachedBook));
                }
                continue;
              }
            }
            itemsToQuery.add(item);
          }

          if (itemsToQuery.isEmpty) {
            return localBatchBooks;
          }

          final batchIds = itemsToQuery.map((item) => item.id).toList();
          Map<String, List<Map<String, dynamic>>> childrenMap;
          if (itemsToQuery.length == 1 && itemsToQuery.first.depth == 0) {
            try {
              final rootChildren =
                  await _listAllChildren(client, headers, itemsToQuery.first.id);
              childrenMap = {itemsToQuery.first.id: rootChildren};
            } catch (e) {
              debugPrint('[GDriveAPI] Error listing root children: $e');
              childrenMap = {};
            }
          } else {
            childrenMap =
                await _listChildrenForParents(client, headers, batchIds);
          }

          final discFoldersByParent = <String, List<Map<String, dynamic>>>{};
          final pendingFolderData = <_ScanFolderItem, Map<String, dynamic>>{};

          for (final item in itemsToQuery) {
            final children = childrenMap[item.id] ?? [];
            final audioFiles = <Map<String, dynamic>>[];
            final ebookFiles = <Map<String, dynamic>>[];
            String? coverId = item.coverId;
            Map<String, dynamic>? metadataJson;
            final subfolders = <Map<String, dynamic>>[];

            for (final f in children) {
              final name = (f['name'] as String? ?? '').toLowerCase();
              final mime = f['mimeType'] as String? ?? '';
              final isFolder = mime == 'application/vnd.google-apps.folder';
              final isShortcut = mime == 'application/vnd.google-apps.shortcut';
              final shortcutDetails =
                  f['shortcutDetails'] as Map<String, dynamic>?;
              final targetMime = shortcutDetails?['targetMimeType'] as String?;
              final targetId = shortcutDetails?['targetId'] as String?;

              if (isFolder) {
                subfolders.add(f);
              } else if (isShortcut &&
                  targetId != null &&
                  (targetMime == null ||
                      targetMime == 'application/vnd.google-apps.folder')) {
                subfolders.add({
                  'id': targetId,
                  'name': f['name'] as String? ?? 'Untitled',
                });
              } else if (isShortcut &&
                  targetId != null &&
                  _isEbookFile(name, targetMime ?? '')) {
                ebookFiles.add({
                  ...f,
                  'id': targetId,
                  'mimeType': targetMime ?? mime,
                });
              } else if (name == 'cover.jpg' ||
                  name == 'cover.jpeg' ||
                  name == 'cover.png' ||
                  name == 'folder.jpg') {
                coverId = f['id'] as String?;
              } else if (name == 'metadata.json') {
                final fid = f['id'] as String?;
                if (fid != null && fid.isNotEmpty) {
                  metadataJson = await _fetchJsonFile(client, headers, fid);
                }
              } else if (_isAudioFile(name, mime)) {
                audioFiles.add(f);
              } else if (_isEbookFile(name, mime)) {
                ebookFiles.add(f);
              }
            }

            final discSubfolders = <Map<String, dynamic>>[];
            final normalSubfolders = <Map<String, dynamic>>[];
            for (final sf in subfolders) {
              final sfName = sf['name'] as String? ?? '';
              if (item.depth > 0 && _isDiscFolder(sfName)) {
                discSubfolders.add(sf);
              } else {
                normalSubfolders.add(sf);
              }
            }

            if (discSubfolders.isNotEmpty) {
              discFoldersByParent[item.id] = discSubfolders;
            }

            pendingFolderData[item] = {
              'audioFiles': audioFiles,
              'ebookFiles': ebookFiles,
              'coverId': coverId,
              'metadataJson': metadataJson,
              'normalSubfolders': normalSubfolders,
            };
          }

          if (discFoldersByParent.isNotEmpty) {
            final allDiscIds = discFoldersByParent.values
                .expand((list) => list)
                .map((df) => df['id'] as String? ?? '')
                .where((id) => id.isNotEmpty && visited.add(id))
                .toList();

            if (allDiscIds.isNotEmpty) {
              final discChildrenMap =
                  await _listChildrenForParents(client, headers, allDiscIds);
              for (final entry in discFoldersByParent.entries) {
                final parentId = entry.key;
                final myDiscs = entry.value;
                final item = itemsToQuery.firstWhere((b) => b.id == parentId);
                final fData = pendingFolderData[item];
                if (fData == null) continue;
                final audioFiles =
                    fData['audioFiles'] as List<Map<String, dynamic>>;
                String? coverId = fData['coverId'] as String?;

                for (final df in myDiscs) {
                  final dfId = df['id'] as String? ?? '';
                  final dfChildren = discChildrenMap[dfId] ?? const [];
                  for (final dfChild in dfChildren) {
                    final dName =
                        (dfChild['name'] as String? ?? '').toLowerCase();
                    final dMime = dfChild['mimeType'] as String? ?? '';
                    if (_isAudioFile(dName, dMime)) {
                      audioFiles.add(dfChild);
                    } else if (coverId == null &&
                        (dName == 'cover.jpg' ||
                            dName == 'cover.jpeg' ||
                            dName == 'cover.png' ||
                            dName == 'folder.jpg')) {
                      coverId = dfChild['id'] as String?;
                    }
                  }
                }
                fData['coverId'] = coverId;
              }
            }
          }

          for (final item in itemsToQuery) {
            final fData = pendingFolderData[item];
            if (fData == null) continue;

            final audioFiles =
                fData['audioFiles'] as List<Map<String, dynamic>>;
            final ebookFiles =
                fData['ebookFiles'] as List<Map<String, dynamic>>? ?? const [];
            final coverId = fData['coverId'] as String?;
            final metadataJson =
                fData['metadataJson'] as Map<String, dynamic>?;
            final normalSubfolders =
                fData['normalSubfolders'] as List<Map<String, dynamic>>;

            if (item.depth == 0) {
              for (final af in audioFiles) {
                try {
                  final book = await _createBookFromSingleAudio(
                    audioFile: af,
                    parentFolderId: item.id,
                    rootFolderId: rootFolderId,
                    defaultAuthor: 'Unknown Author',
                    coverFileId: coverId,
                  );
                  localBatchBooks.add(book);
                  if (onBookDiscovered != null) {
                    unawaited(onBookDiscovered(book));
                  }
                } catch (e) {
                  debugPrint(
                      '[GDriveAPI] Error creating book for root file: $e');
                }
              }
              for (final ef in ebookFiles) {
                final book = _createBookFromEbook(
                  ebookFileMap: ef,
                  parentFolderId: item.id,
                  rootFolderId: rootFolderId,
                  defaultAuthor: 'Unknown Author',
                  coverFileId: ebookFiles.length == 1 ? coverId : null,
                );
                localBatchBooks.add(book);
                if (onBookDiscovered != null) {
                  unawaited(onBookDiscovered(book));
                }
              }
              for (final sf in normalSubfolders) {
                final sfId = sf['id'] as String? ?? '';
                final sfName = sf['name'] as String? ?? 'Untitled';
                if (sfId.isNotEmpty && visited.add(sfId)) {
                  nextQueue.add(_ScanFolderItem(
                    id: sfId,
                    name: sfName,
                    parentName: item.name.isNotEmpty ? item.name : '',
                    coverId: coverId,
                    depth: 1,
                  ));
                }
              }
            } else if (normalSubfolders.isEmpty) {
              if (audioFiles.isNotEmpty) {
                final parsed = _parseMetadataSafe(metadataJson);
                try {
                  final book = await _createBookFromAudio(
                    id: item.id,
                    folderId: item.id,
                    rootFolderId: rootFolderId,
                    defaultTitle: parsed.title ??
                        (item.name.isNotEmpty ? item.name : 'Audiobook'),
                    defaultAuthor: parsed.author ??
                        (item.parentName.isNotEmpty
                            ? item.parentName
                            : 'Unknown Author'),
                    coverFileId: coverId,
                    metadataJson: metadataJson,
                    audioFiles: audioFiles,
                    fastScanOnly: true,
                    ignoreCloudCache: forceRescan,
                  );
                  final withEbook = ebookFiles.isNotEmpty
                      ? book.copyWith(ebookFile: _buildEbookFileMap(ebookFiles.first))
                      : book;
                  localBatchBooks.add(withEbook);
                  if (onBookDiscovered != null) {
                    unawaited(onBookDiscovered(withEbook));
                  }
                } catch (e, st) {
                  debugPrint(
                      '[GDriveAPI] Error creating book for ${item.name}: $e\n$st');
                }
              } else if (ebookFiles.isNotEmpty) {
                for (final ef in ebookFiles) {
                  final book = _createBookFromEbook(
                    ebookFileMap: ef,
                    parentFolderId: item.id,
                    rootFolderId: rootFolderId,
                    defaultTitle: ebookFiles.length == 1 && item.name.isNotEmpty
                        ? item.name
                        : null,
                    defaultAuthor: item.parentName.isNotEmpty
                        ? item.parentName
                        : 'Unknown Author',
                    coverFileId: ebookFiles.length == 1 ? coverId : null,
                  );
                  localBatchBooks.add(book);
                  if (onBookDiscovered != null) {
                    unawaited(onBookDiscovered(book));
                  }
                }
              }
            } else {
              for (final ef in ebookFiles) {
                final book = _createBookFromEbook(
                  ebookFileMap: ef,
                  parentFolderId: item.id,
                  rootFolderId: rootFolderId,
                  defaultAuthor: item.name.isNotEmpty ? item.name : item.parentName,
                  coverFileId: ebookFiles.length == 1 ? coverId : null,
                );
                localBatchBooks.add(book);
                if (onBookDiscovered != null) {
                  unawaited(onBookDiscovered(book));
                }
              }
              for (final af in audioFiles) {
                try {
                  final book = await _createBookFromSingleAudio(
                    audioFile: af,
                    parentFolderId: item.id,
                    rootFolderId: rootFolderId,
                    defaultAuthor:
                        item.name.isNotEmpty ? item.name : item.parentName,
                    coverFileId: coverId,
                  );
                  localBatchBooks.add(book);
                  if (onBookDiscovered != null) {
                    unawaited(onBookDiscovered(book));
                  }
                } catch (e) {
                  debugPrint(
                      '[GDriveAPI] Error creating book for loose file: $e');
                }
              }
              if (item.depth < 5) {
                for (final sf in normalSubfolders) {
                  final sfId = sf['id'] as String? ?? '';
                  final sfName = sf['name'] as String? ?? 'Untitled';
                  if (sfId.isNotEmpty && visited.add(sfId)) {
                    nextQueue.add(_ScanFolderItem(
                      id: sfId,
                      name: sfName,
                      parentName:
                          item.name.isNotEmpty ? item.name : item.parentName,
                      coverId: coverId,
                      depth: item.depth + 1,
                    ));
                  }
                }
              }
            }
          }

          return localBatchBooks;
        }));

        for (final bList in batchResults) {
          books.addAll(bList);
        }
      }

      currentQueue = nextQueue;
    }

    return books;
  }

  Future<GDriveBook> _createBookFromAudio({
    required String id,
    required String folderId,
    String? rootFolderId,
    required String defaultTitle,
    required String defaultAuthor,
    String? coverFileId,
    Map<String, dynamic>? metadataJson,
    required List<Map<String, dynamic>> audioFiles,
    bool fastScanOnly = false,
    bool ignoreCloudCache = false,
  }) async {
    final tracks = _buildTracks(audioFiles);

    // Phase 10 Disaster Recovery: Check if this book has saved metadata in Firestore!
    final cloud = ignoreCloudCache ? null : FirebaseSyncService.instance.cloudGDriveBooks[id];
    if (cloud != null) {
      final overrideCover = cloud['overrideCoverUrl'] as String?;
      if (overrideCover != null &&
          overrideCover.isNotEmpty &&
          MetadataOverrideService().coverUrlFor(id) == null) {
        unawaited(MetadataOverrideService().save(id, {'coverUrl': overrideCover}));
      }
      final cloudChaps = (cloud['chapters'] as List<dynamic>?)
          ?.map((c) => Map<String, dynamic>.from(c as Map))
          .toList();
      final cloudTracks = (cloud['tracks'] as List<dynamic>?)
          ?.map((t) => GDriveTrack.fromJson(Map<String, dynamic>.from(t as Map)))
          .toList();
      return GDriveBook(
        id: id,
        folderId: folderId,
        rootFolderId: rootFolderId,
        title: (cloud['title'] as String?)?.isNotEmpty == true ? cloud['title'] as String : defaultTitle,
        author: (cloud['author'] as String?)?.isNotEmpty == true ? cloud['author'] as String : defaultAuthor,
        narrator: cloud['narrator'] as String?,
        description: cloud['description'] as String?,
        publishedYear: cloud['publishedYear'] as String?,
        publisher: cloud['publisher'] as String?,
        series: cloud['series'] as String?,
        seriesPart: cloud['seriesPart'] as String?,
        genres: (cloud['genres'] as List<dynamic>?)?.cast<String>() ?? const [],
        asin: cloud['asin'] as String?,
        coverFileId: cloud['coverFileId'] as String? ?? coverFileId,
        tracks: (cloudTracks != null && cloudTracks.isNotEmpty) ? cloudTracks : tracks,
        chapters: (cloudChaps != null && cloudChaps.isNotEmpty) ? cloudChaps : const [],
        duration: (cloud['duration'] as num?)?.toDouble() ?? 0.0,
        addedAt: DateTime.now(),
        isEnriched: true,
        editedByUser: cloud['editedByUser'] as bool? ?? false,
        fingerprint: cloud['fingerprint'] as String?,
      );
    }

    final parsedMeta = _parseMetadataSafe(metadataJson);

    String title = parsedMeta.title ?? defaultTitle;
    String author = parsedMeta.author ?? defaultAuthor;
    String? narrator = parsedMeta.narrator;
    String? description = parsedMeta.description;
    String? publishedYear = parsedMeta.publishedYear;
    String? publisher = parsedMeta.publisher;
    String? series = parsedMeta.series;
    String? seriesPart = parsedMeta.seriesPart;
    List<String> genres = parsedMeta.genres;
    String? asin = parsedMeta.asin;
    double totalDuration = parsedMeta.duration;
    List<Map<String, dynamic>> chapters = parsedMeta.chapters;

    if (!fastScanOnly &&
        tracks.isNotEmpty &&
        (totalDuration <= 0 || chapters.isEmpty || description == null)) {
      try {
        final firstTrackUrl =
            GDriveMediaProxy.instance.urlForFile(tracks.first.fileId);
        final parsed = await GDriveMetadataParser.parseMetadata(
          fileUrl: firstTrackUrl,
        );
        if (parsed != null) {
          if (totalDuration <= 0 && parsed.duration > 0) {
            totalDuration = parsed.duration;
          }
          if (parsed.duration > 0 && tracks.isNotEmpty) {
            tracks[0] = GDriveTrack(
              index: tracks[0].index,
              fileId: tracks[0].fileId,
              filename: tracks[0].filename,
              mimeType: tracks[0].mimeType,
              duration: parsed.duration,
              size: tracks[0].size,
            );
          }
          if (chapters.isEmpty && parsed.chapters.isNotEmpty) {
            chapters = parsed.chapters;
          }
          if ((description == null || description.isEmpty) &&
              parsed.description != null &&
              parsed.description!.isNotEmpty) {
            description = parsed.description;
          }
          if ((narrator == null || narrator.isEmpty) &&
              parsed.narrator != null &&
              parsed.narrator!.isNotEmpty) {
            narrator = parsed.narrator;
          }
          if ((publishedYear == null || publishedYear.isEmpty) &&
              parsed.publishedYear != null &&
              parsed.publishedYear!.isNotEmpty) {
            publishedYear = parsed.publishedYear;
          }
          if ((publisher == null || publisher.isEmpty) &&
              parsed.publisher != null &&
              parsed.publisher!.isNotEmpty) {
            publisher = parsed.publisher;
          }
          if ((series == null || series.isEmpty) &&
              parsed.series != null &&
              parsed.series!.isNotEmpty) {
            series = parsed.series;
          }
          if ((seriesPart == null || seriesPart.isEmpty) &&
              parsed.seriesPart != null &&
              parsed.seriesPart!.isNotEmpty) {
            seriesPart = parsed.seriesPart;
          }
          if (genres.isEmpty && parsed.genres.isNotEmpty) {
            genres = parsed.genres;
          }
          if ((asin == null || asin.isEmpty) &&
              parsed.asin != null &&
              parsed.asin!.isNotEmpty) {
            asin = parsed.asin;
          }
          // Metadata title and author ALWAYS take precedence over folder/file names (unless garbled)
          if (parsed.title != null &&
              parsed.title!.isNotEmpty &&
              !_isGarbled(parsed.title)) {
            if (tracks.length > 1) {
              if (parsed.album != null &&
                  parsed.album!.isNotEmpty &&
                  !_isGarbled(parsed.album) &&
                  !_isGenericTrackTitle(parsed.album!)) {
                title = _cleanMultipartTitle(parsed.album!);
              } else if (!_isGenericTrackTitle(parsed.title!)) {
                title = _cleanMultipartTitle(parsed.title!);
              }
            } else {
              title = parsed.title!;
            }
          }
          if (parsed.author != null &&
              parsed.author!.isNotEmpty &&
              !_isGarbled(parsed.author)) {
            author = parsed.author!;
          }
        }
      } catch (e) {
        debugPrint('[GDriveAPI] Error enriching metadata for $defaultTitle: $e');
      }
    }

    // Ensure tracks have at least estimated durations from size so duration is never 0
    for (var i = 0; i < tracks.length; i++) {
      if (tracks[i].duration <= 0 && tracks[i].size > 0) {
        tracks[i] = tracks[i].copyWith(
          duration:
              _estimateDurationFromSize(tracks[i].size, tracks[i].filename),
        );
      }
    }

    if (tracks.length > 1) {
      tracks.sort(_compareGDriveTracks);
      for (var ci = 0; ci < tracks.length; ci++) {
        tracks[ci] = tracks[ci].copyWith(index: ci + 1);
      }
      chapters = [];
      var curSec = 0.0;
      for (var ci = 0; ci < tracks.length; ci++) {
        final t = tracks[ci];
        final chapTitle = _trackChapterTitle(t, ci);
        final dur = t.duration > 0 ? t.duration : 0.0;
        chapters.add({
          'id': ci,
          'start': curSec,
          'end': curSec + dur,
          'title': chapTitle,
        });
        curSec += dur;
      }
      if (totalDuration <= 0 && curSec > 0) {
        totalDuration = curSec;
      }
    }

    if (totalDuration <= 0 && tracks.isNotEmpty) {
      totalDuration = tracks.fold(0.0, (sum, t) => sum + t.duration);
    }

    if (tracks.length > 1) {
      title = _cleanMultipartTitle(title);
    }

    return GDriveBook(
      id: id,
      folderId: folderId,
      rootFolderId: rootFolderId,
      title: title,
      author: author,
      narrator: narrator,
      description: description,
      publishedYear: publishedYear,
      publisher: publisher,
      series: series,
      seriesPart: seriesPart,
      genres: genres,
      asin: asin,
      coverFileId: coverFileId,
      tracks: tracks,
      chapters: chapters,
      duration: totalDuration,
      addedAt: DateTime.now(),
    );
  }

  static final Set<String> _enrichingLibraries = {};

  Future<GDriveBook?> _enrichSingleBook(
    GDriveBook b,
    List<GDriveBook> libraryBooks, {
    bool stage1Only = false,
    bool stage2Only = false,
    bool ignoreCloudCache = false,
  }) async {
    try {
      // Never overwrite manually edited metadata with web Stage 2 matches.
      if (b.editedByUser) {
        if (stage2Only) return b;
        stage1Only = true;
      }

      // Restore previously saved/edited metadata from Firebase before auto-enriching.
      final cloud = ignoreCloudCache ? null : FirebaseSyncService.instance.cloudGDriveBooks[b.id];
      if (cloud != null) {
        final cloudDur = (cloud['duration'] as num?)?.toDouble() ?? 0.0;
        final cloudTracks = (cloud['tracks'] as List<dynamic>?)
            ?.map((t) => GDriveTrack.fromJson(Map<String, dynamic>.from(t as Map)))
            .toList();
        final cloudChaps = (cloud['chapters'] as List<dynamic>?)
            ?.map((c) => Map<String, dynamic>.from(c as Map))
            .toList();
        if (cloudDur > 0 && (cloudTracks?.isNotEmpty ?? false)) {
          final overrideCover = cloud['overrideCoverUrl'] as String?;
          if (overrideCover != null &&
              overrideCover.isNotEmpty &&
              MetadataOverrideService().coverUrlFor(b.id) == null) {
            unawaited(MetadataOverrideService().save(b.id, {'coverUrl': overrideCover}));
          }
          return b.copyWith(
            title: (cloud['title'] as String?)?.isNotEmpty == true ? cloud['title'] as String : b.title,
            author: (cloud['author'] as String?)?.isNotEmpty == true ? cloud['author'] as String : b.author,
            narrator: cloud['narrator'] as String? ?? b.narrator,
            description: cloud['description'] as String? ?? b.description,
            publishedYear: cloud['publishedYear'] as String? ?? b.publishedYear,
            publisher: cloud['publisher'] as String? ?? b.publisher,
            series: cloud['series'] as String? ?? b.series,
            seriesPart: cloud['seriesPart'] as String? ?? b.seriesPart,
            genres: (cloud['genres'] as List<dynamic>?)?.cast<String>() ?? b.genres,
            asin: cloud['asin'] as String? ?? b.asin,
            coverFileId: cloud['coverFileId'] as String? ?? b.coverFileId,
            tracks: cloudTracks,
            chapters: (cloudChaps != null && cloudChaps.isNotEmpty) ? cloudChaps : b.chapters,
            duration: cloudDur,
            isEnriched: true,
            editedByUser: cloud['editedByUser'] as bool? ?? b.editedByUser,
            fingerprint: cloud['fingerprint'] as String? ?? b.fingerprint,
          );
        }
      }

      var enriched = b;
      GDriveAudioMetadata? meta;

      if (!stage2Only) {
        final firstTrack = b.tracks.first;
        final trackUrl = (b.isLocal && firstTrack.localPath != null)
            ? firstTrack.localPath!
            : GDriveMediaProxy.instance.urlForFile(
                firstTrack.fileId,
                filename: firstTrack.filename,
              );
        meta = await GDriveMetadataParser.parseMetadata(fileUrl: trackUrl);

      final newTracks = List<GDriveTrack>.from(b.tracks);
      if (newTracks.length == 1) {
        if (meta != null && meta.duration > 0) {
          newTracks[0] = newTracks[0].copyWith(
            duration: meta.duration,
            trackNumber: meta.trackNumber ?? newTracks[0].trackNumber,
            discNumber: meta.discNumber ?? newTracks[0].discNumber,
            title: (meta.title != null && meta.title!.trim().isNotEmpty)
                ? meta.title!.trim()
                : newTracks[0].title,
          );
        }
      } else {
        final hasDupes = newTracks
                .map((t) => t.trackNumber)
                .whereType<int>()
                .toSet()
                .length !=
            newTracks.length;
        final parsed = await Future.wait(
          newTracks.map((t) async {
            if (!hasDupes && t.duration > 0 && t.trackNumber != null && t.title != null && t.title!.isNotEmpty) {
              return t;
            }
            final tUrl = (b.isLocal && t.localPath != null)
                ? t.localPath!
                : GDriveMediaProxy.instance.urlForFile(
                    t.fileId,
                    filename: t.filename,
                  );
            final tMeta =
                await GDriveMetadataParser.parseMetadata(fileUrl: tUrl);
            return t.copyWith(
              duration: (tMeta != null && tMeta.duration > 0)
                  ? tMeta.duration
                  : (t.duration > 0
                      ? t.duration
                      : _estimateDurationFromSize(t.size, t.filename)),
              trackNumber: tMeta?.trackNumber ?? t.trackNumber,
              discNumber: tMeta?.discNumber ?? t.discNumber,
              title: (tMeta?.title != null && tMeta!.title!.trim().isNotEmpty)
                  ? tMeta.title!.trim()
                  : t.title,
            );
          }),
        );
        for (var ti = 0; ti < newTracks.length; ti++) {
          newTracks[ti] = parsed[ti];
        }
      }

      if (!b.isLocal && newTracks.any((t) => t.size <= 0)) {
        try {
          final token = await currentAccessToken();
          if (token != null) {
            final client = http.Client();
            try {
              for (var ti = 0; ti < newTracks.length; ti++) {
                if (newTracks[ti].size <= 0) {
                  final fUrl = Uri.parse(
                    'https://www.googleapis.com/drive/v3/files/${newTracks[ti].fileId}?fields=size&supportsAllDrives=true',
                  );
                  final fRes = await client.get(
                    fUrl,
                    headers: {'Authorization': 'Bearer $token'},
                  );
                  if (fRes.statusCode == 200) {
                    final fData = jsonDecode(fRes.body);
                    final sz =
                        int.tryParse(fData['size']?.toString() ?? '') ?? 0;
                    if (sz > 0) {
                      newTracks[ti] = newTracks[ti].copyWith(
                        size: sz,
                        duration: newTracks[ti].duration > 0
                            ? newTracks[ti].duration
                            : _estimateDurationFromSize(
                                sz,
                                newTracks[ti].filename,
                              ),
                      );
                    }
                  }
                }
              }
            } finally {
              client.close();
            }
          }
        } catch (_) {}
      }

      if (newTracks.length > 1) {
        newTracks.sort(_compareGDriveTracks);
        for (var ti = 0; ti < newTracks.length; ti++) {
          final t = newTracks[ti];
          final chapTitle = _trackChapterTitle(t, ti);
          final effectiveDur = t.duration >= 10.0
              ? t.duration
              : _estimateDurationFromSize(t.size, t.filename);
          newTracks[ti] = t.copyWith(
            index: ti + 1,
            trackNumber: t.trackNumber ?? (ti + 1),
            discNumber: t.discNumber ?? 1,
            duration: effectiveDur,
            title: (t.title != null && t.title!.trim().isNotEmpty)
                ? t.title!.trim()
                : chapTitle,
          );
        }
      } else if (newTracks.length == 1) {
        final t = newTracks[0];
        final effectiveDur = (meta != null && meta.duration >= 10.0)
            ? meta.duration
            : (t.duration >= 10.0
                ? t.duration
                : _estimateDurationFromSize(t.size, t.filename));
        newTracks[0] = t.copyWith(
          index: 1,
          trackNumber: t.trackNumber ?? 1,
          discNumber: t.discNumber ?? 1,
          duration: effectiveDur,
          title: (t.title != null && t.title!.trim().isNotEmpty)
              ? t.title!.trim()
              : (meta?.title?.trim().isNotEmpty == true
                  ? meta!.title!.trim()
                  : _trackChapterTitle(t, 0)),
        );
      }

      final totalDur = newTracks.length == 1
          ? newTracks.first.duration
          : newTracks.fold(
              0.0,
              (sum, t) => sum + t.duration,
            );

      var chaps = (meta != null && meta.chapters.isNotEmpty)
          ? meta.chapters
          : b.chapters;

      if (newTracks.length > 1) {
        chaps = [];
        var curSec = 0.0;
        for (var ci = 0; ci < newTracks.length; ci++) {
          final t = newTracks[ci];
          final chapTitle = _trackChapterTitle(t, ci);
          final dur = t.duration >= 10.0
              ? t.duration
              : _estimateDurationFromSize(t.size, t.filename);
          chaps.add({
            'id': ci,
            'start': curSec,
            'end': curSec + dur,
            'title': chapTitle,
          });
          curSec += dur;
        }
        unawaited(SessionCache.clear(itemId: b.id));
      }

      final mAlbum = meta?.album;
      final mTitle = meta?.title;
      String resolvedTitle = b.title;
      if (_isGarbled(resolvedTitle)) {
        resolvedTitle =
            _recoverGarbledTitle(resolvedTitle, newTracks, b.folderId);
      }
      if (newTracks.length > 1) {
        final titleMatchesAuthor = meta?.author != null &&
            meta!.author!.trim().isNotEmpty &&
            resolvedTitle.trim().toLowerCase() == meta.author!.trim().toLowerCase();
        if (mAlbum != null &&
            mAlbum.isNotEmpty &&
            !_isGarbled(mAlbum) &&
            !_isGenericTrackTitle(mAlbum)) {
          resolvedTitle = _cleanMultipartTitle(mAlbum);
        } else if (titleMatchesAuthor &&
            mTitle != null &&
            mTitle.isNotEmpty &&
            !_isGarbled(mTitle) &&
            !_isGenericTrackTitle(mTitle)) {
          resolvedTitle = _cleanMultipartTitle(mTitle);
        } else if (resolvedTitle.isNotEmpty &&
            !_isGarbled(resolvedTitle) &&
            !_isGenericTrackTitle(resolvedTitle)) {
          resolvedTitle = _cleanMultipartTitle(resolvedTitle);
        } else if (mTitle != null &&
            mTitle.isNotEmpty &&
            !_isGarbled(mTitle) &&
            !_isGenericTrackTitle(mTitle)) {
          resolvedTitle = _cleanMultipartTitle(mTitle);
        }
      } else if (mTitle != null &&
          mTitle.isNotEmpty &&
          !_isGarbled(mTitle)) {
        resolvedTitle = mTitle;
      }

      final resolvedAuthor =
          (meta?.author != null && meta!.author!.isNotEmpty && !_isGarbled(meta.author))
              ? meta.author!
              : (_isGarbled(b.author)
                  ? b.author.replaceAll(RegExp(r'[\x00\uFFFD\uFEFF]'), '').trim()
                  : b.author);

      enriched = enriched.copyWith(
        title: resolvedTitle,
        author: resolvedAuthor,
        narrator:
            meta?.narrator?.isNotEmpty == true ? meta!.narrator : b.narrator,
        description: meta?.description?.isNotEmpty == true
            ? meta!.description
            : b.description,
        publishedYear: meta?.publishedYear?.isNotEmpty == true
            ? meta!.publishedYear
            : b.publishedYear,
        publisher: meta?.publisher?.isNotEmpty == true
            ? meta!.publisher
            : b.publisher,
        series: meta?.series?.isNotEmpty == true ? meta!.series : b.series,
        seriesPart: meta?.seriesPart?.isNotEmpty == true
            ? meta!.seriesPart
            : b.seriesPart,
        genres: (meta != null && meta.genres.isNotEmpty)
            ? meta.genres
            : b.genres,
        asin: meta?.asin?.isNotEmpty == true ? meta!.asin : b.asin,
        tracks: newTracks,
        chapters: chaps,
        duration: totalDur > 0 ? totalDur : b.duration,
      );

      if (enriched.series == null && enriched.title.isNotEmpty) {
        final tLower = enriched.title.toLowerCase();
        for (final other in libraryBooks) {
          if (other.series != null && other.series!.isNotEmpty) {
            final sLower = other.series!.toLowerCase();
            final sBase =
                sLower.replaceAll(RegExp(r'\s*\([^)]*\)'), '').trim();
            if (sBase.length > 3 && tLower.contains(sBase)) {
              enriched = enriched.copyWith(
                series: other.series,
                seriesPart: enriched.seriesPart,
              );
              break;
            }
          }
        }
      }

      if (b.isLocal && (meta?.hasCover == true || meta?.coverBytes != null)) {
        try {
          final cacheDir = await getTemporaryDirectory();
          final coverDir = Directory('${cacheDir.path}/local_covers');
          if (!await coverDir.exists()) await coverDir.create(recursive: true);
          final coverFile = File('${coverDir.path}/${b.id}.jpg');
          final coverBytes = meta?.coverBytes ??
              (firstTrack.localPath != null
                  ? await GDriveMetadataParser.extractCover(fileUrl: firstTrack.localPath!)
                  : null);
          if (coverBytes != null && coverBytes.isNotEmpty) {
            await coverFile.writeAsBytes(coverBytes);
            enriched = enriched.copyWith(coverFileId: coverFile.path);
            await MetadataOverrideService().save(enriched.id, {'coverUrl': coverFile.path});
          }
        } catch (e) {
          debugPrint('[GDriveAPI] Failed to extract local cover for ${b.title}: $e');
        }
      }
      } // end if (!stage2Only)

      final needsCover = (enriched.coverFileId == null ||
              enriched.coverFileId!.isEmpty) &&
          (meta == null || !meta.hasCover) &&
          MetadataOverrideService().coverUrlFor(enriched.id) == null;

      final hasCompleteAudio = enriched.chapters.isNotEmpty &&
          enriched.duration > 0 &&
          enriched.title.isNotEmpty &&
          !_isGarbled(enriched.title) &&
          enriched.author.isNotEmpty &&
          enriched.author != 'Unknown Author' &&
          !needsCover;

      final needsAudible = stage2Only ||
          (!hasCompleteAudio &&
              (enriched.asin == null ||
                  enriched.asin!.isEmpty ||
                  needsCover ||
                  (enriched.tracks.length == 1 && enriched.chapters.isEmpty) ||
                  enriched.description == null ||
                  enriched.description!.isEmpty));

      if (!stage1Only && needsAudible) {
        try {
          final hasAsin = enriched.asin != null && enriched.asin!.isNotEmpty;
          final searchTitle = hasAsin ? enriched.asin! : enriched.title;
          final searchAuthor =
              (!hasAsin && enriched.author != 'Unknown Author')
                  ? enriched.author
                  : null;
          final results = await searchBooks(
            title: searchTitle,
            author: searchAuthor,
            provider: 'audible',
          );
          String? foundAsin;
          if (results.isNotEmpty) {
            final best = results.first;
            foundAsin = best['asin'] as String?;
            final foundSeries = best['series'] as String?;
            final foundSeq = best['volumeNumber']?.toString();
            final foundDesc = best['description'] as String?;
            final foundPub = best['publisher'] as String?;
            final foundYear = best['publishedYear'] as String?;
            final foundCover = (best['cover'] ?? best['image']) as String?;
            final foundNarrator = best['narrator'] as String?;

            if (needsCover && foundCover != null && foundCover.isNotEmpty) {
              await MetadataOverrideService().save(
                enriched.id,
                {'coverUrl': foundCover},
              );
            }

            if ((foundAsin != null && foundAsin.isNotEmpty) ||
                foundSeries != null ||
                foundDesc != null ||
                foundNarrator != null) {
              enriched = enriched.copyWith(
                asin: (enriched.asin == null || enriched.asin!.isEmpty)
                    ? foundAsin
                    : enriched.asin,
                series: (enriched.series == null && foundSeries != null)
                    ? foundSeries
                    : enriched.series,
                seriesPart: (enriched.seriesPart == null && foundSeq != null)
                    ? foundSeq
                    : enriched.seriesPart,
                narrator: (enriched.narrator == null &&
                        foundNarrator != null &&
                        foundNarrator.isNotEmpty)
                    ? foundNarrator
                    : enriched.narrator,
                description: (enriched.description == null &&
                        foundDesc != null &&
                        foundDesc.isNotEmpty)
                    ? foundDesc
                    : enriched.description,
                publisher: (enriched.publisher == null &&
                        foundPub != null &&
                        foundPub.isNotEmpty)
                    ? foundPub
                    : enriched.publisher,
                publishedYear: (enriched.publishedYear == null &&
                        foundYear != null &&
                        foundYear.isNotEmpty)
                    ? foundYear
                    : enriched.publishedYear,
              );
            }
          }

          if (enriched.tracks.length == 1 && enriched.chapters.isEmpty) {
            final asinToQuery =
                (enriched.asin != null && enriched.asin!.isNotEmpty)
                    ? enriched.asin
                    : foundAsin;
            if (asinToQuery != null && asinToQuery.isNotEmpty) {
              final chapData = await searchChapters(asinToQuery, 'us');
              if (chapData != null && chapData['chapters'] is List) {
                final rawChaps = chapData['chapters'] as List;
                final parsedChaps = <Map<String, dynamic>>[];
                for (var i = 0; i < rawChaps.length; i++) {
                  final rc = rawChaps[i];
                  if (rc is Map) {
                    final startMs =
                        (rc['startOffsetMs'] as num?)?.toDouble() ?? 0.0;
                    final lenMs =
                        (rc['lengthMs'] as num?)?.toDouble() ?? 0.0;
                    final title = (rc['title'] as String?)?.trim() ?? '';
                    parsedChaps.add({
                      'id': i,
                      'start': startMs / 1000.0,
                      'end': (startMs + lenMs) / 1000.0,
                      'title': title.isNotEmpty ? title : 'Chapter ${i + 1}',
                    });
                  }
                }
                if (parsedChaps.isNotEmpty) {
                  enriched = enriched.copyWith(
                    asin: (enriched.asin == null || enriched.asin!.isEmpty)
                        ? asinToQuery
                        : enriched.asin,
                    chapters: parsedChaps,
                  );
                  unawaited(SessionCache.clear(itemId: enriched.id));
                }
              }
            }
          }
        } catch (e) {
          debugPrint(
            '[GDriveAPI] Auto-enrichment lookup failed for ${enriched.title}: $e',
          );
        }
      }

      final markEnriched = !stage1Only || hasCompleteAudio;
      enriched = enriched.copyWith(
        isEnriched: markEnriched ? true : enriched.isEnriched,
        fingerprint: enriched.computeFingerprint(),
      );
      return enriched;
    } catch (e) {
      debugPrint('[GDriveAPI] Single book enrichment failed for ${b.title}: $e');
      return null;
    }
  }

  void _enrichBooksInBackground(String libraryId, List<GDriveBook> books) {
    if (_enrichingLibraries.contains(libraryId)) return;
    if (_cancelledScanLibraryIds.contains(libraryId)) return;
    _enrichingLibraries.add(libraryId);

    unawaited(() async {
      try {
        await FirebaseSyncService.instance
            .ensureHydrated()
            .timeout(const Duration(seconds: 8), onTimeout: () {});
        final updatedList = List<GDriveBook>.from(books);
        bool anyModified = false;

        // Hydrate any books whose metadata was already saved in Firestore before
        // running Stage 1 / Stage 2 enrichment.
        for (var i = 0; i < updatedList.length; i++) {
          final b = updatedList[i];
          if (b.isEnriched && !b.editedByUser) continue;
          final cloud = FirebaseSyncService.instance.cloudGDriveBooks[b.id];
          if (cloud == null) continue;
          final cloudDur = (cloud['duration'] as num?)?.toDouble() ?? 0.0;
          final cloudTracks = (cloud['tracks'] as List<dynamic>?)
              ?.map((t) => GDriveTrack.fromJson(Map<String, dynamic>.from(t as Map)))
              .toList();
          final cloudChaps = (cloud['chapters'] as List<dynamic>?)
              ?.map((c) => Map<String, dynamic>.from(c as Map))
              .toList();
          if (cloudDur > 0 && (cloudTracks?.isNotEmpty ?? false)) {
            final overrideCover = cloud['overrideCoverUrl'] as String?;
            if (overrideCover != null &&
                overrideCover.isNotEmpty &&
                MetadataOverrideService().coverUrlFor(b.id) == null) {
              unawaited(MetadataOverrideService().save(b.id, {'coverUrl': overrideCover}));
            }
            final restored = b.copyWith(
              title: (cloud['title'] as String?)?.isNotEmpty == true ? cloud['title'] as String : b.title,
              author: (cloud['author'] as String?)?.isNotEmpty == true ? cloud['author'] as String : b.author,
              narrator: cloud['narrator'] as String? ?? b.narrator,
              description: cloud['description'] as String? ?? b.description,
              publishedYear: cloud['publishedYear'] as String? ?? b.publishedYear,
              publisher: cloud['publisher'] as String? ?? b.publisher,
              series: cloud['series'] as String? ?? b.series,
              seriesPart: cloud['seriesPart'] as String? ?? b.seriesPart,
              genres: (cloud['genres'] as List<dynamic>?)?.cast<String>() ?? b.genres,
              asin: cloud['asin'] as String? ?? b.asin,
              coverFileId: cloud['coverFileId'] as String? ?? b.coverFileId,
              tracks: cloudTracks,
              chapters: (cloudChaps != null && cloudChaps.isNotEmpty) ? cloudChaps : b.chapters,
              duration: cloudDur,
              isEnriched: true,
              editedByUser: cloud['editedByUser'] as bool? ?? b.editedByUser,
              fingerprint: cloud['fingerprint'] as String? ?? b.fingerprint,
            );
            updatedList[i] = restored;
            final curList = _cachedBooksByLibrary[libraryId];
            if (curList != null) {
              final curIdx = curList.indexWhere((x) => x.id == restored.id);
              if (curIdx != -1) curList[curIdx] = restored;
            }
            anyModified = true;
          }
        }

        final stage1Indices = <int>[];
        for (var i = 0; i < updatedList.length; i++) {
          final b = updatedList[i];
          final totalBytes = b.tracks.fold<int>(0, (sum, t) => sum + (t.size > 0 ? t.size : 0));
          final hasBogusDuration = (b.duration < 60 && totalBytes > 500000) ||
              b.tracks.any((t) => t.duration < 5.0 && t.size > 500000);
          if (!hasBogusDuration &&
              b.isEnriched &&
              (b.fingerprint == null || b.fingerprint == b.computeFingerprint())) {
            continue; // Already enriched and content fingerprint matches, skip re-enrichment!
          }
          final hasDupes = b.tracks.length > 1 &&
              b.tracks
                      .map((t) => t.trackNumber)
                      .whereType<int>()
                      .toSet()
                      .length !=
                  b.tracks.length;
          if (hasBogusDuration || (b.tracks.isNotEmpty &&
              (b.duration <= 0 ||
                  b.chapters.isEmpty ||
                  (b.tracks.length > 1 &&
                      (hasDupes ||
                          b.tracks.any(
                              (t) => t.duration <= 0 || t.trackNumber == null || t.title == null)))))) {
            stage1Indices.add(i);
          }
        }

        const chunkSize = 4;

        // ── Stage 1: Fast Audio Tag & Track Parsing ──
        if (stage1Indices.isNotEmpty) {
          enrichmentNotifier.value = EnrichmentProgress(
            isEnriching: true,
            stage: 'audio',
            done: 0,
            total: stage1Indices.length,
            libraryId: libraryId,
          );

          for (var c = 0; c < stage1Indices.length; c += chunkSize) {
            if (_cancelledScanLibraryIds.contains(libraryId)) {
              debugPrint('[GDriveAPI] Background enrichment cancelled for $libraryId in Stage 1');
              return;
            }
            final chunk = stage1Indices.sublist(
              c,
              min(c + chunkSize, stage1Indices.length),
            );
            final isChunkLocalOnly = chunk.every((idx) => updatedList[idx].isLocal);
            if (_isOffline && !isChunkLocalOnly) {
              debugPrint('[GDriveAPI] Remote background enrichment suspended: device is offline.');
              break;
            }
            final results = await Future.wait(
              chunk.map(
                (idx) => _enrichSingleBook(updatedList[idx], updatedList, stage1Only: true),
              ),
            );

            bool chunkModified = false;
            final curList = _cachedBooksByLibrary[libraryId];
            for (var j = 0; j < chunk.length; j++) {
              final idx = chunk[j];
              final enriched = results[j];
              if (enriched != null) {
                if (_locallyRemovedBookIds.contains(enriched.id)) continue;
                if (curList != null) {
                  final curIdx = curList.indexWhere((b) => b.id == enriched.id);
                  if (curIdx != -1) {
                    curList[curIdx] = enriched;
                    chunkModified = true;
                    anyModified = true;
                  }
                }
                updatedList[idx] = enriched;
              }
            }

            enrichmentNotifier.value = EnrichmentProgress(
              isEnriching: true,
              stage: 'audio',
              done: min(c + chunkSize, stage1Indices.length),
              total: stage1Indices.length,
              libraryId: libraryId,
            );

            if (chunkModified && curList != null) {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString(
                'gdrive_cached_books_$libraryId',
                jsonEncode(curList.map((bk) => bk.toJson()).toList()),
              );
              final chunkBooks = <Map<String, dynamic>>[];
              for (var j = 0; j < min(chunkSize, stage1Indices.length - c); j++) {
                final b = updatedList[stage1Indices[c + j]];
                if (!b.isLocal && b.duration > 0) chunkBooks.add(b.toJson());
              }
              if (chunkBooks.isNotEmpty) {
                unawaited(FirebaseSyncService.instance.batchSaveGDriveBooksMetadata(chunkBooks));
              }
              debugPrint(
                '[GDriveAPI] Incremental cache flush Stage 1 (${min(c + chunkSize, stage1Indices.length)}/${stage1Indices.length}) for $libraryId',
              );
              onLibraryBooksUpdated?.call();
            }
            await Future.delayed(const Duration(milliseconds: 100));
          }
        }

        // ── Stage 2: Audible / Web Metadata Matching ──
        final stage2Indices = <int>[];
        for (var i = 0; i < updatedList.length; i++) {
          final b = updatedList[i];
          final totalBytes = b.tracks.fold<int>(0, (sum, t) => sum + (t.size > 0 ? t.size : 0));
          final hasBogusDuration = (b.duration < 60 && totalBytes > 500000) ||
              b.tracks.any((t) => t.duration < 5.0 && t.size > 500000);
          if (!hasBogusDuration &&
              b.isEnriched &&
              (b.fingerprint == null || b.fingerprint == b.computeFingerprint())) {
            continue;
          }
          final needsCover = (b.coverFileId == null || b.coverFileId!.isEmpty) &&
              MetadataOverrideService().coverUrlFor(b.id) == null;
          final needsChapters = b.tracks.length == 1 && b.chapters.isEmpty;
          final needsMeta = b.description == null || b.description!.isEmpty || b.author == 'Unknown Author';
          if (needsCover || needsChapters || needsMeta) {
            stage2Indices.add(i);
          } else if (!hasBogusDuration) {
            // Book already has complete audio tags, chapters, and cover - mark enriched!
            final completeBook = b.copyWith(
              isEnriched: true,
              fingerprint: b.computeFingerprint(),
            );
            updatedList[i] = completeBook;
            final curList = _cachedBooksByLibrary[libraryId];
            if (curList != null) {
              final cIdx = curList.indexWhere((x) => x.id == b.id);
              if (cIdx != -1) curList[cIdx] = completeBook;
            }
            anyModified = true;
          }
        }

        if (stage2Indices.isNotEmpty && !_isOffline) {
          enrichmentNotifier.value = EnrichmentProgress(
            isEnriching: true,
            stage: 'audible',
            done: 0,
            total: stage2Indices.length,
            libraryId: libraryId,
          );

          for (var c = 0; c < stage2Indices.length; c += chunkSize) {
            if (_cancelledScanLibraryIds.contains(libraryId)) {
              debugPrint('[GDriveAPI] Background enrichment cancelled for $libraryId in Stage 2');
              return;
            }
            final chunk = stage2Indices.sublist(
              c,
              min(c + chunkSize, stage2Indices.length),
            );
            final results = await Future.wait(
              chunk.map(
                (idx) => _enrichSingleBook(updatedList[idx], updatedList, stage2Only: true),
              ),
            );

            bool chunkModified = false;
            final curList = _cachedBooksByLibrary[libraryId];
            for (var j = 0; j < chunk.length; j++) {
              final idx = chunk[j];
              final enriched = results[j];
              if (enriched != null) {
                if (_locallyRemovedBookIds.contains(enriched.id)) continue;
                if (curList != null) {
                  final curIdx = curList.indexWhere((b) => b.id == enriched.id);
                  if (curIdx != -1) {
                    curList[curIdx] = enriched;
                    chunkModified = true;
                    anyModified = true;
                  }
                }
                updatedList[idx] = enriched;
              }
            }

            enrichmentNotifier.value = EnrichmentProgress(
              isEnriching: true,
              stage: 'audible',
              done: min(c + chunkSize, stage2Indices.length),
              total: stage2Indices.length,
              libraryId: libraryId,
            );

            if (chunkModified && curList != null) {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString(
                'gdrive_cached_books_$libraryId',
                jsonEncode(curList.map((bk) => bk.toJson()).toList()),
              );
              final chunkBooks = <Map<String, dynamic>>[];
              for (var j = 0; j < min(chunkSize, stage2Indices.length - c); j++) {
                final b = updatedList[stage2Indices[c + j]];
                if (!b.isLocal && b.isEnriched) chunkBooks.add(b.toJson());
              }
              if (chunkBooks.isNotEmpty) {
                unawaited(FirebaseSyncService.instance.batchSaveGDriveBooksMetadata(chunkBooks));
              }
              debugPrint(
                '[GDriveAPI] Incremental cache flush Stage 2 (${min(c + chunkSize, stage2Indices.length)}/${stage2Indices.length}) for $libraryId',
              );
              onLibraryBooksUpdated?.call();
            }
            await Future.delayed(const Duration(milliseconds: 200));
          }
        }

        // Final pass: ensure all processed books in this library are marked isEnriched: true
        for (var i = 0; i < updatedList.length; i++) {
          final b = updatedList[i];
          final totalBytes = b.tracks.fold<int>(0, (sum, t) => sum + (t.size > 0 ? t.size : 0));
          final hasBogusDuration = (b.duration < 60 && totalBytes > 500000) ||
              b.tracks.any((t) => t.duration < 5.0 && t.size > 500000);
          if (!b.isEnriched && !hasBogusDuration) {
            final finalized = b.copyWith(
              isEnriched: true,
              fingerprint: b.computeFingerprint(),
            );
            updatedList[i] = finalized;
            final curList = _cachedBooksByLibrary[libraryId];
            if (curList != null) {
              final cIdx = curList.indexWhere((x) => x.id == b.id);
              if (cIdx != -1) curList[cIdx] = finalized;
            }
            anyModified = true;
          }
        }

        if (anyModified) {
          final curList = _cachedBooksByLibrary[libraryId];
          if (curList != null) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(
              'gdrive_cached_books_$libraryId',
              jsonEncode(curList.map((b) => b.toJson()).toList()),
            );
            // Phase 10: Sync metadata to Firestore Cloud for disaster recovery
            unawaited(FirebaseSyncService.instance.batchSaveGDriveBooksMetadata(
              curList.map((b) => b.toJson()).toList(),
            ));
          }
          onLibraryBooksUpdated?.call();
          debugPrint(
            '[GDriveAPI] Finished background enrichment for $libraryId',
          );
        }
      } catch (e, st) {
        debugPrint(
          '[GDriveAPI] Background enrichment error for $libraryId: $e\n$st',
        );
      } finally {
        _enrichingLibraries.remove(libraryId);
        if (_enrichingLibraries.isEmpty && _scanningLibraries.isEmpty) {
          enrichmentNotifier.value = EnrichmentProgress.idle;
        } else if (_enrichingLibraries.isEmpty && enrichmentNotifier.value.isEnriching) {
          final scanLib = _scanningLibraries.firstOrNull;
          final scanCount = scanLib != null ? (_cachedBooksByLibrary[scanLib]?.length ?? 0) : 0;
          enrichmentNotifier.value = _scanningLibraries.isNotEmpty
              ? EnrichmentProgress(
                  isScanning: true,
                  isEnriching: false,
                  stage: 'scanning',
                  done: scanCount,
                  total: scanCount,
                  libraryId: scanLib,
                )
              : EnrichmentProgress.idle;
        }
      }
    }());
  }

  Future<void> _matchBooksInBackground(String libraryId, List<GDriveBook> books) async {
    if (_enrichingLibraries.contains(libraryId)) return;
    if (_cancelledScanLibraryIds.contains(libraryId)) return;
    _enrichingLibraries.add(libraryId);

    unawaited(() async {
      try {
        final updatedList = List<GDriveBook>.from(books);
        final indicesToMatch = <int>[];
        for (var i = 0; i < updatedList.length; i++) {
          final b = updatedList[i];
          if (b.tracks.isNotEmpty) {
            indicesToMatch.add(i);
          }
        }

        if (indicesToMatch.isEmpty || _isOffline) return;

        enrichmentNotifier.value = EnrichmentProgress(
          isEnriching: true,
          stage: 'audible',
          done: 0,
          total: indicesToMatch.length,
          libraryId: libraryId,
        );

        const chunkSize = 4;
        bool anyModified = false;
        for (var c = 0; c < indicesToMatch.length; c += chunkSize) {
          if (_cancelledScanLibraryIds.contains(libraryId)) break;
          final chunk = indicesToMatch.sublist(
            c,
            min(c + chunkSize, indicesToMatch.length),
          );
          final results = await Future.wait(
            chunk.map(
              (idx) => _enrichSingleBook(updatedList[idx], updatedList, stage2Only: true),
            ),
          );

          bool chunkModified = false;
          final curList = _cachedBooksByLibrary[libraryId];
          for (var j = 0; j < chunk.length; j++) {
            final idx = chunk[j];
            final enriched = results[j];
            if (enriched != null) {
              if (curList != null) {
                final curIdx = curList.indexWhere((b) => b.id == enriched.id);
                if (curIdx != -1) {
                  curList[curIdx] = enriched;
                  chunkModified = true;
                  anyModified = true;
                }
              }
              updatedList[idx] = enriched;
            }
          }

          enrichmentNotifier.value = EnrichmentProgress(
            isEnriching: true,
            stage: 'audible',
            done: min(c + chunkSize, indicesToMatch.length),
            total: indicesToMatch.length,
            libraryId: libraryId,
          );

          if (chunkModified && curList != null) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(
              'gdrive_cached_books_$libraryId',
              jsonEncode(curList.map((bk) => bk.toJson()).toList()),
            );
            onLibraryBooksUpdated?.call();
          }
          await Future.delayed(const Duration(milliseconds: 200));
        }

        if (anyModified) {
          final curList = _cachedBooksByLibrary[libraryId];
          if (curList != null) {
            unawaited(FirebaseSyncService.instance.batchSaveGDriveBooksMetadata(
              curList.map((b) => b.toJson()).toList(),
            ));
          }
          onLibraryBooksUpdated?.call();
        }
      } catch (e) {
        debugPrint('[GDriveAPI] Error in _matchBooksInBackground for $libraryId: $e');
      } finally {
        _enrichingLibraries.remove(libraryId);
        if (_enrichingLibraries.isEmpty && _scanningLibraries.isEmpty) {
          enrichmentNotifier.value = EnrichmentProgress.idle;
        }
      }
    }());
  }

  static (int, int) _extractDiscAndTrack(String filename) {
    final lower = filename.toLowerCase();
    final base = lower.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '');

    // 1. Disc / CD / Disk detection
    int disc = 1;
    final discMatch = RegExp(r'(?:^|[^a-z0-9])(?:cd|disc|disk)\s*[-_ ]*(\d+)', caseSensitive: false).firstMatch(base);
    String remainder = base;
    if (discMatch != null) {
      disc = int.tryParse(discMatch.group(1)!) ?? 1;
      remainder = '${base.substring(0, discMatch.start)} ${base.substring(discMatch.end)}';
    }

    final remainderClean = remainder.replaceFirst(RegExp(r'^[\s_.\-()\[\]{}]+'), '');

    // 2. Leading Disc-Track format: e.g. '1-05', '01_02'
    final leadDt = RegExp(r'^(\d+)[-_](\d+)').firstMatch(remainderClean);
    if (leadDt != null) {
      return (int.tryParse(leadDt.group(1)!) ?? disc, int.tryParse(leadDt.group(2)!) ?? 0);
    }

    // 3. Leading sequence number: '01 - ...', '01. ...', '01_...', '01 '
    final leadNum = RegExp(r'^(\d+)\s*[-_.)\s]').firstMatch(remainderClean);
    if (leadNum != null) {
      return (disc, int.tryParse(leadNum.group(1)!) ?? 0);
    }

    // 4. Chapter + Part keywords: e.g. 'Chapter 18 Part 2', 'chapter 1 Observing...', 'Ch 3 Pt 1'
    final chapMatch = RegExp(r'(?:chapter|chap|ch)\s*[-_.]*\s*(\d+)', caseSensitive: false).firstMatch(remainder);
    final partMatch = RegExp(r'(?:part|pt|section|sec|track|tr)\s*[-_.]*\s*(\d+)', caseSensitive: false).firstMatch(remainder);

    if (chapMatch != null && partMatch != null) {
      final chapNum = int.tryParse(chapMatch.group(1)!) ?? 1;
      final partNum = int.tryParse(partMatch.group(1)!) ?? 0;
      if (discMatch != null) {
        return (disc, chapNum);
      }
      return (chapNum, partNum);
    }
    if (chapMatch != null) {
      final chapNum = int.tryParse(chapMatch.group(1)!) ?? 1;
      return (disc, chapNum);
    }
    if (partMatch != null) {
      final partNum = int.tryParse(partMatch.group(1)!) ?? 0;
      return (disc, partNum);
    }

    // 5. Standalone number anywhere
    final anyNum = RegExp(r'(\d+)').firstMatch(remainderClean);
    if (anyNum != null) {
      return (disc, int.tryParse(anyNum.group(1)!) ?? 0);
    }

    return (disc, 0);
  }

  @visibleForTesting
  static int compareTracksForTesting(GDriveTrack a, GDriveTrack b) =>
      _compareGDriveTracks(a, b);

  @visibleForTesting
  static String trackChapterTitleForTesting(GDriveTrack t, int index) =>
      _trackChapterTitle(t, index);

  static int _compareGDriveTracks(GDriveTrack a, GDriveTrack b) {
    // 1. Embedded disc numbers from tags (TPOS / disk)
    if (a.discNumber != null &&
        b.discNumber != null &&
        a.discNumber != b.discNumber) {
      return a.discNumber!.compareTo(b.discNumber!);
    }

    // 2. Authoritative embedded track numbers from audio tags (TRCK / trkn)
    if (a.trackNumber != null &&
        b.trackNumber != null &&
        a.trackNumber != b.trackNumber) {
      return a.trackNumber!.compareTo(b.trackNumber!);
    }

    // 3. Disc from filename heuristics
    final (fileDiscA, fileTrackA) = _extractDiscAndTrack(a.filename);
    final (fileDiscB, fileTrackB) = _extractDiscAndTrack(b.filename);

    if (fileDiscA != fileDiscB) return fileDiscA.compareTo(fileDiscB);

    // 4. Track from filename heuristics
    if (fileTrackA != fileTrackB && fileTrackA > 0 && fileTrackB > 0) {
      return fileTrackA.compareTo(fileTrackB);
    }

    // 5. Natural alphanumeric filename sorting
    return _naturalCompare(a.filename.toLowerCase(), b.filename.toLowerCase());
  }

  static double _estimateDurationFromSize(int sizeBytes, String filename) {
    if (sizeBytes <= 0) return 0.0;
    final lower = filename.toLowerCase();
    double bytesPerSec = 8000.0; // 64 kbps standard for speech
    if (lower.endsWith('.mp3')) {
      bytesPerSec = 10000.0; // ~80-96 kbps
    } else if (lower.endsWith('.flac')) {
      bytesPerSec = 50000.0; // ~400 kbps
    }
    return (sizeBytes / bytesPerSec).toDouble();
  }

  static List<GDriveTrack> _buildTracks(List<Map<String, dynamic>> audioFiles) {
    final sorted = List<Map<String, dynamic>>.from(audioFiles);
    sorted.sort((a, b) {
      final nameA = a['name'] as String? ?? '';
      final nameB = b['name'] as String? ?? '';
      final (discA, trackA) = _extractDiscAndTrack(nameA);
      final (discB, trackB) = _extractDiscAndTrack(nameB);
      if (discA != discB) return discA.compareTo(discB);
      if (trackA != trackB && trackA > 0 && trackB > 0) return trackA.compareTo(trackB);
      return _naturalCompare(nameA.toLowerCase(), nameB.toLowerCase());
    });

    final tracks = <GDriveTrack>[];
    for (var i = 0; i < sorted.length; i++) {
      final f = sorted[i];
      final fId = f['id'] as String? ?? '';
      final fName = f['name'] as String? ?? 'Track ${i + 1}';
      final mime = f['mimeType'] as String? ?? 'audio/mpeg';
      final size = int.tryParse(f['size']?.toString() ?? '') ?? 0;
      final (discF, trackF) = _extractDiscAndTrack(fName);
      final rawTitle = fName.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '').trim();
      tracks.add(
        GDriveTrack(
          index: i + 1,
          fileId: fId,
          filename: fName,
          mimeType: mime,
          size: size,
          trackNumber: trackF > 0 ? trackF : (i + 1),
          discNumber: discF > 0 ? discF : 1,
          title: rawTitle.isNotEmpty ? rawTitle : 'Track ${i + 1}',
          duration: _estimateDurationFromSize(size, fName),
        ),
      );
    }
    return tracks;
  }

  static int _naturalCompare(String a, String b) {
    final reg = RegExp(r'(\d+)|(\D+)');
    final matchesA = reg.allMatches(a).toList();
    final matchesB = reg.allMatches(b).toList();
    final len =
        matchesA.length < matchesB.length ? matchesA.length : matchesB.length;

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

  @override
  String buildEbookUrl(String itemId, String ino) {
    if (ino.startsWith('file://')) return ino;
    if (ino.startsWith('/')) return Uri.file(ino).toString();
    return GDriveMediaProxy.instance.urlForFile(ino);
  }

  bool _isEbookFile(String filename, String mimeType) {
    if (mimeType == 'application/epub+zip' || mimeType == 'application/pdf') {
      return true;
    }
    final lower = filename.toLowerCase();
    return lower.endsWith('.epub') ||
        lower.endsWith('.pdf') ||
        lower.endsWith('.cbz') ||
        lower.endsWith('.mobi') ||
        lower.endsWith('.azw3') ||
        lower.endsWith('.azw') ||
        lower.endsWith('.fb2') ||
        lower.endsWith('.kepub');
  }

  static Map<String, dynamic> _buildEbookFileMap(Map<String, dynamic> f) {
    final name = f['name'] as String? ?? 'book.epub';
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : 'epub';
    final size = int.tryParse(f['size']?.toString() ?? '') ?? 0;
    return {
      'ino': f['id'] as String? ?? '',
      'ebookFormat': ext,
      'metadata': {
        'filename': name,
        'ext': '.$ext',
        'size': size,
      },
    };
  }

  GDriveBook _createBookFromEbook({
    required Map<String, dynamic> ebookFileMap,
    required String parentFolderId,
    required String rootFolderId,
    String? defaultTitle,
    required String defaultAuthor,
    String? coverFileId,
  }) {
    final fid = ebookFileMap['id'] as String? ?? '';
    final name = ebookFileMap['name'] as String? ?? 'Ebook';
    final cleanTitle = defaultTitle ?? name.replaceAll(RegExp(r'\.[^.]+$'), '');
    final modStr = ebookFileMap['modifiedTime'] as String?;
    return GDriveBook(
      id: 'gdrive_ebook_$fid',
      folderId: parentFolderId,
      rootFolderId: rootFolderId,
      title: cleanTitle,
      author: defaultAuthor.isNotEmpty ? defaultAuthor : 'Unknown Author',
      coverFileId: coverFileId,
      tracks: const [],
      chapters: const [],
      duration: 0.0,
      addedAt: DateTime.now(),
      cloudModifiedTime: modStr != null ? DateTime.tryParse(modStr) : null,
      ebookFile: _buildEbookFileMap(ebookFileMap),
    );
  }

  bool _isAudioFile(String filename, String mimeType) {
    if (mimeType.startsWith('audio/')) return true;
    final lower = filename.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.m4b') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.opus') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.wma') ||
        lower.endsWith('.aiff') ||
        lower.endsWith('.mka');
  }

  Future<Map<String, List<Map<String, dynamic>>>> _listChildrenForParents(
    http.Client client,
    Map<String, String> headers,
    List<String> parentIds,
  ) async {
    final results = <String, List<Map<String, dynamic>>>{
      for (final id in parentIds) id: <Map<String, dynamic>>[],
    };
    if (parentIds.isEmpty) return results;

    if (parentIds.length == 1) {
      final singleList =
          await _listAllChildren(client, headers, parentIds.first);
      results[parentIds.first] = singleList;
      return results;
    }

    final parentClauses =
        parentIds.map((id) => "'$id' in parents").join(' or ');
    final q = "($parentClauses) and trashed = false";
    String? pageToken;

    try {
      do {
        var urlStr = 'https://www.googleapis.com/drive/v3/files?'
            'q=${Uri.encodeComponent(q)}'
            '&fields=nextPageToken,files(id,name,mimeType,shortcutDetails,size,parents)'
            '&supportsAllDrives=true'
            '&includeItemsFromAllDrives=true'
            '&pageSize=1000';
        if (pageToken != null && pageToken.isNotEmpty) {
          urlStr += '&pageToken=${Uri.encodeComponent(pageToken)}';
        }

        final uri = Uri.parse(urlStr);
        http.Response? res;
        for (var attempt = 0; attempt < 2; attempt++) {
          try {
            res = await client
                .get(uri, headers: headers)
                .timeout(const Duration(seconds: 8));
            final isRateLimit = res.statusCode == 429 ||
                (res.statusCode == 403 &&
                    (res.body.contains('userRateLimitExceeded') ||
                        res.body.contains('rateLimitExceeded') ||
                        res.body.contains('quotaExceeded')));
            if (res.statusCode == 200) {
              break;
            } else if (isRateLimit || res.statusCode >= 500) {
              final backoffMs = (attempt + 1) * 1000;
              await Future.delayed(Duration(milliseconds: backoffMs));
            } else {
              break;
            }
          } catch (e) {
            if (attempt >= 1) break;
            await Future.delayed(Duration(milliseconds: (attempt + 1) * 1000));
          }
        }

        if (res != null && res.statusCode == 200) {
          final data = jsonDecode(res.body);
          final files = data['files'] as List<dynamic>?;
          if (files != null) {
            for (final f in files) {
              final item = f is Map<String, dynamic>
                  ? f
                  : (f is Map ? Map<String, dynamic>.from(f) : null);
              if (item != null) {
                final parents = item['parents'] as List<dynamic>?;
                if (parents != null) {
                  for (final p in parents) {
                    final pStr = p.toString();
                    if (results.containsKey(pStr)) {
                      results[pStr]!.add(item);
                    }
                  }
                }
              }
            }
          }
          pageToken = data['nextPageToken'] as String?;
        } else {
          debugPrint(
              '[GDriveAPI] Batched parent query failed (${res?.statusCode}), falling back to individual calls');
          final fallbackResults = await Future.wait(
            parentIds.map((pid) => _listAllChildren(client, headers, pid)),
          );
          for (var i = 0; i < parentIds.length; i++) {
            results[parentIds[i]] = fallbackResults[i];
          }
          return results;
        }
      } while (pageToken != null && pageToken.isNotEmpty);
    } catch (e) {
      debugPrint(
          '[GDriveAPI] Batched query exception: $e, falling back to individual');
      final fallbackResults = await Future.wait(
        parentIds.map((pid) => _listAllChildren(client, headers, pid)),
      );
      for (var i = 0; i < parentIds.length; i++) {
        results[parentIds[i]] = fallbackResults[i];
      }
    }

    return results;
  }

  Future<List<Map<String, dynamic>>> _listAllChildren(
    http.Client client,
    Map<String, String> headers,
    String parentId,
  ) async {
    final results = <Map<String, dynamic>>[];
    String? pageToken;
    final q = "'$parentId' in parents and trashed = false";

    do {
      var urlStr = 'https://www.googleapis.com/drive/v3/files?'
          'q=${Uri.encodeComponent(q)}'
          '&fields=nextPageToken,files(id,name,mimeType,shortcutDetails,size)'
          '&supportsAllDrives=true'
          '&includeItemsFromAllDrives=true'
          '&pageSize=1000';
      if (pageToken != null && pageToken.isNotEmpty) {
        urlStr += '&pageToken=${Uri.encodeComponent(pageToken)}';
      }

      final uri = Uri.parse(urlStr);
      http.Response? res;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          res = await client
              .get(uri, headers: headers)
              .timeout(const Duration(seconds: 8));
          final isRateLimit = res.statusCode == 429 ||
              (res.statusCode == 403 &&
                  (res.body.contains('userRateLimitExceeded') ||
                      res.body.contains('rateLimitExceeded') ||
                      res.body.contains('quotaExceeded')));
          if (res.statusCode == 200) {
            break;
          } else if (isRateLimit || res.statusCode >= 500) {
            final backoffMs = (attempt + 1) * 1000;
            debugPrint(
                '[GDriveAPI] Transient/Rate-limit ${res.statusCode} for parent $parentId (attempt $attempt), backing off ${backoffMs}ms');
            await Future.delayed(Duration(milliseconds: backoffMs));
          } else {
            debugPrint(
                '[GDriveAPI] Failed to list children for parent $parentId: ${res.statusCode} ${res.body}');
            break;
          }
        } catch (e) {
          debugPrint(
              '[GDriveAPI] Exception listing children for parent $parentId (attempt $attempt): $e');
          if (attempt >= 1) break;
          await Future.delayed(Duration(milliseconds: (attempt + 1) * 1000));
        }
      }

      if (res != null && res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final files = data['files'] as List<dynamic>?;
        if (files != null) {
          for (final f in files) {
            if (f is Map<String, dynamic>) {
              results.add(f);
            } else if (f is Map) {
              results.add(Map<String, dynamic>.from(f));
            }
          }
        }
        pageToken = data['nextPageToken'] as String?;
      } else {
        break;
      }
    } while (pageToken != null && pageToken.isNotEmpty);

    return results;
  }

  Future<Map<String, dynamic>?> _fetchJsonFile(
    http.Client client,
    Map<String, String> headers,
    String fileId,
  ) async {
    try {
      final url = Uri.parse(
        'https://www.googleapis.com/drive/v3/files/$fileId?alt=media&supportsAllDrives=true',
      );
      final res = await client
          .get(url, headers: headers)
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) {
          return decoded;
        } else if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
      }
    } catch (e) {
      debugPrint('[GDriveAPI] Error fetching JSON file $fileId: $e');
    }
    return null;
  }
}

class _ScanFolderItem {
  final String id;
  final String name;
  final String parentName;
  final String? coverId;
  final int depth;

  const _ScanFolderItem({
    required this.id,
    required this.name,
    required this.parentName,
    this.coverId,
    required this.depth,
  });
}

