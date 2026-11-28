import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'achievements.dart';
import 'firebase_sync_service.dart';
import 'mega/mega_sync_service.dart';
import 'onedrive/onedrive_sync_service.dart';
import 'scoped_prefs.dart';
import 'server_backend.dart';
import 'server_notifications.dart';
import 'user_account_service.dart';

/// Provides BookOrbit-style features (private notes, reading stats,
/// achievements with unlock notifications, and cloud-synced notifications)
/// for Direct Cloud backends (Google Drive, MEGA, OneDrive) without
/// modifying Audiobookshelf or BookOrbit.
class DirectCloudFeatures {
  DirectCloudFeatures._();
  static final DirectCloudFeatures instance = DirectCloudFeatures._();

  static const _notePrefix = 'dc_personal_note_';
  static const _achievementsEnabledKey = 'dc_achievements_enabled';
  static const _unlockedAchievementsKey = 'dc_unlocked_achievements';
  static const _notificationsKey = 'dc_notifications_list';
  static const _notificationLevelsKey = 'dc_notification_levels';
  static const _readTotalKey = 'dc_reading_total_time';
  static const _readDaysKey = 'dc_reading_days_map';
  static const _readBooksFinishedKey = 'dc_reading_books_finished';

  void _triggerCloudSync() {
    final b = ServerBackend.active;
    if (b.isMega) {
      unawaited(MegaSyncService.instance.syncToCloud());
    } else if (b.isOneDrive) {
      unawaited(OneDriveSyncService.instance.syncToCloud());
    } else if (b.isGDrive) {
      unawaited(exportSyncPayload().then(
        (p) => FirebaseSyncService.instance.syncDirectCloudFeatures(p),
      ));
    }
  }

  // ── Private Notes ──────────────────────────────────────────────────────────

  Future<String?> getPersonalNote(String itemId) async {
    final raw = await ScopedPrefs.getString('$_notePrefix$itemId');
    if (raw == null || raw.trim().isEmpty) return null;
    return raw.trim();
  }

  Future<bool> setPersonalNote(String itemId, String? note) async {
    final trimmed = note?.trim() ?? '';
    if (trimmed.isEmpty) {
      await ScopedPrefs.remove('$_notePrefix$itemId');
    } else {
      await ScopedPrefs.setString('$_notePrefix$itemId', trimmed);
    }
    _triggerCloudSync();
    return true;
  }

  Future<Map<String, dynamic>> attachPersonalNote(Map<String, dynamic> item) async {
    final id = item['id'] as String?;
    if (id == null || id.isEmpty) return item;
    final note = await getPersonalNote(id);
    if (note == null) return item;
    final bo = Map<String, dynamic>.from((item['bookOrbit'] as Map?) ?? const {});
    bo['personalNote'] = note;
    return {...item, 'bookOrbit': bo};
  }

  // ── Reading Stats & BookOrbit Stats Overlay ────────────────────────────────

  Future<void> recordReadingSeconds(double seconds, {bool finishedBook = false}) async {
    if (seconds <= 0 && !finishedBook) return;
    final prefs = await SharedPreferences.getInstance();
    if (seconds > 0) {
      final total = (prefs.getDouble(_readTotalKey) ?? 0.0) + seconds;
      await prefs.setDouble(_readTotalKey, total);

      final now = DateTime.now();
      final dayKey =
          '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      final daysRaw = prefs.getString(_readDaysKey);
      final days = daysRaw != null
          ? Map<String, dynamic>.from(jsonDecode(daysRaw) as Map)
          : <String, dynamic>{};
      days[dayKey] = ((days[dayKey] as num?)?.toDouble() ?? 0.0) + seconds;
      await prefs.setString(_readDaysKey, jsonEncode(days));
    }
    if (finishedBook) {
      final fin = (prefs.getInt(_readBooksFinishedKey) ?? 0) + 1;
      await prefs.setInt(_readBooksFinishedKey, fin);
    }
    _triggerCloudSync();
  }

  Future<Map<String, dynamic>> enrichListeningStats(
    Map<String, dynamic> baseStats,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final readTotal = prefs.getDouble(_readTotalKey) ?? 0.0;
    final readDaysRaw = prefs.getString(_readDaysKey);
    final readDays = readDaysRaw != null
        ? Map<String, dynamic>.from(jsonDecode(readDaysRaw) as Map)
        : <String, dynamic>{};
    final listenDays = Map<String, dynamic>.from(
      (baseStats['days'] as Map?) ?? const {},
    );
    final listenTotal = (baseStats['totalTime'] as num?)?.toDouble() ?? 0.0;

    final mergedDays = <String, dynamic>{...listenDays};
    for (final e in readDays.entries) {
      mergedDays[e.key] =
          ((mergedDays[e.key] as num?)?.toDouble() ?? 0.0) +
              ((e.value as num?)?.toDouble() ?? 0.0);
    }

    final booksFinished = prefs.getInt(_readBooksFinishedKey) ?? 0;

    return {
      ...baseStats,
      'totalTime': listenTotal + readTotal,
      'days': mergedDays,
      'bookOrbit': {
        'listenDays': listenDays,
        'readDays': readDays,
        'totalListening': listenTotal,
        'totalReading': readTotal,
        'listenTime': listenTotal,
        'readTime': readTotal,
        'booksRead': booksFinished,
      },
    };
  }

