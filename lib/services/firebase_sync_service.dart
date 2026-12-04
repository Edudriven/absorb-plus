import 'dart:async';
import 'dart:math';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'metadata_override_service.dart';

/// Progress record stored in memory and synced to Firestore.
class CloudBookProgress {
  final String bookId;
  final String? libraryId;
  final String? title;
  final String? author;
  final String? fingerprint;
  final double currentTime;
  final double duration;
  final double progress;
  final String? ebookLocation;
  final double ebookProgress;
  final bool isFinished;
  final DateTime updatedAt;

  const CloudBookProgress({
    required this.bookId,
    this.libraryId,
    this.title,
    this.author,
    this.fingerprint,
    required this.currentTime,
    required this.duration,
    required this.progress,
    this.ebookLocation,
    this.ebookProgress = 0.0,
    required this.isFinished,
    required this.updatedAt,
  });

  Map<String, dynamic> toFirestore() => {
        'bookId': bookId,
        if (libraryId != null) 'libraryId': libraryId,
        if (title != null) 'title': title,
        if (author != null) 'author': author,
        if (fingerprint != null) 'fingerprint': fingerprint,
        'currentTime': currentTime,
        'duration': duration,
        'progress': progress,
        if (ebookLocation != null) 'ebookLocation': ebookLocation,
        'ebookProgress': ebookProgress,
        'isFinished': isFinished,
        'updatedAt': Timestamp.fromDate(updatedAt),
      };

  factory CloudBookProgress.fromFirestore(Map<String, dynamic> data) {
    DateTime updated = DateTime.now();
    final rawUpdated = data['updatedAt'];
    if (rawUpdated is Timestamp) {
      updated = rawUpdated.toDate();
    } else if (rawUpdated is String) {
      updated = DateTime.tryParse(rawUpdated) ?? DateTime.now();
    }

    return CloudBookProgress(
      bookId: data['bookId'] as String? ?? '',
      libraryId: data['libraryId'] as String?,
      title: data['title'] as String?,
      author: data['author'] as String?,
      fingerprint: data['fingerprint'] as String?,
      currentTime: (data['currentTime'] as num?)?.toDouble() ?? 0.0,
      duration: (data['duration'] as num?)?.toDouble() ?? 0.0,
      progress: (data['progress'] as num?)?.toDouble() ?? 0.0,
      ebookLocation: data['ebookLocation'] as String?,
      ebookProgress: (data['ebookProgress'] as num?)?.toDouble() ?? 0.0,
      isFinished: data['isFinished'] as bool? ?? false,
      updatedAt: updated,
    );
  }
}

/// Service managing two-way synchronization of playback progress and library
/// configurations between local storage and Firebase Cloud Firestore.
///
/// Features:
/// - 30-second debounced periodic flushes during active playback.
/// - Immediate event flushes on pause, track completion, sleep timer, or app exit.
/// - Cold-start pre-hydration into in-memory [CloudProgressRegistry].
/// - Cloud backup and automatic restore of multi-library configurations.
class FirebaseSyncService {
  static final FirebaseSyncService instance = FirebaseSyncService._();
  FirebaseSyncService._();

  /// Called after libraries and overrides are hydrated from the cloud on startup.
  static VoidCallback? onCloudLibrariesHydrated;

  FirebaseFirestore? _firestore;
  bool _initialized = false;
  String? _currentUserEmail; // kept for display / server-URL purposes only
  String? _currentUid;       // Firebase Auth UID — used as the Firestore path key
  String? _hydratedUid;
  Future<void>? _hydrationFuture;

  // In-memory registry of cloud-hydrated progress: bookKey -> CloudBookProgress
  final Map<String, CloudBookProgress> _progressRegistry = {};

  // Secondary index: normalized "title|author" -> CloudBookProgress
  final Map<String, CloudBookProgress> _titleAuthorIndex = {};

  // Secondary index: fingerprint -> CloudBookProgress
  final Map<String, CloudBookProgress> _fingerprintIndex = {};

  // In-memory registry of cloud-hydrated Google Drive books metadata (GDrive only)
  final Map<String, Map<String, dynamic>> _cloudGDriveBooks = {};
  Map<String, Map<String, dynamic>> get cloudGDriveBooks => _cloudGDriveBooks;

  // Debounce tracking
  Timer? _periodicTimer;
  CloudBookProgress? _pendingProgress;
  DateTime _lastFlushTime = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _syncCadence = Duration(seconds: 30);