  // ── Achievements ───────────────────────────────────────────────────────────

  Future<bool?> achievementsEnabled() async {
    final v = await ScopedPrefs.getBool(_achievementsEnabledKey);
    return v ?? true;
  }

  Future<bool> setAchievementsEnabled(bool enabled) async {
    await ScopedPrefs.setBool(_achievementsEnabledKey, enabled);
    _triggerCloudSync();
    return true;
  }

  Future<int> _countNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final scope = UserAccountService().activeScopeKey;
    final fullPrefix = scope.isEmpty ? _notePrefix : '$scope:$_notePrefix';
    return prefs.getKeys().where((k) => k.startsWith(fullPrefix)).length;
  }

  Future<Map<String, String>> _loadUnlockedMap() async {
    final raw = await ScopedPrefs.getString(_unlockedAchievementsKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      return Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveUnlockedMap(Map<String, String> unlocked) async {
    await ScopedPrefs.setString(_unlockedAchievementsKey, jsonEncode(unlocked));
  }

  Future<AchievementCatalogue> computeAchievementsFromRawData({
    required Map<String, dynamic>? stats,
    required List<Map<String, dynamic>> progressList,
    required List<dynamic> sessions,
    required int podcastShowsCount,
    required Iterable<({
      bool hasEbook,
      List<String> genres,
      String author,
      String? series,
      String? narrator,
      String? publishedYear,
      double durationSeconds,
    })> books,
  }) async {
    final totalSec = (stats?['totalTime'] as num?)?.toDouble() ?? 0.0;
    final bo = stats?['bookOrbit'] as Map?;
    final readSec = (bo?['totalReading'] as num?)?.toDouble() ?? 0.0;
    final daysMap = Map<String, dynamic>.from((stats?['days'] as Map?) ?? const {});
    final finished = progressList.where((p) => p['isFinished'] == true).length;

    var totalBooks = 0;
    var ebookCount = 0;
    var classicCount = 0;
    var longestHours = 0.0;
    final genres = <String>{};
    final authors = <String>{};
    final seriesSet = <String>{};
    final narrators = <String>{};

    for (final b in books) {
      totalBooks++;
      if (b.hasEbook) ebookCount++;
      for (final g in b.genres) {
        final t = g.trim().toLowerCase();
        if (t.isNotEmpty) genres.add(t);
      }
      final a = b.author.trim();
      if (a.isNotEmpty && a.toLowerCase() != 'unknown author') {
        authors.add(a.toLowerCase());
      }
      final s = b.series?.trim() ?? '';
      if (s.isNotEmpty) seriesSet.add(s.toLowerCase());
      final n = b.narrator?.trim() ?? '';
      if (n.isNotEmpty) narrators.add(n.toLowerCase());
      final yr = int.tryParse(b.publishedYear?.trim() ?? '');
      if (yr != null && yr > 0 && yr < 1980) classicCount++;
      final hrs = b.durationSeconds / 3600.0;
      if (hrs > longestHours) longestHours = hrs;
    }

    bool hasNight = false;
    bool hasEarly = false;
    for (final s in sessions) {
      if (s is Map) {
        final startedAt = (s['startedAt'] as num?)?.toInt();
        if (startedAt != null && startedAt > 0) {
          final dt = DateTime.fromMillisecondsSinceEpoch(startedAt);
          if (dt.hour >= 23 || dt.hour < 4) hasNight = true;
          if (dt.hour >= 5 && dt.hour < 8) hasEarly = true;
        }
      }
    }

    return computeAchievements(
      totalSeconds: totalSec,
      readingSeconds: readSec,
      daysMap: daysMap,
      totalBooks: totalBooks,
      finishedBooks: finished,
      ebookCount: ebookCount,
      genresCount: genres.length,
      authorsCount: authors.length,
      seriesCount: seriesSet.length,
      narratorsCount: narrators.length,
      podcastShowsCount: podcastShowsCount,
      classicBooksCount: classicCount,
      longestBookHours: longestHours,
      hasNightSession: hasNight,
      hasEarlySession: hasEarly,
    );
  }

  Future<AchievementCatalogue> computeAchievements({
    required double totalSeconds,
    required double readingSeconds,
    required Map<String, dynamic> daysMap,
    required int totalBooks,
    required int finishedBooks,
    int ebookCount = 0,
    int genresCount = 0,
    int authorsCount = 0,
    int seriesCount = 0,
    int narratorsCount = 0,
    int podcastShowsCount = 0,
    int classicBooksCount = 0,
    double longestBookHours = 0.0,
    bool hasNightSession = false,
    bool hasEarlySession = false,
  }) async {
    final hours = totalSeconds / 3600.0;
    final readHours = readingSeconds / 3600.0;
    final activeDays = daysMap.length;
    final notesCount = await _countNotes();
    final unlockedMap = await _loadUnlockedMap();
    final now = DateTime.now();

    // Compute day-based habits
    double maxDayHours = 0.0;
    bool hasSaturday = false;
    bool hasSunday = false;
    final monthsSet = <String>{};
    for (final entry in daysMap.entries) {
      final sec = (entry.value as num?)?.toDouble() ?? 0.0;
      if (sec / 3600.0 > maxDayHours) maxDayHours = sec / 3600.0;
      final dt = DateTime.tryParse(entry.key);
      if (dt != null) {
        if (dt.weekday == DateTime.saturday) hasSaturday = true;
        if (dt.weekday == DateTime.sunday) hasSunday = true;
        monthsSet.add('${dt.year}-${dt.month}');
      }
    }
    final weekendActive = hasSaturday && hasSunday;
    final activeMonths = monthsSet.length;

    var sortIdx = 0;
    final rawList = <Achievement>[];

    Achievement make({
      required String key,
      String? groupKey,
      int? tier,
      required String category,
      required String name,
      required String description,
      required String iconName,
      required AchievementRarity rarity,
      double? threshold,
      bool hidden = false,
      required bool earned,
      double? currentProgress,
    }) {
      sortIdx++;
      final awardedStr = unlockedMap[key];
      final awardedAt = awardedStr != null
          ? DateTime.tryParse(awardedStr)
          : (earned ? now : null);
      return Achievement(
        key: key,
        groupKey: groupKey,
        tier: tier,
        category: category,
        name: name,
        description: description,
        iconName: iconName,
        rarity: rarity,
        threshold: threshold,
        hidden: hidden,
        sortOrder: sortIdx,
        earned: earned,
        awardedAt: awardedAt,
        currentProgress: currentProgress,
      );
    }

    // 1. Hours Listened & Read (10 tiers)
    const hourTiers = [
      (1, 'First Hour', 'Spend 1 hour listening or reading.', AchievementRarity.common),
      (5, 'Warming Up', 'Spend 5 hours listening or reading.', AchievementRarity.common),
      (10, 'Dedicated Listener', 'Spend 10 hours listening or reading.', AchievementRarity.common),
      (25, 'Avid Consumer', 'Spend 25 hours listening or reading.', AchievementRarity.rare),
      (50, 'Marathoner', 'Spend 50 hours listening or reading.', AchievementRarity.rare),
      (100, 'Centurion', 'Spend 100 hours listening or reading.', AchievementRarity.epic),
      (250, 'Quarter Millennium', 'Spend 250 hours listening or reading.', AchievementRarity.epic),
      (500, 'Half Millennium', 'Spend 500 hours listening or reading.', AchievementRarity.legendary),
      (750, 'Grand Master', 'Spend 750 hours listening or reading.', AchievementRarity.legendary),
      (1000, 'Millennium Legend', 'Spend 1,000 hours listening or reading.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < hourTiers.length; i++) {
      final (h, title, desc, rar) = hourTiers[i];
      rawList.add(make(
        key: 'hours_$h',
        groupKey: 'hours_read',
        tier: i + 1,
        category: 'reading',
        name: title,
        description: desc,
        iconName: 'headphones',
        rarity: rar,
        threshold: h.toDouble(),
        earned: hours >= h,
        currentProgress: hours,
      ));
    }

    // 2. Books Finished (8 tiers)
    const finTiers = [
      (1, 'Cover to Cover', 'Finish your first book.', AchievementRarity.common),
      (3, 'Getting Started', 'Finish 3 books.', AchievementRarity.common),
      (5, 'Bookworm', 'Finish 5 books.', AchievementRarity.common),
      (10, 'Page Turner', 'Finish 10 books.', AchievementRarity.rare),
      (25, 'Voracious Reader', 'Finish 25 books.', AchievementRarity.rare),
      (50, 'Bibliophile', 'Finish 50 books.', AchievementRarity.epic),
      (100, 'Century Scholar', 'Finish 100 books.', AchievementRarity.legendary),
      (200, 'Immortal Library', 'Finish 200 books.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < finTiers.length; i++) {
      final (c, title, desc, rar) = finTiers[i];
      rawList.add(make(
        key: 'fin_$c',
        groupKey: 'books_finished',
        tier: i + 1,
        category: 'reading',
        name: title,
        description: desc,
        iconName: 'check_circle',
        rarity: rar,
        threshold: c.toDouble(),
        earned: finishedBooks >= c,
        currentProgress: finishedBooks.toDouble(),
      ));
    }

    // 3. Library Builder (8 tiers)
    const libTiers = [
      (1, 'First Shelf', 'Add your first book to cloud storage.', AchievementRarity.common),
      (5, 'Starter Stack', 'Have 5 books in your cloud library.', AchievementRarity.common),
      (10, 'Growing Shelf', 'Have 10 books in your cloud library.', AchievementRarity.common),
      (25, 'Collector', 'Have 25 books in your cloud library.', AchievementRarity.rare),
      (50, 'Curator', 'Have 50 books in your cloud library.', AchievementRarity.rare),
      (100, 'Archivist', 'Have 100 books in your cloud library.', AchievementRarity.epic),
      (250, 'Grand Librarian', 'Have 250 books in your cloud library.', AchievementRarity.epic),
      (500, 'Alexandria', 'Have 500 books in your cloud library.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < libTiers.length; i++) {
      final (c, title, desc, rar) = libTiers[i];
      rawList.add(make(
        key: 'lib_$c',
        groupKey: 'library_builder',
        tier: i + 1,
        category: 'library',
        name: title,
        description: desc,
        iconName: 'library_books',
        rarity: rar,
        threshold: c.toDouble(),
        earned: totalBooks >= c,
        currentProgress: totalBooks.toDouble(),
      ));
    }

    // 4. Active Days / Dedication Streak (8 tiers)
    const streakTiers = [
      (2, 'Two-Day Spark', 'Listen or read across 2 days.', AchievementRarity.common),
      (3, 'Three-Day Rhythm', 'Listen or read across 3 days.', AchievementRarity.common),
      (7, 'Weekly Habit', 'Listen or read across 7 days.', AchievementRarity.common),
      (14, 'Fortnight Focus', 'Listen or read across 14 days.', AchievementRarity.rare),
      (30, 'Monthly Routine', 'Listen or read across 30 days.', AchievementRarity.rare),
      (60, 'Two-Month Devotion', 'Listen or read across 60 days.', AchievementRarity.epic),
      (100, 'Hundred-Day Club', 'Listen or read across 100 days.', AchievementRarity.epic),
      (365, 'Year-Round Listener', 'Listen or read across 365 days.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < streakTiers.length; i++) {
      final (d, title, desc, rar) = streakTiers[i];
      rawList.add(make(
        key: 'streak_$d',
        groupKey: 'streak',
        tier: i + 1,
        category: 'dedication',
        name: title,
        description: desc,
        iconName: 'local_fire_department',
        rarity: rar,
        threshold: d.toDouble(),
        earned: activeDays >= d,
        currentProgress: activeDays.toDouble(),
      ));
    }

    // 5. Private Notes / Annotator (5 tiers)
    const noteTiers = [
      (1, 'Note Taker', 'Add a private note to a book.', AchievementRarity.common),
      (5, 'Margin Scribbler', 'Add private notes to 5 books.', AchievementRarity.common),
      (15, 'Thoughtful Reader', 'Add private notes to 15 books.', AchievementRarity.rare),
      (30, 'Commentator', 'Add private notes to 30 books.', AchievementRarity.epic),
      (50, 'Scholar’s Margin', 'Add private notes to 50 books.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < noteTiers.length; i++) {
      final (c, title, desc, rar) = noteTiers[i];
      rawList.add(make(
        key: 'notes_$c',
        groupKey: 'annotator',
        tier: i + 1,
        category: 'exploration',
        name: title,
        description: desc,
        iconName: 'edit_note',
        rarity: rar,
        threshold: c.toDouble(),
        earned: notesCount >= c,
        currentProgress: notesCount.toDouble(),
      ));
    }

    // 6. Genre Explorer (6 tiers)
    const genreTiers = [
      (1, 'First Genre', 'Have books tagged with a genre.', AchievementRarity.common),
      (3, 'Genre Hopper', 'Explore 3 different genres.', AchievementRarity.common),
      (5, 'Eclectic Taste', 'Explore 5 different genres.', AchievementRarity.rare),
      (10, 'Renaissance Mind', 'Explore 10 different genres.', AchievementRarity.rare),
      (15, 'Omnivore', 'Explore 15 different genres.', AchievementRarity.epic),
      (25, 'Master of All Genres', 'Explore 25 different genres.', AchievementRarity.legendary),
    ];
    for (var i = 0; i < genreTiers.length; i++) {
      final (c, title, desc, rar) = genreTiers[i];
      rawList.add(make(
        key: 'genre_$c',
        groupKey: 'genre_explorer',
        tier: i + 1,
        category: 'exploration',
        name: title,
        description: desc,
        iconName: 'explore',
        rarity: rar,
        threshold: c.toDouble(),
        earned: genresCount >= c,
        currentProgress: genresCount.toDouble(),
      ));
    }

    // 7. Ebook & Hybrid Milestones (5 achievements)
    rawList.addAll([
      make(
        key: 'ebook_shelf',
        category: 'library',
        name: 'Digital Pages',
        description: 'Add an EPUB, PDF, or CBZ ebook to your cloud library.',
        iconName: 'menu_book',
        rarity: AchievementRarity.common,
        threshold: 1,
        earned: ebookCount >= 1,
        currentProgress: ebookCount.toDouble(),
      ),
      make(
        key: 'ebook_collection',
        category: 'library',
        name: 'E-Library',
        description: 'Collect 10 ebooks or PDFs in your cloud library.',
        iconName: 'menu_book',
        rarity: AchievementRarity.rare,
        threshold: 10,
        earned: ebookCount >= 10,
        currentProgress: ebookCount.toDouble(),
      ),
      make(
        key: 'read_1h',
        category: 'reading',
        name: 'Quiet Reading',
        description: 'Spend 1 hour reading ebooks or PDFs.',
        iconName: 'auto_stories',
        rarity: AchievementRarity.common,
        threshold: 1,
        earned: readHours >= 1,
        currentProgress: readHours,
      ),
      make(
        key: 'read_10h',
        category: 'reading',
        name: 'Deep Reader',
        description: 'Spend 10 hours reading ebooks or PDFs.',
        iconName: 'auto_stories',
        rarity: AchievementRarity.rare,
        threshold: 10,
        earned: readHours >= 10,
        currentProgress: readHours,
      ),
      make(
        key: 'hybrid_reader',
        category: 'reading',
        name: 'Sight & Sound',
        description: 'Both listen to audiobooks and read ebooks.',
        iconName: 'headphones',
        rarity: AchievementRarity.rare,
        earned: (totalSeconds - readingSeconds) > 60 && readingSeconds > 60,
      ),
    ]);

    // 8. Exploration, Authors, Series, Narrators, Podcasts & Classics (10 achievements)
    rawList.addAll([
      make(
        key: 'authors_5',
        category: 'exploration',
        name: 'Voice Seeker',
        description: 'Collect books by 5 different authors.',
        iconName: 'person',
        rarity: AchievementRarity.common,
        threshold: 5,
        earned: authorsCount >= 5,
        currentProgress: authorsCount.toDouble(),
      ),
      make(
        key: 'authors_20',
        category: 'exploration',
        name: 'Literary Circle',
        description: 'Collect books by 20 different authors.',
        iconName: 'person',
        rarity: AchievementRarity.rare,
        threshold: 20,
        earned: authorsCount >= 20,
        currentProgress: authorsCount.toDouble(),
      ),
      make(
        key: 'series_1',
        category: 'library',
        name: 'Saga Begins',
        description: 'Have at least 1 book series in your library.',
        iconName: 'collections_bookmark',
        rarity: AchievementRarity.common,
        threshold: 1,
        earned: seriesCount >= 1,
        currentProgress: seriesCount.toDouble(),
      ),
      make(
        key: 'series_5',
        category: 'library',
        name: 'World Builder',
        description: 'Collect 5 different book series.',
        iconName: 'collections_bookmark',
        rarity: AchievementRarity.rare,
        threshold: 5,
        earned: seriesCount >= 5,
        currentProgress: seriesCount.toDouble(),
      ),
      make(
        key: 'narrators_5',
        category: 'exploration',
        name: 'Cast of Voices',
        description: 'Have 5 different narrators in your library.',
        iconName: 'record_voice_over',
        rarity: AchievementRarity.common,
        threshold: 5,
        earned: narratorsCount >= 5,
        currentProgress: narratorsCount.toDouble(),
      ),
      make(
        key: 'podcast_1',
        category: 'exploration',
        name: 'On Air',
        description: 'Subscribe to your first podcast show.',
        iconName: 'podcasts',
        rarity: AchievementRarity.common,
        threshold: 1,
        earned: podcastShowsCount >= 1,
        currentProgress: podcastShowsCount.toDouble(),
      ),
      make(
        key: 'podcast_5',
        category: 'exploration',
        name: 'Podcaster',
        description: 'Subscribe to 5 podcast shows.',
        iconName: 'podcasts',
        rarity: AchievementRarity.rare,
        threshold: 5,
        earned: podcastShowsCount >= 5,
        currentProgress: podcastShowsCount.toDouble(),
      ),
      make(
        key: 'classic_1',
        category: 'exploration',
        name: 'Time Traveler',
        description: 'Own a book published before 1980.',
        iconName: 'history_edu',
        rarity: AchievementRarity.rare,
        threshold: 1,
        earned: classicBooksCount >= 1,
        currentProgress: classicBooksCount.toDouble(),
      ),
      make(
        key: 'epic_tome',
        category: 'library',
        name: 'Epic Tome',
        description: 'Own an audiobook longer than 20 hours.',
        iconName: 'hourglass_full',
        rarity: AchievementRarity.rare,
        threshold: 20,
        earned: longestBookHours >= 20,
        currentProgress: longestBookHours,
      ),
      make(
        key: 'leviathan',
        category: 'library',
        name: 'Leviathan',
        description: 'Own an audiobook longer than 40 hours.',
        iconName: 'hourglass_full',
        rarity: AchievementRarity.epic,
        threshold: 40,
        hidden: true,
        earned: longestBookHours >= 40,
        currentProgress: longestBookHours,
      ),
    ]);

    // 9. Dedication & Habits (7 achievements)
    rawList.addAll([
      make(
        key: 'weekend_warrior',
        category: 'dedication',
        name: 'Weekend Immersion',
        description: 'Listen or read on both Saturday and Sunday.',
        iconName: 'weekend',
        rarity: AchievementRarity.common,
        earned: weekendActive,
      ),
      make(
        key: 'binge_2h',
        category: 'dedication',
        name: 'Binge Session',
        description: 'Log 2+ hours in a single day.',
        iconName: 'bolt',
        rarity: AchievementRarity.rare,
        threshold: 2,
        earned: maxDayHours >= 2,
        currentProgress: maxDayHours,
      ),
      make(
        key: 'binge_5h',
        category: 'dedication',
        name: 'All-Day Immersion',
        description: 'Log 5+ hours in a single day.',
        iconName: 'bolt',
        rarity: AchievementRarity.epic,
        threshold: 5,
        hidden: true,
        earned: maxDayHours >= 5,
        currentProgress: maxDayHours,
      ),
      make(
        key: 'months_3',
        category: 'dedication',
        name: 'Seasonal Listener',
        description: 'Stay active across 3 different months.',
        iconName: 'calendar_month',
        rarity: AchievementRarity.common,
        threshold: 3,
        earned: activeMonths >= 3,
        currentProgress: activeMonths.toDouble(),
      ),
      make(
        key: 'months_6',
        category: 'dedication',
        name: 'Half-Year Club',
        description: 'Stay active across 6 different months.',
        iconName: 'calendar_month',
        rarity: AchievementRarity.rare,
        threshold: 6,
        earned: activeMonths >= 6,
        currentProgress: activeMonths.toDouble(),
      ),
      make(
        key: 'months_12',
        category: 'dedication',
        name: 'Full Circle',
        description: 'Stay active across 12 different months.',
        iconName: 'calendar_month',
        rarity: AchievementRarity.legendary,
        threshold: 12,
        earned: activeMonths >= 12,
        currentProgress: activeMonths.toDouble(),
      ),
      make(
        key: 'night_owl',
        category: 'dedication',
        name: 'Night Owl',
        description: 'Listen or read late at night (11 PM – 4 AM).',
        iconName: 'nights_stay',
        rarity: AchievementRarity.rare,
        hidden: true,
        earned: hasNightSession,
      ),
      make(
        key: 'early_bird',
        category: 'dedication',
        name: 'Early Bird',
        description: 'Start a session early in the morning (5 AM – 8 AM).',
        iconName: 'wb_sunny',
        rarity: AchievementRarity.rare,
        hidden: true,
        earned: hasEarlySession,
      ),
    ]);

    // Check for newly unlocked achievements and emit notifications
    var unlockedChanged = false;
    final newlyUnlocked = <Achievement>[];
    for (final a in rawList) {
      if (a.earned && !unlockedMap.containsKey(a.key)) {
        unlockedMap[a.key] = now.toIso8601String();
        unlockedChanged = true;
        newlyUnlocked.add(a);
      }
    }

    if (unlockedChanged) {
      await _saveUnlockedMap(unlockedMap);
      final enabled = await achievementsEnabled() ?? true;
      if (enabled) {
        for (final a in newlyUnlocked.take(3)) {
          await _pushNotificationInternal(
            type: 'achievement_unlocked',
            title: 'Achievement Unlocked: ${a.name}',
            message: a.description,
            actionUrl: '/achievements',
          );
        }
      }
      _triggerCloudSync();
    }

    return AchievementCatalogue(
      achievements: rawList,
      totalEarned: rawList.where((a) => a.earned).length,
      totalAvailable: rawList.length,
    );
  }

  // ── Notifications ──────────────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>> _loadNotificationMaps() async {
    final raw = await ScopedPrefs.getString(_notificationsKey);
    if (raw == null || raw.isEmpty) {
      final initial = [
        {
          'id': 1,
          'type': 'library_sync',
          'title': 'Cloud Library Ready',
          'message':
              'Ebooks, PDFs, audiobooks, private notes, and achievements are synced with your cloud account.',
          'read': false,
          'count': 1,
          'createdAt': DateTime.now().toIso8601String(),
        }
      ];
      await ScopedPrefs.setString(_notificationsKey, jsonEncode(initial));
      return initial;
    }
    try {
      return (jsonDecode(raw) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveNotificationMaps(List<Map<String, dynamic>> list) async {
    await ScopedPrefs.setString(_notificationsKey, jsonEncode(list));
  }

  Future<void> _pushNotificationInternal({
    required String type,
    required String title,
    String? message,
    String? actionUrl,
  }) async {
    final list = await _loadNotificationMaps();
    if (list.any((m) => m['title'] == title && m['type'] == type)) return;
    final nextId = list.fold<int>(
          0,
          (maxId, m) => ((m['id'] as num?)?.toInt() ?? 0) > maxId
              ? (m['id'] as num).toInt()
              : maxId,
        ) +
        1;
    list.insert(0, {
      'id': nextId,
      'type': type,
      'title': title,
      if (message != null) 'message': message,
      if (actionUrl != null) 'actionUrl': actionUrl,
      'read': false,
      'count': 1,
      'createdAt': DateTime.now().toIso8601String(),
    });
    if (list.length > 50) list.removeRange(50, list.length);
    await _saveNotificationMaps(list);
  }

  Future<({List<ServerNotification> items, int total})> serverNotifications({
    int limit = 20,
    int offset = 0,
  }) async {
    final maps = await _loadNotificationMaps();
    final items = maps.map((m) {
      return ServerNotification(
        id: (m['id'] as num?)?.toInt() ?? 0,
        type: m['type'] as String? ?? 'library_sync',
        title: m['title'] as String? ?? '',
        message: m['message'] as String?,
        actionUrl: m['actionUrl'] as String?,
        read: m['read'] == true,
        count: (m['count'] as num?)?.toInt() ?? 1,
        createdAt: m['createdAt'] != null
            ? DateTime.tryParse(m['createdAt'] as String)
            : null,
      );
    }).toList();
    final end = (offset + limit).clamp(0, items.length);
    final slice = offset >= items.length
        ? const <ServerNotification>[]
        : items.sublist(offset, end);
    return (items: slice, total: items.length);
  }

  Future<int> unreadNotificationCount() async {
    final maps = await _loadNotificationMaps();
    return maps.where((m) => m['read'] != true).length;
  }

  Future<bool> markNotificationRead(int id) async {
    final maps = await _loadNotificationMaps();
    for (final m in maps) {
      if ((m['id'] as num?)?.toInt() == id) m['read'] = true;
    }
    await _saveNotificationMaps(maps);
    _triggerCloudSync();
    return true;
  }

  Future<bool> markAllNotificationsRead() async {
    final maps = await _loadNotificationMaps();
    for (final m in maps) {
      m['read'] = true;
    }
    await _saveNotificationMaps(maps);
    _triggerCloudSync();
    return true;
  }

  Future<bool> dismissNotification(int id) async {
    final maps = await _loadNotificationMaps();
    maps.removeWhere((m) => (m['id'] as num?)?.toInt() == id);
    await _saveNotificationMaps(maps);
    _triggerCloudSync();
    return true;
  }

  Future<bool> clearNotifications() async {
    await _saveNotificationMaps([]);
    _triggerCloudSync();
    return true;
  }

  Future<Map<String, String>> notificationLevels() async {
    final raw = await ScopedPrefs.getString(_notificationLevelsKey);
    if (raw != null) {
      try {
        return Map<String, String>.from(jsonDecode(raw) as Map);
      } catch (_) {}
    }
    return const {
      'library': 'all',
      'achievements': 'all',
      'sync': 'important',
    };
  }

  Future<bool> setNotificationLevels(Map<String, String> levels) async {
    await ScopedPrefs.setString(_notificationLevelsKey, jsonEncode(levels));
    _triggerCloudSync();
    return true;
  }

  Future<void> clearProgressAndStats() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().toList()) {
      if (k == _readTotalKey ||
          k == _readDaysKey ||
          k == _readBooksFinishedKey ||
          k.contains(_unlockedAchievementsKey) ||
          k.contains(_notificationsKey)) {
        await prefs.remove(k);
      }
    }
  }

  /// Clears all Direct Cloud app data while preserving active authentication
  /// credentials and saved account entries so Factory Reset keeps the user signed in.
  static Future<void> clearPrefsPreservingAuth(SharedPreferences prefs) async {
    const exactAuthKeys = {
      'server_url',
      'server_backend',
      'token',
      'refresh_token',
      'is_legacy_token',
      'username',
      'user_id',
      'custom_headers',
      'firebase_sync_user_email',
      'mega_sid',
      'mega_master_key',
      'mega_email',
      'mega_user_name',
      'onedrive_access_token',
      'onedrive_refresh_token',
      'onedrive_token_expiry',
      'onedrive_user_email',
      'onedrive_user_name',
      'onedrive_custom_client_id',
      'active_account_key',
      'saved_accounts_v1',
      'podcast_rss_subscriptions_v1',
    };
    final preserved = <String, Object>{};
    for (final k in prefs.getKeys()) {
      if (exactAuthKeys.contains(k) ||
          k.startsWith('saved_accounts') ||
          k.startsWith('user_accounts')) {
        final v = prefs.get(k);
        if (v != null) preserved[k] = v;
      }
    }
    await prefs.clear();
    for (final e in preserved.entries) {
      final v = e.value;
      if (v is String) {
        await prefs.setString(e.key, v);
      } else if (v is bool) {
        await prefs.setBool(e.key, v);
      } else if (v is int) {
        await prefs.setInt(e.key, v);
      } else if (v is double) {
        await prefs.setDouble(e.key, v);
      } else if (v is List<String>) {
        await prefs.setStringList(e.key, v);
      }
    }
  }

  // ── Cloud Sync Export / Import ─────────────────────────────────────────────

  Future<Map<String, dynamic>> exportSyncPayload() async {
    final prefs = await SharedPreferences.getInstance();
    final scope = UserAccountService().activeScopeKey;
    final noteFullPrefix = scope.isEmpty ? _notePrefix : '$scope:$_notePrefix';

    final notes = <String, String>{};
    for (final k in prefs.getKeys()) {
      if (k.startsWith(noteFullPrefix)) {
        final itemId = k.substring(noteFullPrefix.length);
        final v = prefs.getString(k);
        if (v != null && v.isNotEmpty) notes[itemId] = v;
      }
    }

    final readDaysRaw = prefs.getString(_readDaysKey);
    final readDays = readDaysRaw != null
        ? Map<String, dynamic>.from(jsonDecode(readDaysRaw) as Map)
        : <String, dynamic>{};

    return {
      'notes': notes,
      'reading': {
        'totalTime': prefs.getDouble(_readTotalKey) ?? 0.0,
        'days': readDays,
        'booksFinished': prefs.getInt(_readBooksFinishedKey) ?? 0,
      },
      'achievements': {
        'enabled': await achievementsEnabled() ?? true,
        'unlocked': await _loadUnlockedMap(),
      },
      'notifications': {
        'items': await _loadNotificationMaps(),
        'levels': await notificationLevels(),
      },
      'updatedAt': DateTime.now().toIso8601String(),
    };
  }

  Future<void> importSyncPayload(Map<String, dynamic> data) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      // 1. Restore private notes
      final notes = data['notes'];
      if (notes is Map) {
        for (final entry in notes.entries) {
          final itemId = entry.key.toString();
          final val = entry.value?.toString() ?? '';
          if (val.isNotEmpty) {
            final existing = await getPersonalNote(itemId);
            if (existing == null || existing.isEmpty) {
              await ScopedPrefs.setString('$_notePrefix$itemId', val);
            }
          }
        }
      }

      // 2. Restore reading stats
      final reading = data['reading'];
      if (reading is Map) {
        final cloudTotal = (reading['totalTime'] as num?)?.toDouble() ?? 0.0;
        final localTotal = prefs.getDouble(_readTotalKey) ?? 0.0;
        if (cloudTotal > localTotal) {
          await prefs.setDouble(_readTotalKey, cloudTotal);
        }

        final cloudFin = (reading['booksFinished'] as num?)?.toInt() ?? 0;
        final localFin = prefs.getInt(_readBooksFinishedKey) ?? 0;
        if (cloudFin > localFin) {
          await prefs.setInt(_readBooksFinishedKey, cloudFin);
        }

        final cloudDays = reading['days'];
        if (cloudDays is Map) {
          final localRaw = prefs.getString(_readDaysKey);
          final merged = localRaw != null
              ? Map<String, dynamic>.from(jsonDecode(localRaw) as Map)
              : <String, dynamic>{};
          for (final e in cloudDays.entries) {
            final cv = (e.value as num?)?.toDouble() ?? 0.0;
            final lv = (merged[e.key] as num?)?.toDouble() ?? 0.0;
            if (cv > lv) merged[e.key.toString()] = cv;
          }
          await prefs.setString(_readDaysKey, jsonEncode(merged));
        }
      }

      // 3. Restore achievements
      final ach = data['achievements'];
      if (ach is Map) {
        if (ach['enabled'] is bool) {
          await ScopedPrefs.setBool(
              _achievementsEnabledKey, ach['enabled'] as bool);
        }
        final cloudUnlocked = ach['unlocked'];
        if (cloudUnlocked is Map) {
          final localUnlocked = await _loadUnlockedMap();
          for (final e in cloudUnlocked.entries) {
            localUnlocked.putIfAbsent(
                e.key.toString(), () => e.value.toString());
          }
          await _saveUnlockedMap(localUnlocked);
        }
      }

      // 4. Restore notifications
      final notifs = data['notifications'];
      if (notifs is Map) {
        final cloudLevels = notifs['levels'];
        if (cloudLevels is Map) {
          await ScopedPrefs.setString(
              _notificationLevelsKey, jsonEncode(cloudLevels));
        }
        final cloudItems = notifs['items'];
        if (cloudItems is List && cloudItems.isNotEmpty) {
          final localItems = await _loadNotificationMaps();
          final seenTitles =
              localItems.map((m) => '${m['type']}|${m['title']}').toSet();
          for (final c in cloudItems) {
            if (c is Map) {
              final m = Map<String, dynamic>.from(c);
              final key = '${m['type']}|${m['title']}';
              if (seenTitles.add(key)) {
                localItems.add(m);
              }
            }
          }
          await _saveNotificationMaps(localItems);
        }
      }
    } catch (e) {
      debugPrint('[DirectCloudFeatures] Error importing sync payload: $e');
    }
  }
}