  bool get isReady => _initialized && _firestore != null && _currentUid != null;
  String? get currentEmail => _currentUserEmail;
  String? get currentUid => _currentUid;
  FirebaseFirestore? get firestore => _firestore;
  String sanitizeDocId(String raw) => _sanitizeDocId(raw);

  /// Initialize Firebase and Firestore. Safe to call multiple times.
  /// [userEmail] is stored for display / server-URL purposes only —
  /// the Firestore path key is always the Firebase Auth UID.
  Future<void> initialize({String? userEmail}) async {
    final prefs = await SharedPreferences.getInstance();
    if (userEmail != null && userEmail.isNotEmpty) {
      _currentUserEmail = userEmail;
      await prefs.setString('firebase_sync_user_email', userEmail);
    } else if (_currentUserEmail == null || _currentUserEmail!.isEmpty) {
      final savedEmail = prefs.getString('firebase_sync_user_email');
      if (savedEmail != null && savedEmail.isNotEmpty) {
        _currentUserEmail = savedEmail;
      }
    }

    if (_initialized) return;

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp();
      }
      _firestore = FirebaseFirestore.instance;
      _firestore?.settings = const Settings(
        persistenceEnabled: true,
        cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
      );
      _initialized = true;

      // Pick up UID if FirebaseAuth already has a session (e.g. app restart).
      final existingUid = FirebaseAuth.instance.currentUser?.uid;
      if (existingUid != null && existingUid.isNotEmpty) {
        _currentUid = existingUid;
        debugPrint('[FirebaseSync] Initialized. UID: $_currentUid');
        unawaited(hydrateFromCloud(_currentUid!));
      } else {
        debugPrint('[FirebaseSync] Initialized. No auth session yet — waiting for sign-in.');
      }
    } catch (e) {
      debugPrint('[FirebaseSync] Initialization error (offline or unconfigured): $e');
    }
  }

  void setUserEmail(String email) {
    if (email.isEmpty) return;
    _currentUserEmail = email;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('firebase_sync_user_email', email);
    });
    // Email change alone does not trigger hydration — UID drives that now.
  }

  /// Set the Firebase Auth UID used as the Firestore document path key.
  /// Call this immediately after a successful FirebaseAuth sign-in.
  void setUserUid(String uid) {
    if (uid.isEmpty) return;
    final changed = _currentUid != uid;
    _currentUid = uid;
    if (changed && _initialized && _firestore != null) {
      unawaited(hydrateFromCloud(uid));
    }
  }

  bool get isFirebaseAuthSignedIn =>
      _initialized && FirebaseAuth.instance.currentUser != null;

  /// Signs into FirebaseAuth using the Google Sign-In OAuth tokens so
  /// Firestore security rules (`request.auth`) are satisfied.
  /// Sets [_currentUid] from the resulting FirebaseAuth session.
  Future<void> signInWithGoogleTokens({
    String? idToken,
    String? accessToken,
  }) async {
    if (!_initialized) {
      await initialize();
    }
    if (!_initialized) return;
    if ((idToken == null || idToken.isEmpty) &&
        (accessToken == null || accessToken.isEmpty)) {
      return;
    }
    try {
      final auth = FirebaseAuth.instance;
      final curEmail = auth.currentUser?.email?.toLowerCase();
      final targetEmail = _currentUserEmail?.toLowerCase();
      if (auth.currentUser != null &&
          (targetEmail == null || curEmail == targetEmail)) {
        // Already signed in as the right user — capture UID if not set yet.
        final uid = auth.currentUser!.uid;
        if (_currentUid != uid) {
          setUserUid(uid);
        }
        return;
      }
      final cred = GoogleAuthProvider.credential(
        idToken: idToken,
        accessToken: accessToken,
      );
      final result = await auth.signInWithCredential(cred);
      final uid = result.user?.uid;
      if (uid != null && uid.isNotEmpty) {
        setUserUid(uid);
      }
      debugPrint('[FirebaseSync] FirebaseAuth signed in: ${auth.currentUser?.email}, UID: $_currentUid');
    } catch (e) {
      debugPrint('[FirebaseSync] FirebaseAuth Google sign-in notice: $e');
    }
  }

  void clearUserEmail() {
    _currentUserEmail = null;
    _currentUid = null;
    _hydratedUid = null;
    SharedPreferences.getInstance().then((prefs) {
      prefs.remove('firebase_sync_user_email');
    });
    if (_initialized) {
      unawaited(FirebaseAuth.instance.signOut().catchError((_) {}));
    }
  }

  // ─── Cold-Start Hydration & Lookup ─────────────────────────────────

  /// Ensures cloud hydration has completed for the current user before
  /// scanning or enriching books.
  Future<void> ensureHydrated() async {
    final uid = _currentUid;
    if (!_initialized || _firestore == null || uid == null || uid.isEmpty) return;
    if (_hydrationFuture != null) {
      await _hydrationFuture;
      return;
    }
    if (_hydratedUid != uid) {
      await hydrateFromCloud(uid);
    }
  }

  /// Fetch all progress records and GDrive books metadata for the user from Firestore
  /// and pre-hydrate the local registries.
  Future<void> hydrateFromCloud(String uid) {
    if (!_initialized || _firestore == null || uid.isEmpty) return Future.value();
    if (_hydrationFuture != null && _hydratedUid == uid) {
      return _hydrationFuture!;
    }
    _hydratedUid = uid;
    final future = _doHydrateFromCloud(uid);
    _hydrationFuture = future.whenComplete(() {
      if (identical(_hydrationFuture, future)) {
        _hydrationFuture = null;
      }
    });
    return _hydrationFuture!;
  }

  Future<void> _doHydrateFromCloud(String uid) async {
    if (!_initialized || _firestore == null || uid.isEmpty) return;

    try {
      final col = _firestore!
          .collection('users')
          .doc(uid)
          .collection('progress');

      final snapshot = await col.get(const GetOptions(source: Source.serverAndCache));
      int count = 0;
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final progress = CloudBookProgress.fromFirestore(data);
        if (progress.bookId.isNotEmpty) {
          _progressRegistry[progress.bookId] = progress;
          count++;

          if (progress.fingerprint != null && progress.fingerprint!.isNotEmpty) {
            _fingerprintIndex[progress.fingerprint!] = progress;
          }
          if (progress.title != null && progress.title!.isNotEmpty) {
            final key = _makeTitleAuthorKey(progress.title!, progress.author);
            _titleAuthorIndex[key] = progress;
          }
        }
      }
      debugPrint('[FirebaseSync] Hydrated $count progress records from Cloud.');

      // Hydrate GDrive books metadata for instant cold-start restore (GDrive only)
      try {
        final gdriveCol = _firestore!
            .collection('users')
            .doc(uid)
            .collection('gdrive_books');
        final gdriveSnapshot = await gdriveCol.get(const GetOptions(source: Source.serverAndCache));
        for (final doc in gdriveSnapshot.docs) {
          final data = doc.data();
          final bId = data['bookId'] as String? ?? doc.id;
          if (bId.isNotEmpty) {
            _cloudGDriveBooks[bId] = data;
          }
        }
        debugPrint('[FirebaseSync] Hydrated ${_cloudGDriveBooks.length} GDrive books metadata from Cloud.');
      } catch (gErr) {
        debugPrint('[FirebaseSync] GDrive books hydration notice: $gErr');
      }

      // Restore metadata overrides and merge into MetadataOverrideService
      try {
        final cloudOverrides = await restoreMetadataOverridesFromCloud();
        if (cloudOverrides.isNotEmpty) {
          await MetadataOverrideService().mergeFromCloud(cloudOverrides);
        }
      } catch (oErr) {
        debugPrint('[FirebaseSync] Metadata overrides hydration notice: $oErr');
      }
      onCloudLibrariesHydrated?.call();
    } catch (e) {
      debugPrint('[FirebaseSync] Hydration failed: $e');
    }
  }

  /// Lookup progress for a book using primary key (bookId/folderId) with
  /// deterministic fallbacks to fingerprint and normalized title+author.
  CloudBookProgress? getProgress({
    required String bookId,
    String? fingerprint,
    String? title,
    String? author,
  }) {
    // 1. Primary lookup by bookId / folderId
    final byId = _progressRegistry[bookId];
    if (byId != null) return byId;

    // 2. Secondary lookup by fingerprint
    if (fingerprint != null && fingerprint.isNotEmpty) {
      final byFp = _fingerprintIndex[fingerprint];
      if (byFp != null) return byFp;
    }

    // 3. Tertiary lookup by normalized title + author
    if (title != null && title.isNotEmpty) {
      final key = _makeTitleAuthorKey(title, author);
      final byTitle = _titleAuthorIndex[key];
      if (byTitle != null) return byTitle;
    }

    return null;
  }

  /// Snapshot of all hydrated progress records for manual cloud backups.
  Map<String, CloudBookProgress> get allProgress =>
      Map.unmodifiable(_progressRegistry);

  /// Restores a batch of progress records into memory and Firestore.
  Future<void> restoreProgressRecords(List<CloudBookProgress> records) async {
    if (records.isEmpty) return;
    for (final rec in records) {
      _progressRegistry[rec.bookId] = rec;
      if (rec.fingerprint != null && rec.fingerprint!.isNotEmpty) {
        _fingerprintIndex[rec.fingerprint!] = rec;
      }
      if (rec.title != null && rec.title!.isNotEmpty) {
        _titleAuthorIndex[_makeTitleAuthorKey(rec.title!, rec.author)] = rec;
      }
    }
    if (!isReady || _currentUid == null || _currentUid!.isEmpty) {
      return;
    }
    final uid = _currentUid!;
    final col = _firestore!
        .collection('users')
        .doc(uid)
        .collection('progress');
    for (int i = 0; i < records.length; i += 400) {
      final batch = _firestore!.batch();
      final chunk = records.sublist(i, (i + 400).clamp(0, records.length));
      for (final rec in chunk) {
        batch.set(col.doc(_sanitizeDocId(rec.bookId)), rec.toFirestore());
      }
      await batch.commit();
    }
  }

  // ─── Progress Syncing (30s Cadence & Event Flushes) ─────────────────

  /// Enqueue or immediately flush progress updates.
  ///
  /// Set [immediate] to true on pause, track completion, sleep timer, or app exit.
  void recordProgress({
    required String bookId,
    required double currentTime,
    required double duration,
    required double progress,
    required bool isFinished,
    String? libraryId,
    String? title,
    String? author,
    String? fingerprint,
    String? ebookLocation,
    double? ebookProgress,
    bool immediate = false,
  }) {
    final existing = _progressRegistry[bookId];
    final entry = CloudBookProgress(
      bookId: bookId,
      libraryId: libraryId ?? existing?.libraryId,
      title: title ?? existing?.title,
      author: author ?? existing?.author,
      fingerprint: fingerprint ?? existing?.fingerprint,
      currentTime: currentTime,
      duration: duration,
      progress: progress,
      ebookLocation: ebookLocation ?? existing?.ebookLocation,
      ebookProgress: ebookProgress ?? existing?.ebookProgress ?? 0.0,
      isFinished: isFinished,
      updatedAt: DateTime.now(),
    );

    // Update local memory indexes immediately
    _progressRegistry[bookId] = entry;
    if (fingerprint != null && fingerprint.isNotEmpty) {
      _fingerprintIndex[fingerprint] = entry;
    }
    if (title != null && title.isNotEmpty) {
      _titleAuthorIndex[_makeTitleAuthorKey(title, author)] = entry;
    }

    _pendingProgress = entry;

    if (immediate) {
      flushImmediate();
    } else {
      _schedulePeriodicSync();
    }
  }

  /// Record ebook reading progress without disturbing audio playback fields.
  void recordEbookProgress({
    required String bookId,
    required String ebookLocation,
    required double ebookProgress,
    bool isFinished = false,
    bool immediate = false,
  }) {
    final existing = _progressRegistry[bookId];
    final entry = CloudBookProgress(
      bookId: bookId,
      libraryId: existing?.libraryId,
      title: existing?.title,
      author: existing?.author,
      fingerprint: existing?.fingerprint,
      currentTime: existing?.currentTime ?? 0.0,
      duration: existing?.duration ?? 0.0,
      progress: existing?.progress ?? 0.0,
      ebookLocation: ebookLocation,
      ebookProgress: ebookProgress.clamp(0.0, 1.0),
      isFinished: isFinished || (existing?.isFinished ?? false),
      updatedAt: DateTime.now(),
    );
    _progressRegistry[bookId] = entry;
    _pendingProgress = entry;
    if (immediate) {
      flushImmediate();
    } else {
      _schedulePeriodicSync();
    }
  }

  /// Reset both audio and ebook progress for [bookId] in Firestore.
  void resetProgress(String bookId) {
    final existing = _progressRegistry[bookId];
    final entry = CloudBookProgress(
      bookId: bookId,
      libraryId: existing?.libraryId,
      title: existing?.title,
      author: existing?.author,
      fingerprint: existing?.fingerprint,
      currentTime: 0.0,
      duration: existing?.duration ?? 0.0,
      progress: 0.0,
      ebookLocation: null,
      ebookProgress: 0.0,
      isFinished: false,
      updatedAt: DateTime.now(),
    );
    _progressRegistry[bookId] = entry;
    _pendingProgress = entry;
    flushImmediate();
  }

  void _schedulePeriodicSync() {
    if (_periodicTimer != null && _periodicTimer!.isActive) return;

    final elapsed = DateTime.now().difference(_lastFlushTime);
    if (elapsed >= _syncCadence) {
      flushImmediate();
    } else {
      final delay = _syncCadence - elapsed;
      _periodicTimer = Timer(delay, () {
        flushImmediate();
      });
    }
  }

  /// Immediately flush any pending progress to Firestore.
  Future<void> flushImmediate() async {
    _periodicTimer?.cancel();
    _periodicTimer = null;

    final target = _pendingProgress;
    final uid = _currentUid ?? FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.isEmpty) return;
    if (_currentUid == null) _currentUid = uid;

    if (target == null || !isReady) return;

    _lastFlushTime = DateTime.now();
    _pendingProgress = null;

    try {
      
      final sanitizedBookId = _sanitizeDocId(target.bookId);

      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('progress')
          .doc(sanitizedBookId);

      await docRef.set(target.toFirestore(), SetOptions(merge: true));
      debugPrint('[FirebaseSync] Flushed progress to users/$uid/progress/$sanitizedBookId (${target.currentTime.toStringAsFixed(1)}s / ${target.duration.toStringAsFixed(1)}s)');
    } catch (e) {
      if (e.toString().contains('permission-denied')) {
        debugPrint('[FirebaseSync] Firestore PERMISSION_DENIED! Ensure Cloud Firestore Security Rules allow read/write: match /users/{userId}/{document=**} { allow read, write: if true; }');
      } else {
        debugPrint('[FirebaseSync] Error flushing progress: $e');
      }
      // Re-queue pending so next retry captures it
      _pendingProgress ??= target;
    }
  }

  // ─── Multi-Library Cloud Sync ──────────────────────────────────────

  /// Sync a library definition to Firestore.
  Future<void> syncLibrary(Map<String, dynamic> library) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    final libId = library['id'] as String?;
    if (libId == null || libId.isEmpty) return;

    if (library['type'] == 'local' || libId.startsWith('local_lib_')) {
      debugPrint('[FirebaseSync] Skipping sync for local library "$libId" (device-specific).');
      return;
    }

    try {
      
      final sanitizedLibId = _sanitizeDocId(libId);

      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('libraries')
          .doc(sanitizedLibId);

      final payload = Map<String, dynamic>.from(library);
      payload['syncedAt'] = FieldValue.serverTimestamp();

      await docRef.set(payload, SetOptions(merge: true));
      debugPrint('[FirebaseSync] Library "$libId" synced to Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync library "$libId": $e');
    }
  }

  /// Remove a library from Firestore.
  Future<void> removeLibraryFromCloud(String libraryId) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      
      final sanitizedLibId = _sanitizeDocId(libraryId);

      await _firestore!
          .collection('users')
          .doc(uid)
          .collection('libraries')
          .doc(sanitizedLibId)
          .delete();

      debugPrint('[FirebaseSync] Library "$libraryId" deleted from Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to delete library "$libraryId" from Cloud: $e');
    }
  }

  /// Restore libraries from Firestore on a fresh install or data wipe.
  Future<List<Map<String, dynamic>>> restoreLibrariesFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return [];

    try {
      
      final snapshot = await _firestore!
          .collection('users')
          .doc(uid)
          .collection('libraries')
          .get(const GetOptions(source: Source.serverAndCache));

      final results = <Map<String, dynamic>>[];
      for (final doc in snapshot.docs) {
        final data = doc.data();
        data.remove('syncedAt');
        results.add(data);
      }
      debugPrint('[FirebaseSync] Restored ${results.length} libraries from Cloud.');
      return results;
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to restore libraries: $e');
      return [];
    }
  }

  // ─── Metadata Overrides Cloud Sync ────────────────────────────────

  /// Sync a user-edited metadata override for a book to Firestore.
  /// Skips items whose id starts with 'local_' (device-only).
  /// Omits coverUrl when it is a local filesystem path (starts with '/' or
  /// 'file://') so device-local paths do not break other devices; http/https
  /// cover URLs and all text fields are uploaded unchanged.
  Future<void> syncMetadataOverride(
      String itemId, Map<String, dynamic> override) async {
    if (itemId.startsWith('local_')) return;
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      final payload = Map<String, dynamic>.from(override);

      // Strip device-local cover paths — keep only remote URLs.
      final coverUrl = payload['coverUrl'] as String?;
      if (coverUrl != null &&
          (coverUrl.startsWith('/') || coverUrl.startsWith('file://'))) {
        payload.remove('coverUrl');
      }

      payload['itemId'] = itemId;
      payload['updatedAt'] = FieldValue.serverTimestamp();

      final sanitizedId = _sanitizeDocId(itemId);
      await _firestore!
          .collection('users')
          .doc(uid)
          .collection('metadata_overrides')
          .doc(sanitizedId)
          .set(payload, SetOptions(merge: true));
      debugPrint('[FirebaseSync] Metadata override synced for $itemId');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync metadata override for $itemId: $e');
    }
  }

  /// Delete a metadata override from Firestore.
  Future<void> removeMetadataOverrideFromCloud(String itemId) async {
    if (itemId.startsWith('local_')) return;
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      final sanitizedId = _sanitizeDocId(itemId);
      await _firestore!
          .collection('users')
          .doc(uid)
          .collection('metadata_overrides')
          .doc(sanitizedId)
          .delete();
      debugPrint('[FirebaseSync] Metadata override removed for $itemId');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to remove metadata override for $itemId: $e');
    }
  }

  /// Fetch all metadata overrides from Firestore.
  Future<Map<String, Map<String, dynamic>>> restoreMetadataOverridesFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return {};

    try {
      final snapshot = await _firestore!
          .collection('users')
          .doc(uid)
          .collection('metadata_overrides')
          .get(const GetOptions(source: Source.serverAndCache));

      final results = <String, Map<String, dynamic>>{};
      for (final doc in snapshot.docs) {
        final data = doc.data();
        data.remove('updatedAt');
        final key = (data['itemId'] as String?) ?? doc.id;
        results[key] = data;
      }
      debugPrint('[FirebaseSync] Restored ${results.length} metadata override(s) from Cloud.');
      return results;
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to restore metadata overrides: $e');
      return {};
    }
  }

  // ─── GDrive Book Metadata Cloud Sync (GDrive Only) ─────────────────

  /// Sync a Google Drive book's metadata, chapters, and artwork to Firestore.
  /// Strictly skips local books (local books are device-only, reading progress only).
  Future<void> saveGDriveBookMetadata(Map<String, dynamic> bookData) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;
    if (bookData['isLocal'] == true) return;

    final bookId = bookData['bookId'] as String? ?? bookData['id'] as String?;
    if (bookId == null || bookId.isEmpty) return;

    try {
      
      final sanitizedBookId = _sanitizeDocId(bookId);

      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('gdrive_books')
          .doc(sanitizedBookId);

      final payload = Map<String, dynamic>.from(bookData);
      payload['bookId'] = bookId;
      payload['updatedAt'] = FieldValue.serverTimestamp();
      _cloudGDriveBooks[bookId] = payload;

      await docRef.set(payload, SetOptions(merge: true));
      debugPrint('[FirebaseSync] GDrive book metadata synced to Cloud: $bookId');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync GDrive book metadata ($bookId): $e');
    }
  }

  /// Batch sync Google Drive books metadata to Firestore.
  /// Strictly filters out local books.
  Future<void> batchSaveGDriveBooksMetadata(List<Map<String, dynamic>> booksList) async {
    final uid = _currentUid;
    if (uid == null || !isReady || booksList.isEmpty) return;

    final nonLocal = booksList.where((b) => b['isLocal'] != true).toList();
    if (nonLocal.isEmpty) return;

    try {
      
      final col = _firestore!
          .collection('users')
          .doc(uid)
          .collection('gdrive_books');

      const chunkSize = 50;
      for (var i = 0; i < nonLocal.length; i += chunkSize) {
        final chunk = nonLocal.sublist(i, min(i + chunkSize, nonLocal.length));
        final batch = _firestore!.batch();
        for (final b in chunk) {
          final bId = b['bookId'] as String? ?? b['id'] as String?;
          if (bId == null || bId.isEmpty) continue;
          final sanitizedBId = _sanitizeDocId(bId);
          final payload = Map<String, dynamic>.from(b);
          payload['bookId'] = bId;
          payload['updatedAt'] = FieldValue.serverTimestamp();
          _cloudGDriveBooks[bId] = payload;
          batch.set(col.doc(sanitizedBId), payload, SetOptions(merge: true));
        }
        await batch.commit();
      }
      debugPrint('[FirebaseSync] Batch saved ${nonLocal.length} GDrive books metadata to Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to batch save GDrive books metadata: $e');
    }
  }

  /// Delete a Google Drive book's metadata from Cloud.
  Future<void> removeGDriveBookMetadata(String bookId) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;
    try {
      
      final sanitizedBookId = _sanitizeDocId(bookId);
      _cloudGDriveBooks.remove(bookId);
      await _firestore!
          .collection('users')
          .doc(uid)
          .collection('gdrive_books')
          .doc(sanitizedBookId)
          .delete();
      debugPrint('[FirebaseSync] GDrive book metadata removed from Cloud: $bookId');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to remove GDrive book metadata ($bookId): $e');
    }
  }

  /// Fetch all GDrive books metadata from Cloud for disaster recovery / data wipe hydration.
  Future<Map<String, Map<String, dynamic>>> restoreGDriveBooksFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return {};

    try {
      
      final snapshot = await _firestore!
          .collection('users')
          .doc(uid)
          .collection('gdrive_books')
          .get(const GetOptions(source: Source.serverAndCache));

      final results = <String, Map<String, dynamic>>{};
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final bId = data['bookId'] as String? ?? doc.id;
        if (bId.isNotEmpty) {
          results[bId] = data;
          _cloudGDriveBooks[bId] = data;
        }
      }
      debugPrint('[FirebaseSync] Restored ${results.length} GDrive books metadata from Cloud.');
      return results;
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to restore GDrive books from Cloud: $e');
      return {};
    }
  }

  // ─── Listening Stats Cloud Sync ────────────────────────────────────

  /// Sync listening stats summary (total time, days map, items map) to Firestore.
  Future<void> syncListeningStats({
    required double totalTime,
    required Map<String, dynamic> days,
    required Map<String, dynamic> items,
  }) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      
      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('stats')
          .doc('summary');

      await docRef.set({
        'totalTime': totalTime,
        'days': days,
        'items': items,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      debugPrint('[FirebaseSync] Listening stats summary synced to Cloud (${totalTime.toStringAsFixed(1)}s).');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync listening stats: $e');
    }
  }

  /// Sync an individual listening session to Firestore.
  Future<void> syncListeningSession(Map<String, dynamic> session) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    final sessId = session['id'] as String?;
    if (sessId == null || sessId.isEmpty) return;

    try {
      
      final sanitizedSessId = _sanitizeDocId(sessId);
      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('stats_sessions')
          .doc(sanitizedSessId);

      final payload = Map<String, dynamic>.from(session);
      payload['syncedAt'] = FieldValue.serverTimestamp();
      await docRef.set(payload, SetOptions(merge: true));
      debugPrint('[FirebaseSync] Listening session "$sessId" synced to Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync listening session: $e');
    }
  }

  /// Restore listening stats summary from Firestore.
  Future<Map<String, dynamic>?> restoreListeningStatsFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return null;

    try {
      
      final doc = await _firestore!
          .collection('users')
          .doc(uid)
          .collection('stats')
          .doc('summary')
          .get(const GetOptions(source: Source.serverAndCache));

      if (doc.exists && doc.data() != null) {
        debugPrint('[FirebaseSync] Restored listening stats from Cloud.');
        return doc.data();
      }
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to restore listening stats: $e');
    }
    return null;
  }

  // ─── Direct Cloud Features (Notes, Reading Stats, Achievements) ─────

  Future<void> syncDirectCloudFeatures(Map<String, dynamic> payload) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      
      final docRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('settings')
          .doc('direct_cloud_features');

      final data = Map<String, dynamic>.from(payload);
      data['syncedAt'] = FieldValue.serverTimestamp();
      await docRef.set(data, SetOptions(merge: true));
      debugPrint('[FirebaseSync] Direct cloud features synced to Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to sync direct cloud features: $e');
    }
  }

  Future<Map<String, dynamic>?> restoreDirectCloudFeaturesFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return null;

    try {
      
      final doc = await _firestore!
          .collection('users')
          .doc(uid)
          .collection('settings')
          .doc('direct_cloud_features')
          .get(const GetOptions(source: Source.serverAndCache));

      if (doc.exists && doc.data() != null) {
        debugPrint('[FirebaseSync] Restored direct cloud features from Cloud.');
        return doc.data();
      }
    } catch (e) {
      debugPrint('[FirebaseSync] Failed to restore direct cloud features: $e');
    }
    return null;
  }

  // ─── Cloud Data Wipe & Destructive Operations ─────────────────────

  /// Helper to delete all documents in a user subcollection.
  Future<void> _deleteCollection(String collectionName) async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;

    try {
      
      final colRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection(collectionName);

      final snapshot = await colRef.get();
      if (snapshot.docs.isEmpty) return;

      const chunkSize = 50;
      for (var i = 0; i < snapshot.docs.length; i += chunkSize) {
        final chunk = snapshot.docs.sublist(
            i, min(i + chunkSize, snapshot.docs.length));
        final batch = _firestore!.batch();
        for (final doc in chunk) {
          batch.delete(doc.reference);
        }
        await batch.commit();
      }
      debugPrint('[FirebaseSync] Deleted collection "$collectionName" (${snapshot.docs.length} docs).');
    } catch (e) {
      debugPrint('[FirebaseSync] Error deleting collection "$collectionName": $e');
    }
  }

  /// Permanently delete podcast episode progress from Cloud Firestore.
  Future<void> clearPodcastProgressFromCloud() async {
    final uid = _currentUid;
    if (uid == null || !isReady) return;
    try {
      
      final colRef = _firestore!
          .collection('users')
          .doc(uid)
          .collection('progress');
      final snapshot = await colRef.get();
      final podcastDocs = snapshot.docs.where((d) {
        final id = d.id;
        return id.startsWith('show_') || id.contains('_ep_') || id.contains('-ep_');
      }).toList();
      if (podcastDocs.isNotEmpty) {
        const chunkSize = 50;
        for (var i = 0; i < podcastDocs.length; i += chunkSize) {
          final chunk = podcastDocs.sublist(
              i, min(i + chunkSize, podcastDocs.length));
          final batch = _firestore!.batch();
          for (final doc in chunk) {
            batch.delete(doc.reference);
          }
          await batch.commit();
        }
      }
      _progressRegistry.removeWhere(
          (k, _) => k.startsWith('show_') || k.contains('_ep_') || k.contains('-ep_'));
      debugPrint('[FirebaseSync] Cleared ${podcastDocs.length} podcast progress docs from Cloud.');
    } catch (e) {
      debugPrint('[FirebaseSync] Error clearing podcast progress from Cloud: $e');
    }
  }

  /// Permanently delete all playback progress and listening stats from Cloud.
  Future<void> clearAllProgressAndStatsFromCloud() async {
    await _deleteCollection('progress');
    await _deleteCollection('stats');
    await _deleteCollection('stats_sessions');
    _progressRegistry.clear();
    _titleAuthorIndex.clear();
    _fingerprintIndex.clear();
    debugPrint('[FirebaseSync] Cleared all progress and stats from Cloud.');
  }

  /// Permanently delete all libraries and cached book metadata from Cloud.
  Future<void> clearAllLibrariesAndBooksFromCloud() async {
    await _deleteCollection('libraries');
    await _deleteCollection('gdrive_books');
    _cloudGDriveBooks.clear();
    debugPrint('[FirebaseSync] Cleared all libraries and books from Cloud.');
  }

  /// Wipe entire user profile and all subcollections from Cloud Firestore.
  Future<void> wipeAllUserDataFromCloud() async {
    await clearAllProgressAndStatsFromCloud();
    await clearAllLibrariesAndBooksFromCloud();
    await _deleteCollection('settings');
    final uid = _currentUid;
    if (uid != null && isReady) {
      try {
        
        await _firestore!.collection('users').doc(uid).delete();
        debugPrint('[FirebaseSync] User root document wiped from Cloud.');
      } catch (e) {
        debugPrint('[FirebaseSync] Error wiping user root document: $e');
      }
    }
  }

  // ─── Helpers ───────────────────────────────────────────────────────

  String _sanitizeDocId(String raw) {
    return raw
        .replaceAll('/', '_')
        .replaceAll(' ', '_')
        .replaceAll('.', '_')
        .replaceAll('#', '_');
  }

  String _makeTitleAuthorKey(String title, String? author) {
    final t = title.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');
    final a = (author ?? '').toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');
    return '$t|$a';
  }
}
