import 'dart:async';
import '../widgets/expressive.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/api_service.dart';
import '../services/audio_player_service.dart';
import '../services/gdrive_api_service.dart';
import '../services/local_library_service.dart';
import '../services/mega/mega_api_service.dart';
import '../services/onedrive/onedrive_api_service.dart';
import '../services/scoped_prefs.dart';
import '../services/server_backend.dart';
import '../services/server_task_tracker.dart';
import '../services/socket_service.dart';
import '../widgets/admin_adaptive_frame.dart';
import '../widgets/admin_task_indicator.dart';
import '../widgets/absorb_page_header.dart';
import '../widgets/cloud_backups_panel.dart';
import '../widgets/rmab_config_sheet.dart';
import '../widgets/overlay_toast.dart';
import '../l10n/app_localizations.dart';
import '../utils/desktop_workspace.dart';
import '../widgets/desktop_page_body.dart';
import '../widgets/offline_status_icon.dart';
import 'admin_users_screen.dart';
import 'admin_upload_screen.dart';
import 'admin_podcasts_screen.dart';
import 'admin_missing_items_screen.dart';
import 'admin_email_screen.dart';
import 'admin_api_keys_screen.dart';
import 'admin_libraries_screen.dart';
import 'admin_auth_settings_screen.dart';
import 'admin_server_settings_screen.dart';
import 'admin_server_logs_screen.dart';
import 'admin_stats_screen.dart';
import 'admin_sessions_screen.dart';
import '../services/mega/mega_sync_service.dart';
import '../services/onedrive/onedrive_sync_service.dart';
import '../services/firebase_sync_service.dart';

class _AdminNavigatorObserver extends NavigatorObserver {
  final VoidCallback onStackChanged;
  int routeDepth = 0;

  _AdminNavigatorObserver(this.onStackChanged);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    routeDepth++;
    onStackChanged();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    routeDepth--;
    onStackChanged();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    routeDepth--;
    onStackChanged();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    onStackChanged();
  }
}

class AdminScreen extends StatefulWidget {
  final ServerTaskTracker? taskTracker;

  const AdminScreen({super.key, this.taskTracker});
  @override State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> with WidgetsBindingObserver {
  static const _overviewSection = 'overview';

  bool _loading = true;
  bool _loadedOnce = false;
  List<dynamic> _users = [];
  List<dynamic> _onlineUsers = [];
  List<dynamic> _libraries = [];
  List<dynamic> _backups = [];
  List<dynamic> _sessions = [];
  final Map<String, Map<String, dynamic>> _libraryStats = {};
  final Map<String, int> _libraryIssues = {};
  String? _serverVersion;
  String? _rmabBaseUrl;
  String? _rmabApiToken;

  final Set<String> _scanningLibraries = {};
  final Set<String> _matchingLibraries = {};
  bool _creatingBackup = false;
  bool _purgingCache = false;
  bool _cloudSyncing = false;
  int _cloudOverviewTapCount = 0;
  bool _showDangerZone = false;
  late final ServerTaskTracker _taskTracker;
  late final bool _ownsTaskTracker;

  Timer? _issuesDebounce;
  Timer? _taskRefreshTimer;
  bool _refreshingTasks = false;
  final GlobalKey<NavigatorState> _desktopNavigatorKey = GlobalKey<NavigatorState>();
  late final _AdminNavigatorObserver _desktopNavigatorObserver;
  String _desktopSection = _overviewSection;
  bool _desktopNavigatorCanPop = false;
  bool _desktopNavigationChanging = false;
  int _desktopNavigationSerial = 0;
  bool _desktopUsersDirty = false;
  bool _desktopLibrariesDirty = false;
  bool _desktopOverviewDirty = false;
  int _desktopUsersDirtyGeneration = 0;
  int _desktopLibrariesDirtyGeneration = 0;
  int _desktopOverviewDirtyGeneration = 0;
  bool _desktopOverviewRefreshActive = false;
  Future<void>? _desktopUsersRefresh;
  Future<void>? _desktopLibrariesRefresh;
  bool? _desktopPresentation;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _desktopNavigatorObserver = _AdminNavigatorObserver(_onDesktopStackChanged);
    DesktopWorkspaceNavigator.registerExitGuard(this, _prepareForDesktopPaneReset);
    _ownsTaskTracker = widget.taskTracker == null;
    _taskTracker = widget.taskTracker ?? ServerTaskTracker();
    if (_ownsTaskTracker) _startTaskRefreshTimer();
    _loadAll();
    SocketService().addItemsChangedListener(_onItemsChanged);
    MegaSyncService.instance.syncRevision.addListener(_onSyncRevisionChanged);
    OneDriveSyncService.instance.syncRevision.addListener(_onSyncRevisionChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _desktopPresentation ??= isDesktopWorkspace(context);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    DesktopWorkspaceNavigator.unregisterExitGuard(this);
    SocketService().removeItemsChangedListener(_onItemsChanged);
    MegaSyncService.instance.syncRevision.removeListener(_onSyncRevisionChanged);
    OneDriveSyncService.instance.syncRevision.removeListener(_onSyncRevisionChanged);
    _issuesDebounce?.cancel();
    _taskRefreshTimer?.cancel();
    if (_ownsTaskTracker) _taskTracker.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_ownsTaskTracker) return;
    if (state == AppLifecycleState.resumed) {
      _startTaskRefreshTimer();
      unawaited(_refreshServerTasks());
    } else {
      _taskRefreshTimer?.cancel();
    }
  }

  void _startTaskRefreshTimer() {
    _taskRefreshTimer?.cancel();
    DateTime? last;
    _taskRefreshTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      // Socket events carry task changes; poll fast only while one runs or
      // the socket is down, otherwise catch up once a minute.
      final due = last == null ||
          DateTime.now().difference(last!) >= const Duration(minutes: 1);
      if (_taskTracker.runningCount > 0 || !SocketService().isConnected || due) {
        last = DateTime.now();
        unawaited(_refreshServerTasks());
      }
    });
  }

  Future<void> _refreshServerTasks() async {
    if (!mounted || _refreshingTasks) return;
    final service = context.read<AuthProvider>().apiService;
    if (service == null) return;
    _refreshingTasks = true;
    try {
      await _taskTracker.refresh(service);
    } finally {
      _refreshingTasks = false;
    }
  }

  // Scans flag items missing/invalid server-side and stream items_updated
  // events in chunks, so wait for a quiet moment then re-count once.
  void _onItemsChanged() {
    if (!mounted) return;
    _issuesDebounce?.cancel();
    _issuesDebounce = Timer(const Duration(seconds: 2), _refreshIssueCounts);
  }

  Future<void> _refreshIssueCounts() async {
    final api = context.read<AuthProvider>().apiService;
    if (api == null || !mounted) return;
    await Future.wait([
      for (final id in _libraryIds)
        api.getIssueItemCount(id).then((count) {
          if (mounted) setState(() => _libraryIssues[id] = count);
        }),
    ]);
  }

  Iterable<String> get _libraryIds => _libraries
      .map((lib) => lib['id'] as String? ?? '')
      .where((id) => id.isNotEmpty);

  // Only the library cards use these, so the page shows first and each card
  // fills in when its numbers arrive.
  Future<void> _loadLibraryCounts(ApiService api) => Future.wait([
        for (final id in _libraryIds)
          Future.wait([
            LocalLibraryService.isLocalLibrary(id)
                ? LocalLibraryService.instance.getLibraryStats(id)
                : api.getLibraryStats(id),
            LocalLibraryService.isLocalLibrary(id)
                ? Future.value(0)
                : api.getIssueItemCount(id),
          ]).then((r) {
            if (!mounted) return;
            setState(() {
              final stats = r[0] as Map<String, dynamic>?;
              if (stats != null) _libraryStats[id] = stats;
              _libraryIssues[id] = r[1] as int;
            });
          }),
      ]);

  Future<void> _loadAll() async {
    final usersGeneration = _desktopUsersDirtyGeneration;
    final librariesGeneration = _desktopLibrariesDirtyGeneration;
    final overviewGeneration = _desktopOverviewDirtyGeneration;
    final api = context.read<AuthProvider>().apiService;
    if (api == null) return;
    if (!_loadedOnce) setState(() => _loading = true);

    final auth = context.read<AuthProvider>();
    final isDirectCloud = auth.backend.isDirectCloud;
    if (isDirectCloud) {
      final futures = await Future.wait([
        api.getLibraries(),
        api.getAllSessions(limit: 10),
      ]);
      _libraries = futures[0];
      _sessions = futures[1];
      _serverVersion = auth.backend.isMega
          ? 'MEGA Cloud'
          : (auth.backend.isOneDrive ? 'OneDrive' : 'Google Drive');
      _users = const [];
      _onlineUsers = const [];
      _backups = const [];
      if (!mounted) return;
      setState(() {
        _loadedOnce = true;
        _loading = false;
      });
      await _loadLibraryCounts(api);
      return;
    }

    final taskRefresh = _refreshServerTasks();
    final futures = await Future.wait([
      api.getUsers(), api.getOnlineUsers(), api.getLibraries(), api.getBackups(), api.getAllSessions(limit: 10),
    ]);
    await taskRefresh;
    if (!mounted) return;
    _users = futures[0];
    _onlineUsers = futures[1];
    _libraries = futures[2];
    _backups = futures[3];
    _sessions = futures[4];
    _serverVersion = context.read<AuthProvider>().serverVersion;

    _rmabBaseUrl = await ScopedPrefs.getString(kRmabBaseUrlKey);
    if (!mounted) return;
    _rmabApiToken = await ScopedPrefs.getString(kRmabApiTokenKey);
    if (!mounted) return;
    if (_desktopUsersDirtyGeneration == usersGeneration) {
      _desktopUsersDirty = false;
    }
    if (_desktopLibrariesDirtyGeneration == librariesGeneration) {
      _desktopLibrariesDirty = false;
    }
    if (_desktopOverviewDirtyGeneration == overviewGeneration) {
      _desktopOverviewDirty = false;
    }
    setState(() {
      _loadedOnce = true;
      _loading = false;
    });
    _leaveUnavailablePodcastSection();
    await _loadLibraryCounts(api);
  }

  bool get _hasRmab =>
      (_rmabBaseUrl ?? '').isNotEmpty && (_rmabApiToken ?? '').isNotEmpty;

  bool get _hasPodcastLibrary => _libraries.any((l) => l['mediaType'] == 'podcast');

  Map<String, dynamic>? _findLibrary(bool Function(Map<String, dynamic>) test) {
    for (final l in _libraries) {
      if (l is Map<String, dynamic> && test(l)) return l;
    }
    return null;
  }

  List<dynamic> get _activeSessions => _sessions.where((s) {
    final updatedAt = s['updatedAt'] as num? ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    return (now - updatedAt) < 300000;
  }).toList();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context)!;
    final auth = context.watch<AuthProvider>();
    final isDirectCloud = auth.backend.isDirectCloud;
    int cloudTotalBooks = 0;
    int cloudTotalBytes = 0;
    double cloudTotalDur = 0.0;
    if (isDirectCloud) {
      for (final entry in _libraryStats.entries) {
        final libId = entry.key;
        final lib = _findLibrary((l) => l['id'] == libId);
        if (lib != null && lib['mediaType'] == 'podcast') continue;
        if (libId == 'podcast_lib_web') continue;
        final s = entry.value;
        final items = s['totalItems'];
        if (items is num) cloudTotalBooks += items.toInt();
        final size = s['totalSize'];
        if (size is num) cloudTotalBytes += size.toInt();
        final dur = s['totalDuration'];
        if (dur is num) cloudTotalDur += dur.toDouble();
      }
    }

    final desktopPresentation = _desktopPresentation ?? false;
    if (desktopPresentation) {
      return _buildDesktopScaffold(context, l);
    }

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: _loading
            ? const Center(child: AdaptiveSpinner(strokeWidth: 2))
            : DesktopPageBody(
                child: RefreshIndicator(
                onRefresh: _loadAll,
                notificationPredicate: (n) => !desktopPresentation && n.depth == 0,
                child: ListView(
                  padding: EdgeInsets.only(
                      bottom: desktopPresentation ? 24 : 80),
                  children: [
                    // ── Header ──
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
                      child: Row(children: [
                        Expanded(child: AbsorbPageHeader(title: l.adminTitle, padding: EdgeInsets.zero)),
                        ListenableBuilder(
                          listenable: _taskTracker,
                          builder: (_, __) => AdminTaskIndicator(
                            tasks: _taskTracker.visibleTasks,
                            onPressed: () => showAdminTasksSheet(context, _taskTracker),
                          ),
                        ),
                        if (desktopPresentation)
                          IconButton(
                            tooltip: l.refreshTooltip,
                            icon: Icon(Icons.refresh_rounded, color: cs.onSurfaceVariant),
                            onPressed: _loadAll,
                          ),
                        IconButton(icon: Icon(Icons.close_rounded, color: cs.onSurfaceVariant), onPressed: () => Navigator.pop(context)),
                      ]),
                    ),
                    const SizedBox(height: 20),

                    if (isDirectCloud) ...[
                      // ── Cloud Overview ──
                      _section(cs, tt, _cloudOverviewTitle(auth)),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: GestureDetector(
                          onTap: _onCloudOverviewTap,
                          child: Container(
                            padding: const EdgeInsets.all(16),
                            decoration: _cardDeco(cs),
                            child: Row(children: [
                              _stat(tt, cs, Icons.cloud_done_rounded, '${_libraries.length}', 'Libraries'),
                              _stat(tt, cs, Icons.menu_book_rounded, '$cloudTotalBooks', l.adminLibraryBooks),
                              _stat(tt, cs, Icons.storage_rounded, _fmtB(cloudTotalBytes), l.adminLibrarySize),
                              _stat(tt, cs, Icons.schedule_rounded, _fmtD(cloudTotalDur), l.adminLibraryDuration),
                            ]),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildCloudSyncCard(cs, tt, auth),
                      const SizedBox(height: 8),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: CloudBackupsPanel(
                          onRestored: _loadAll,
                          showDelete: _showDangerZone,
                        ),
                      ),
                      if (_showDangerZone) _buildDangerZoneSection(cs, tt, auth),
                      const SizedBox(height: 28),
                    ] else ...[
                      // ── Server Overview ──
                      _section(cs, tt, l.adminServer),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Container(
                          padding: const EdgeInsets.all(16),
                          decoration: _cardDeco(cs),
                          child: Row(children: [
                            _stat(tt, cs, Icons.dns_rounded, _serverVersion ?? '–', l.adminVersion),
                            _stat(tt, cs, Icons.people_rounded, '${_users.length}', l.adminUsers),
                            _stat(tt, cs, Icons.wifi_rounded, '${_onlineUsers.length}', l.adminOnline),
                            _stat(tt, cs, Icons.backup_rounded, '${_backups.length}', l.adminBackupsLabel),
                          ]),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(children: [
                          Expanded(child: _actionBtn(cs, tt, Icons.backup_rounded, l.adminBackup, _creatingBackup, _createBackup)),
                          const SizedBox(width: 10),
                          Expanded(child: _actionBtn(cs, tt, Icons.cleaning_services_rounded, l.adminPurgeCache, _purgingCache, _purgeCache)),
                        ]),
                      ),
                      const SizedBox(height: 28),
                    ],

                    // ── Manage Buttons ──
                    _section(cs, tt, l.adminManage),
                    if (isDirectCloud)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(children: [
                          _navButton(cs, tt,
                            icon: Icons.library_books_rounded,
                            label: l.adminLibrariesManage,
                            subtitle: l.adminLibrariesManageSubtitle,
                            onTap: () async {
                              await Navigator.push(context, MaterialPageRoute(
                                builder: (_) => AdminLibrariesScreen(libraries: _libraries)));
                              _loadAll();
                            },
                          ),
                          const SizedBox(height: 10),
                          _navButton(cs, tt,
                            icon: Icons.description_outlined,
                            label: 'Server logs',
                            subtitle: l.sendLogsSubtitle,
                            onTap: () {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => const AdminServerLogsScreen()));
                            },
                          ),
                          const SizedBox(height: 10),
                          _navButton(cs, tt,
                            icon: Icons.bar_chart_rounded,
                            label: l.adminStats,
                            subtitle: l.adminStatsSubtitle,
                            onTap: () {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => const AdminStatsScreen()));
                            },
                          ),
                          const SizedBox(height: 10),
                          _navButton(cs, tt,
                            icon: Icons.history_rounded,
                            label: l.adminAllSessions,
                            subtitle: l.adminAllSessionsSubtitle,
                            onTap: () async {
                              await Navigator.push(context, MaterialPageRoute(
                                builder: (_) => AdminSessionsScreen(users: _users)));
                              _loadAll();
                            },
                          ),
                        ]),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(children: [
                          _navButton(cs, tt,
                            icon: Icons.people_rounded,
                          label: l.adminUsers,
                          subtitle: l.adminUsersSubtitle(_users.length, _onlineUsers.length),
                          onTap: () async {
                            await Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminUsersScreen(users: _users, onlineUsers: _onlineUsers, libraries: _libraries)));
                            _loadAll();
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.cloud_upload_rounded,
                          label: l.adminUploadTitle,
                          subtitle: l.adminUploadSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminUploadScreen(
                                libraries: _libraries,
                                initialLibraryId: context.read<AuthProvider>().defaultLibraryId,
                                apiService: context.read<AuthProvider>().apiService,
                              ),
                            ));
                          },
                        ),
                        const SizedBox(height: 10),
                        if (_hasPodcastLibrary)
                          _navButton(cs, tt,
                            icon: Icons.podcasts_rounded,
                            label: l.adminPodcasts,
                            subtitle: l.adminPodcastsSubtitle,
                            onTap: () {
                              final podLib = _findLibrary((l) => l['mediaType'] == 'podcast');
                              if (podLib != null) {
                                Navigator.push(context, MaterialPageRoute(
                                  builder: (_) => AdminPodcastsScreen(library: podLib)));
                              }
                            },
                          ),
                        if (_hasPodcastLibrary) const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.email_rounded,
                          label: l.adminEmail,
                          subtitle: l.adminEmailSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminEmailScreen(users: _users)));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.vpn_key_rounded,
                          label: l.adminApiKeys,
                          subtitle: l.adminApiKeysSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminApiKeysScreen(users: _users)));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.library_books_rounded,
                          label: l.adminLibrariesManage,
                          subtitle: l.adminLibrariesManageSubtitle,
                          onTap: () async {
                            await Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminLibrariesScreen(libraries: _libraries)));
                            _loadAll();
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.tune_rounded,
                          label: l.adminServerSettings,
                          subtitle: l.adminServerSettingsSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const AdminServerSettingsScreen()));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.lock_person_rounded,
                          label: l.adminAuthentication,
                          subtitle: l.adminAuthenticationSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const AdminAuthSettingsScreen()));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.description_outlined,
                          label: 'Server logs',
                          subtitle: l.sendLogsSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const AdminServerLogsScreen()));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.bar_chart_rounded,
                          label: l.adminStats,
                          subtitle: l.adminStatsSubtitle,
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const AdminStatsScreen()));
                          },
                        ),
                        const SizedBox(height: 10),
                        _navButton(cs, tt,
                          icon: Icons.history_rounded,
                          label: l.adminAllSessions,
                          subtitle: l.adminAllSessionsSubtitle,
                          onTap: () async {
                            await Navigator.push(context, MaterialPageRoute(
                              builder: (_) => AdminSessionsScreen(users: _users)));
                            _loadAll();
                          },
                        ),
                        const SizedBox(height: 10),
                        if (_hasRmab) _rmabTile(cs, tt) else _rmabAddRow(cs, tt),
                      ]),
                    ),
                    const SizedBox(height: 28),

                    // ── Active Sessions ──
                    if (_activeSessions.isNotEmpty) ...[
                      _section(cs, tt, l.adminListeningNow),
                      ..._activeSessions.map((s) => _sessionCard(cs, tt, s)),
                      const SizedBox(height: 18),
                    ],

                    // ── Libraries ──
                    _section(cs, tt, l.adminLibraries),
                    ListenableBuilder(
                      listenable: _taskTracker,
                      builder: (_, __) => Column(
                        children: _libraries
                            .map((lib) => _libraryCard(cs, tt, lib))
                            .toList(),
                      ),
                    ),
                  ],
                ),
              ),
              ),
      ),
    );
  }

  // ─── Shared Widgets ─────────────────────────────────────────

  Widget _buildDesktopScaffold(BuildContext context, AppLocalizations l) {
    final outerNavigator = Navigator.of(context);
    final isDirectCloud = context.watch<AuthProvider>().backend.isDirectCloud;
    final destinations = isDirectCloud
        ? <AdminSectionDestination>[
            AdminSectionDestination(_overviewSection, Icons.dashboard_rounded, 'Overview'),
            AdminSectionDestination('libraries', Icons.library_books_rounded, l.adminLibrariesManage),
            const AdminSectionDestination('logs', Icons.description_outlined, 'Server logs'),
            AdminSectionDestination('stats', Icons.bar_chart_rounded, l.adminStats),
            AdminSectionDestination('sessions', Icons.history_rounded, l.adminAllSessions),
          ]
        : <AdminSectionDestination>[
            AdminSectionDestination(_overviewSection, Icons.dashboard_rounded, l.adminServer),
            AdminSectionDestination('users', Icons.people_rounded, l.adminUsers),
            AdminSectionDestination('upload', Icons.cloud_upload_rounded, l.adminUploadTitle),
            if (_hasPodcastLibrary || _desktopSection == 'podcasts')
              AdminSectionDestination('podcasts', Icons.podcasts_rounded, l.adminPodcasts),
            AdminSectionDestination('email', Icons.email_rounded, l.adminEmail),
            AdminSectionDestination('api-keys', Icons.vpn_key_rounded, l.adminApiKeys),
            AdminSectionDestination('libraries', Icons.library_books_rounded, l.adminLibrariesManage),
            AdminSectionDestination('server-settings', Icons.tune_rounded, l.adminServerSettings),
            AdminSectionDestination('authentication', Icons.lock_person_rounded, l.adminAuthentication),
            const AdminSectionDestination('logs', Icons.description_outlined, 'Server logs'),
            AdminSectionDestination('stats', Icons.bar_chart_rounded, l.adminStats),
            AdminSectionDestination('sessions', Icons.history_rounded, l.adminAllSessions),
          ];

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: _loading
            ? const Center(child: AdaptiveSpinner(strokeWidth: 2))
            : PopScope(
                canPop: !_desktopNavigatorCanPop,
                onPopInvokedWithResult: (didPop, result) {
                  if (didPop) return;
                  final navigator = _desktopNavigatorKey.currentState;
                  if (navigator != null) unawaited(navigator.maybePop(result));
                },
                child: AdminAdaptiveFrame(
                  desktopMode: true,
                  title: l.adminTitle,
                  selectedSection: _desktopSection,
                  destinations: destinations,
                  onSectionSelected: (section) => unawaited(_selectDesktopSection(section)),
                  child: Navigator(
                    key: _desktopNavigatorKey,
                    observers: [_desktopNavigatorObserver],
                    onDidRemovePage: (_) {},
                    pages: [
                      MaterialPage<void>(
                        key: const ValueKey('admin-overview-page'),
                        name: '/admin/overview',
                        child: Builder(
                          builder: (pageContext) => _buildDesktopOverview(
                            pageContext,
                            onClose: () => outerNavigator.pop(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildDesktopOverview(BuildContext pageContext, {required VoidCallback onClose}) {
    final cs = Theme.of(pageContext).colorScheme;
    final tt = Theme.of(pageContext).textTheme;
    final l = AppLocalizations.of(pageContext)!;
    final auth = pageContext.watch<AuthProvider>();
    final isDirectCloud = auth.backend.isDirectCloud;
    int cloudTotalBooks = 0;
    int cloudTotalBytes = 0;
    double cloudTotalDur = 0.0;
    if (isDirectCloud) {
      for (final entry in _libraryStats.entries) {
        final libId = entry.key;
        final lib = _findLibrary((l) => l['id'] == libId);
        if (lib != null && lib['mediaType'] == 'podcast') continue;
        if (libId == 'podcast_lib_web') continue;
        final s = entry.value;
        final items = s['totalItems'];
        if (items is num) cloudTotalBooks += items.toInt();
        final size = s['totalSize'];
        if (size is num) cloudTotalBytes += size.toInt();
        final dur = s['totalDuration'];
        if (dur is num) cloudTotalDur += dur.toDouble();
      }
    }

    return DesktopPageBody(
      maxWidth: 1040,
      child: RefreshIndicator(
        onRefresh: _loadAll,
        notificationPredicate: (_) => false,
        child: ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
              child: Row(children: [
                Expanded(child: AbsorbPageHeader(title: l.adminTitle, padding: EdgeInsets.zero)),
                IconButton(
                  tooltip: l.refreshTooltip,
                  icon: Icon(Icons.refresh_rounded, color: cs.onSurfaceVariant),
                  onPressed: _loadAll,
                ),
                IconButton(
                  icon: Icon(Icons.close_rounded, color: cs.onSurfaceVariant),
                  onPressed: onClose,
                ),
              ]),
            ),
            const SizedBox(height: 20),
            if (isDirectCloud) ...[
              _section(cs, tt, _cloudOverviewTitle(auth)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: GestureDetector(
                  onTap: _onCloudOverviewTap,
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: _cardDeco(cs),
                    child: Row(children: [
                      _stat(tt, cs, Icons.cloud_done_rounded, '${_libraries.length}', 'Libraries'),
                      _stat(tt, cs, Icons.menu_book_rounded, '$cloudTotalBooks', l.adminLibraryBooks),
                      _stat(tt, cs, Icons.storage_rounded, _fmtB(cloudTotalBytes), l.adminLibrarySize),
                      _stat(tt, cs, Icons.schedule_rounded, _fmtD(cloudTotalDur), l.adminLibraryDuration),
                    ]),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              _buildCloudSyncCard(cs, tt, auth),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: CloudBackupsPanel(
                  onRestored: _loadAll,
                  showDelete: _showDangerZone,
                ),
              ),
              if (_showDangerZone) _buildDangerZoneSection(cs, tt, auth),
              const SizedBox(height: 28),
            ] else ...[
              _section(cs, tt, l.adminServer),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: _cardDeco(cs),
                  child: Row(children: [
                    _stat(tt, cs, Icons.dns_rounded, _serverVersion ?? '–', l.adminVersion),
                    _stat(tt, cs, Icons.people_rounded, '${_users.length}', l.adminUsers),
                    _stat(tt, cs, Icons.wifi_rounded, '${_onlineUsers.length}', l.adminOnline),
                    _stat(tt, cs, Icons.backup_rounded, '${_backups.length}', l.adminBackupsLabel),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(children: [
                  Expanded(child: _actionBtn(cs, tt, Icons.backup_rounded, l.adminBackup, _creatingBackup, _createBackup)),
                  const SizedBox(width: 10),
                  Expanded(child: _actionBtn(cs, tt, Icons.cleaning_services_rounded, l.adminPurgeCache, _purgingCache, _purgeCache)),
                ]),
              ),
              const SizedBox(height: 28),
              _section(cs, tt, l.adminRmab),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _hasRmab ? _rmabTile(cs, tt) : _rmabAddRow(cs, tt),
              ),
              const SizedBox(height: 28),
              if (_activeSessions.isNotEmpty) ...[
                _section(cs, tt, l.adminListeningNow),
                ..._activeSessions.map((session) => _sessionCard(cs, tt, session)),
                const SizedBox(height: 18),
              ],
            ],
            _section(cs, tt, l.adminLibraries),
            ListenableBuilder(
              listenable: _taskTracker,
              builder: (_, __) => Column(
                children: _libraries.map((library) => _libraryCard(cs, tt, library)).toList(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _onSyncRevisionChanged() {
    if (mounted) setState(() {});
  }

  String _cloudOverviewTitle(AuthProvider auth) {
    if (auth.backend.isMega) return 'MEGA Cloud Overview';
    if (auth.backend.isOneDrive) return 'OneDrive Overview';
    return 'Google Drive Overview';
  }

  void _onCloudOverviewTap() {
    if (_showDangerZone) return;
    _cloudOverviewTapCount++;
    if (_cloudOverviewTapCount >= 10) {
      setState(() => _showDangerZone = true);
      showOverlayToast(
        context,
        'Danger Zone unlocked',
        icon: Icons.warning_amber_rounded,
      );
    } else if (_cloudOverviewTapCount >= 3) {
      final rem = 10 - _cloudOverviewTapCount;
      showOverlayToast(
        context,
        '$rem more tap${rem == 1 ? '' : 's'} to reveal Danger Zone',
        icon: Icons.touch_app_rounded,
      );
    }
  }

  String _platformStoreName(ServerBackend b) => switch (b) {
        ServerBackend.mega => 'MEGA Cloud',
        ServerBackend.onedrive => 'OneDrive',
        ServerBackend.gdrive => 'Firebase Cloud',
        _ => 'Cloud',
      };

  Future<void> _stopAndSyncPlayback() async {
    final player = AudioPlayerService();
    if (player.hasBook) {
      await player.stop();
    }
  }

  Future<void> _showConfirmationGateDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String expectedText,
    required Future<void> Function() onConfirmed,
  }) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _AdminConfirmationGateDialog(
        title: title,
        message: message,
        expectedText: expectedText,
        onConfirmed: onConfirmed,
      ),
    );
  }

  Widget _buildDangerZoneSection(ColorScheme cs, TextTheme tt, AuthProvider auth) {
    final storeName = _platformStoreName(auth.backend);
    final driveName = auth.backend.isMega
        ? 'MEGA'
        : auth.backend.isOneDrive
            ? 'OneDrive'
            : 'Google Drive';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Container(
        decoration: BoxDecoration(
          color: cs.errorContainer.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.error.withValues(alpha: 0.3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, color: cs.error, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    'Danger Zone',
                    style: tt.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: cs.error,
                    ),
                  ),
                ],
              ),
            ),
            ValueListenableBuilder<bool>(
              valueListenable: OfflineStatusIcon.showInTopbarNotifier,
              builder: (_, visible, __) => SwitchListTile(
                secondary: Icon(Icons.cloud_done_rounded, color: cs.error),
                title: Text(
                  'Show Connection Toggle in Top Bar',
                  style: tt.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                subtitle: Text(
                  'Reveal the online/offline cloud toggle button in the top bar (hidden by default)',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                value: visible,
                onChanged: (val) async {
                  await OfflineStatusIcon.setShowInTopbar(val);
                  if (mounted) setState(() {});
                },
              ),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            ListTile(
              leading: Icon(Icons.history_toggle_off_rounded, color: cs.error),
              title: Text(
                'Reset Progress and Stats',
                style: tt.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: cs.error,
                ),
              ),
              subtitle: Text(
                'Resets all playback progress, bookmarks, and stats locally and from $storeName (including podcast progress across synced clouds)',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              onTap: () => _showConfirmationGateDialog(
                context,
                title: 'Reset Progress & Stats?',
                message:
                    'This will reset playback progress, bookmarks, finished state, and statistics locally and on $storeName (and podcast progress across synced clouds).',
                expectedText: 'RESET PROGRESS',
                onConfirmed: () async {
                  await _stopAndSyncPlayback();
                  if (auth.backend.isMega) {
                    await MegaApiService.resetAllProgressAndStats();
                  } else if (auth.backend.isOneDrive) {
                    await OneDriveApiService.resetAllProgressAndStats();
                  } else {
                    await GDriveApiService.resetAllProgressAndStats();
                  }
                  if (mounted) {
                    await context.read<LibraryProvider>().clearAllProgressInMemory();
                  }
                  if (mounted) {
                    showOverlayToast(
                      context,
                      'Progress and stats have been reset.',
                      icon: Icons.check_circle_outline_rounded,
                    );
                    await _loadAll();
                  }
                },
              ),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            ListTile(
              leading: Icon(Icons.folder_delete_rounded, color: cs.error),
              title: Text(
                'Remove Libraries and DB',
                style: tt.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: cs.error,
                ),
              ),
              subtitle: Text(
                'Removes all libraries and cached book metadata locally and from $storeName',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              onTap: () => _showConfirmationGateDialog(
                context,
                title: 'Remove Libraries & DB?',
                message:
                    'This will remove all saved libraries and cached book metadata locally and from $storeName.\n\nYour underlying files on $driveName will NOT be touched.',
                expectedText: 'REMOVE LIBRARIES',
                onConfirmed: () async {
                  await _stopAndSyncPlayback();
                  if (auth.backend.isMega) {
                    await MegaApiService.removeAllLibrariesAndDb();
                  } else if (auth.backend.isOneDrive) {
                    await OneDriveApiService.removeAllLibrariesAndDb();
                  } else {
                    await GDriveApiService.removeAllLibrariesAndDb();
                  }
                  if (mounted) {
                    await context.read<LibraryProvider>().loadLibraries();
                    showOverlayToast(
                      context,
                      'Libraries and database removed.',
                      icon: Icons.check_circle_outline_rounded,
                    );
                    await _loadAll();
                  }
                },
              ),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            ListTile(
              leading: Icon(Icons.delete_forever_rounded, color: cs.error),
              title: Text(
                'Factory Reset',
                style: tt.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: cs.error,
                ),
              ),
              subtitle: Text(
                'Wipes local database, cache, covers, settings, and $storeName sync data (keeps you signed in)',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              onTap: () => _showConfirmationGateDialog(
                context,
                title: 'Factory Reset?',
                message:
                    'CAUTION: This will permanently wipe local database, cached books, covers, and settings, AND clear synced data from $storeName.\n\nYou will remain signed in with a clean slate.',
                expectedText: 'FACTORY RESET',
                onConfirmed: () async {
                  await _stopAndSyncPlayback();
                  if (auth.backend.isMega) {
                    await MegaApiService.factoryReset();
                  } else if (auth.backend.isOneDrive) {
                    await OneDriveApiService.factoryReset();
                  } else {
                    await GDriveApiService.factoryReset();
                  }
                  if (mounted) {
                    await context.read<LibraryProvider>().loadLibraries();
                    showOverlayToast(
                      context,
                      'Factory reset complete.',
                      icon: Icons.check_circle_outline_rounded,
                    );
                    await _loadAll();
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _syncStatusText(AuthProvider auth) {
    if (_cloudSyncing) return 'Syncing in progress...';
    if (auth.backend.isMega) {
      if (MegaSyncService.instance.isSyncing) return 'Syncing in progress...';
      if (MegaSyncService.instance.hasPendingChanges) return 'Pending changes to save';
      if (MegaSyncService.instance.lastSyncFailed) return 'Sync failed — tap Sync to retry';
      final last = MegaSyncService.instance.lastSyncTime;
      if (last != null) {
        final timeStr = '${last.hour.toString().padLeft(2, '0')}:${last.minute.toString().padLeft(2, '0')}:${last.second.toString().padLeft(2, '0')}';
        return 'Last synced today at $timeStr';
      }
      return 'Not synced yet — tap Sync';
    }
    if (auth.backend.isOneDrive) {
      if (OneDriveSyncService.instance.isSyncing) return 'Syncing in progress...';
      if (OneDriveSyncService.instance.hasPendingChanges) return 'Pending changes to save';
      final last = OneDriveSyncService.instance.lastSyncTime;
      if (last != null) {
        final timeStr = '${last.hour.toString().padLeft(2, '0')}:${last.minute.toString().padLeft(2, '0')}:${last.second.toString().padLeft(2, '0')}';
        return 'Last synced today at $timeStr';
      }
      return 'Not synced yet — tap Sync';
    }
    return 'Firebase Cloud Sync Connected';
  }

  Future<void> _syncCloudNow() async {
    final auth = context.read<AuthProvider>();
    if (_cloudSyncing) return;
    setState(() => _cloudSyncing = true);
    bool ok = false;
    try {
      if (auth.backend.isMega) {
        ok = await MegaSyncService.instance.syncToCloud();
      } else if (auth.backend.isOneDrive) {
        ok = await OneDriveSyncService.instance.syncToCloud();
      } else if (auth.backend.isGDrive) {
        await FirebaseSyncService.instance.flushImmediate();
        ok = true;
      }
    } catch (_) {
      ok = false;
    } finally {
      if (mounted) {
        setState(() => _cloudSyncing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(ok ? 'Cloud sync completed successfully' : 'Cloud sync failed'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Widget _buildCloudSyncCard(ColorScheme cs, TextTheme tt, AuthProvider auth) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: _cardDeco(cs),
        child: Row(children: [
          Icon(
            _cloudSyncing ||
                    (auth.backend.isMega && MegaSyncService.instance.isSyncing) ||
                    (auth.backend.isOneDrive && OneDriveSyncService.instance.isSyncing)
                ? Icons.sync_rounded
                : Icons.cloud_done_rounded,
            color: cs.primary,
            size: 24,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Cloud Drive Sync',
                  style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  _syncStatusText(auth),
                  style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
                ),
              ],
            ),
          ),
          FilledButton.tonalIcon(
            onPressed: _cloudSyncing ? null : _syncCloudNow,
            icon: _cloudSyncing
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.sync_rounded, size: 18),
            label: const Text('Sync Now'),
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
          ),
        ]),
      ),
    );
  }

  void _onDesktopStackChanged() {
    DesktopWorkspaceNavigator.notifyExitGuardChanged();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final canPop = _desktopNavigatorKey.currentState?.canPop() ?? false;
      if (canPop != _desktopNavigatorCanPop) {
        setState(() => _desktopNavigatorCanPop = canPop);
      }
    });
  }

  Future<void> _selectDesktopSection(String section) async {
    final navigator = _desktopNavigatorKey.currentState;
    if (navigator == null || _desktopNavigationChanging) return;
    if (section == _desktopSection &&
        (section != _overviewSection || !navigator.canPop())) return;

    final previousSection = _desktopSection;
    final previousSerial = _desktopNavigationSerial;
    _desktopNavigationChanging = true;
    final navigationSerial = ++_desktopNavigationSerial;

    try {
      if (!await _popDesktopNavigatorToOverview(navigator)) {
        _desktopNavigationSerial = previousSerial;
        return;
      }
      if (!mounted || _desktopNavigatorKey.currentState != navigator) return;
      _markDesktopSectionDirty(previousSection);

      if (section == _overviewSection) {
        if (_desktopSection != _overviewSection || _desktopNavigatorCanPop) {
          setState(() {
            _desktopSection = _overviewSection;
            _desktopNavigatorCanPop = false;
          });
        }
        unawaited(_refreshDesktopOverviewIfNeeded());
        return;
      }

      setState(() {
        _desktopSection = section;
        _desktopNavigatorCanPop = true;
      });
      final sectionPreparation = _prepareDesktopSectionInputs(section);
      final route = MaterialPageRoute<void>(
        settings: RouteSettings(name: '/admin/$section'),
        builder: (routeContext) => _buildPreparedDesktopSectionPage(
          routeContext,
          section,
          sectionPreparation,
        ),
      );
      unawaited(navigator.push(route).then((_) {
        if (!mounted || navigationSerial != _desktopNavigationSerial) return;
        setState(() {
          _desktopSection = _overviewSection;
          _desktopNavigatorCanPop = false;
        });
        _markDesktopSectionDirty(section);
        unawaited(_refreshDesktopOverviewIfNeeded());
      }));
    } finally {
      _desktopNavigationChanging = false;
    }
  }

  Future<bool> _prepareForDesktopPaneReset() async {
    if (!mounted || _desktopPresentation != true) return true;
    final navigator = _desktopNavigatorKey.currentState;
    if (navigator == null || !navigator.canPop()) return true;
    if (_desktopNavigationChanging) return false;

    final previousSerial = _desktopNavigationSerial;
    _desktopNavigationChanging = true;
    _desktopNavigationSerial++;
    try {
      if (!await _popDesktopNavigatorToOverview(navigator)) {
        _desktopNavigationSerial = previousSerial;
        return false;
      }
      if (mounted) {
        setState(() {
          _desktopSection = _overviewSection;
          _desktopNavigatorCanPop = false;
        });
      }
      return true;
    } finally {
      _desktopNavigationChanging = false;
    }
  }

  Future<bool> _popDesktopNavigatorToOverview(
    NavigatorState navigator,
  ) async {
    while (navigator.canPop()) {
      final routeDepth = _desktopNavigatorObserver.routeDepth;
      await navigator.maybePop();
      if (_desktopNavigatorObserver.routeDepth >= routeDepth) return false;
    }
    return true;
  }

  void _markDesktopSectionDirty(String section) {
    if (section == 'users') {
      _desktopUsersDirty = true;
      _desktopUsersDirtyGeneration++;
      _desktopOverviewDirty = true;
      _desktopOverviewDirtyGeneration++;
    } else if (section == 'libraries') {
      _desktopLibrariesDirty = true;
      _desktopLibrariesDirtyGeneration++;
      _desktopOverviewDirty = true;
      _desktopOverviewDirtyGeneration++;
    } else if (section == 'sessions') {
      _desktopOverviewDirty = true;
      _desktopOverviewDirtyGeneration++;
    }
  }

  Future<void> _refreshDesktopOverviewIfNeeded() async {
    if (!_desktopOverviewDirty || _desktopOverviewRefreshActive) return;
    _desktopOverviewRefreshActive = true;
    try {
      do {
        await _loadAll();
      } while (mounted && _desktopOverviewDirty);
    } catch (error) {
      debugPrint('[Admin] Could not refresh overview: $error');
    } finally {
      _desktopOverviewRefreshActive = false;
    }
  }

  Future<void>? _prepareDesktopSectionInputs(String nextSection) {
    if (_desktopUsersDirty &&
        (nextSection == 'email' ||
            nextSection == 'api-keys' ||
            nextSection == 'sessions')) {
      return _refreshDesktopUsers();
    }
    if (_desktopLibrariesDirty &&
        (nextSection == 'users' ||
            nextSection == 'upload' ||
            nextSection == 'podcasts')) {
      return _refreshDesktopLibraries();
    }
    return null;
  }

  Future<void> _refreshDesktopUsers() {
    final activeRefresh = _desktopUsersRefresh;
    if (activeRefresh != null) return activeRefresh;
    final refresh = _runDesktopUsersRefresh();
    _desktopUsersRefresh = refresh;
    unawaited(refresh.whenComplete(() {
      if (identical(_desktopUsersRefresh, refresh)) {
        _desktopUsersRefresh = null;
      }
    }));
    return refresh;
  }

  Future<void> _runDesktopUsersRefresh() async {
    if (!mounted) return;
    final api = context.read<AuthProvider>().apiService;
    if (api == null) return;
    try {
      do {
        final generation = _desktopUsersDirtyGeneration;
        final results = await Future.wait([
          api.getUsers(),
          api.getOnlineUsers(),
        ]);
        if (!mounted) return;
        setState(() {
          _users = results[0];
          _onlineUsers = results[1];
          if (_desktopUsersDirtyGeneration == generation) {
            _desktopUsersDirty = false;
          }
        });
      } while (mounted && _desktopUsersDirty);
    } catch (error) {
      debugPrint('[Admin] Could not refresh users: $error');
    }
  }

  Future<void> _refreshDesktopLibraries() {
    final activeRefresh = _desktopLibrariesRefresh;
    if (activeRefresh != null) return activeRefresh;
    final refresh = _runDesktopLibrariesRefresh();
    _desktopLibrariesRefresh = refresh;
    unawaited(refresh.whenComplete(() {
      if (identical(_desktopLibrariesRefresh, refresh)) {
        _desktopLibrariesRefresh = null;
      }
    }));
    return refresh;
  }

  Future<void> _runDesktopLibrariesRefresh() async {
    if (!mounted) return;
    final api = context.read<AuthProvider>().apiService;
    if (api == null) return;
    try {
      do {
        final generation = _desktopLibrariesDirtyGeneration;
        final libraries = await api.getLibraries();
        if (!mounted) return;
        setState(() {
          _libraries = libraries;
          if (_desktopLibrariesDirtyGeneration == generation) {
            _desktopLibrariesDirty = false;
          }
        });
      } while (mounted && _desktopLibrariesDirty);
      _leaveUnavailablePodcastSection();
    } catch (error) {
      debugPrint('[Admin] Could not refresh libraries: $error');
    }
  }

  void _leaveUnavailablePodcastSection() {
    if (_desktopPresentation != true ||
        _desktopSection != 'podcasts' ||
        _hasPodcastLibrary) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _desktopSection != 'podcasts' ||
          _hasPodcastLibrary) {
        return;
      }
      unawaited(_selectDesktopSection(_overviewSection));
    });
  }

  Widget _buildPreparedDesktopSectionPage(
    BuildContext routeContext,
    String section,
    Future<void>? preparation,
  ) {
    if (preparation == null) {
      return _buildDesktopSectionPage(routeContext, section);
    }
    return FutureBuilder<void>(
      future: preparation,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return Scaffold(
            backgroundColor: Theme.of(context).scaffoldBackgroundColor,
            body: const Center(
              child: AdaptiveSpinner(strokeWidth: 2),
            ),
          );
        }
        return _buildDesktopSectionPage(context, section);
      },
    );
  }

  Widget _buildDesktopSectionPage(BuildContext routeContext, String section) {
    switch (section) {
      case 'users':
        return AdminUsersScreen(users: _users, onlineUsers: _onlineUsers, libraries: _libraries);
      case 'upload':
        return AdminUploadScreen(
          libraries: _libraries,
          initialLibraryId: routeContext.read<AuthProvider>().defaultLibraryId,
          apiService: routeContext.read<AuthProvider>().apiService,
          onNavigationGuardChanged:
              DesktopWorkspaceNavigator.notifyExitGuardChanged,
        );
      case 'podcasts':
        final podcastLibrary = _findLibrary((library) => library['mediaType'] == 'podcast');
        return podcastLibrary == null
            ? const SizedBox.shrink()
            : AdminPodcastsScreen(library: podcastLibrary);
      case 'email':
        return AdminEmailScreen(users: _users);
      case 'api-keys':
        return AdminApiKeysScreen(users: _users);
      case 'libraries':
        return AdminLibrariesScreen(libraries: _libraries);
      case 'server-settings':
        return const AdminServerSettingsScreen();
      case 'authentication':
        return const AdminAuthSettingsScreen();
      case 'logs':
        return const AdminServerLogsScreen();
      case 'stats':
        return const AdminStatsScreen();
      case 'sessions':
        return AdminSessionsScreen(users: _users);
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _section(ColorScheme cs, TextTheme tt, String t) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
    child: Text(t, style: tt.labelLarge?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.6), fontWeight: FontWeight.w600, letterSpacing: 0.5)));

  BoxDecoration _cardDeco(ColorScheme cs) => BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(16));

  Widget _stat(TextTheme tt, ColorScheme cs, IconData ic, String v, String l) => Expanded(child: Column(children: [
    Icon(ic, size: 18, color: cs.onSurfaceVariant), const SizedBox(height: 6),
    Text(v, style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700, color: cs.onSurface)), const SizedBox(height: 2),
    Text(l, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.6), fontSize: 10)),
  ]));

  Widget _actionBtn(ColorScheme cs, TextTheme tt, IconData ic, String l, bool loading, VoidCallback onTap) =>
    GestureDetector(onTap: loading ? null : onTap, child: Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(14)),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        if (loading) SizedBox(width: 16, height: 16, child: AdaptiveSpinner(strokeWidth: 1.5, color: cs.onSurfaceVariant.withValues(alpha: 0.5)))
        else Icon(ic, size: 16, color: cs.onSurfaceVariant),
        const SizedBox(width: 8),
        Text(l, style: tt.labelMedium?.copyWith(color: loading ? cs.onSurface.withValues(alpha: 0.24) : cs.onSurface.withValues(alpha: 0.7), fontWeight: FontWeight.w600)),
      ])));

  Widget _navButton(ColorScheme cs, TextTheme tt, {required IconData icon, required String label, required String subtitle, required VoidCallback onTap}) =>
    GestureDetector(onTap: onTap, child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: _cardDeco(cs),
      child: Row(children: [
        Icon(icon, color: cs.onSurfaceVariant, size: 22), const SizedBox(width: 14),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600, color: cs.onSurface)),
          Text(subtitle, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.6))),
        ])),
        Icon(Icons.chevron_right_rounded, color: cs.onSurface.withValues(alpha: 0.15)),
      ])));

  // ─── ReadMeABook Integration ────────────────────────────────

  Widget _rmabTile(ColorScheme cs, TextTheme tt) {
    final l = AppLocalizations.of(context)!;
    return GestureDetector(
      onTap: _openRmabSheet,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: _cardDeco(cs),
        child: Row(children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Icon(Icons.menu_book_rounded, color: cs.onSurfaceVariant, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.adminRmab, style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600, color: cs.onSurface)),
            Text(l.adminRmabConnected, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.6))),
          ])),
          Icon(Icons.chevron_right_rounded, color: cs.onSurface.withValues(alpha: 0.15)),
        ]),
      ),
    );
  }

  Widget _rmabAddRow(ColorScheme cs, TextTheme tt) {
    final l = AppLocalizations.of(context)!;
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: _openRmabSheet,
        style: TextButton.styleFrom(
          foregroundColor: cs.onSurfaceVariant.withValues(alpha: 0.6),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        icon: const Icon(Icons.add_rounded, size: 16),
        label: Text(l.adminRmabAdd, style: tt.labelMedium),
      ),
    );
  }

  Future<void> _openRmabSheet() async {
    final l = AppLocalizations.of(context)!;
    final result =
        await showRmabConfigSheet(context, isAdminContext: true);
    if (!mounted || result == null) return;
    if (result.changed || result.disconnected) {
      await _loadAll();
      if (!mounted) return;
      _msg(
        result.disconnected
            ? l.rmabConfigDisconnectedSnackbar
            : l.rmabConfigSavedSnackbar,
        icon: result.disconnected
            ? Icons.link_off_rounded
            : Icons.check_circle_outline_rounded,
      );
    }
  }

  // ─── Library Card ───────────────────────────────────────────

  Widget _libraryCard(ColorScheme cs, TextTheme tt, dynamic lib) {
    final l = AppLocalizations.of(context)!;
    final isDirectCloud = context.watch<AuthProvider>().backend.isDirectCloud;
    final id = lib['id'] as String? ?? '';
    final name = lib['name'] as String? ?? l.libraryFallback;
    final mediaType = lib['mediaType'] as String? ?? 'book';
    final folders = (lib['folders'] as List?)?.length ?? 0;
    final stats = _libraryStats[id];
    final totalItems = stats?['totalItems'] ?? '-';
    final totalSize = stats?['totalSize'] as num?;
    final totalDur = stats?['totalDuration'] as num?;
    final isScanning = _scanningLibraries.contains(id) ||
        _taskTracker.isLibraryActionRunning('library-scan', id);
    final isMatching = _matchingLibraries.contains(id) ||
        _taskTracker.isLibraryActionRunning('library-match-all', id);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Container(padding: const EdgeInsets.all(16), decoration: _cardDeco(cs),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(mediaType == 'podcast' ? Icons.podcasts_rounded : Icons.auto_stories_rounded, size: 20, color: cs.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(child: Text(name, style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: cs.onSurface))),
            Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
              child: Text(mediaType, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant, fontSize: 10, fontWeight: FontWeight.w600))),
          ]),
          const SizedBox(height: 12),
          Row(children: [
            _mini(cs, tt, '$totalItems', mediaType == 'podcast' ? l.adminLibraryShows : l.adminLibraryBooks),
            if (folders > 0) _mini(cs, tt, '$folders', l.adminLibraryFolders),
            if (totalSize != null) _mini(cs, tt, _fmtB(totalSize.toInt()), l.adminLibrarySize),
            if (totalDur != null) _mini(cs, tt, _fmtD(totalDur.toDouble()), l.adminLibraryDuration),
          ]),
          if (!isDirectCloud || mediaType != 'podcast') ...[
            const SizedBox(height: 12),
            Row(children: [
              Expanded(child: _libAct(cs, tt, Icons.search_rounded, isScanning ? l.adminScanning : (isDirectCloud ? 'Force Rescan' : l.adminScan), isScanning, () => _scanLib(id, name))),
              const SizedBox(width: 8),
              Expanded(child: _libAct(cs, tt, Icons.auto_fix_high_rounded, isMatching ? l.adminMatching : l.adminMatchAll, isMatching, () => _matchLib(id, name))),
            ]),
          ],
          if ((_libraryIssues[id] ?? 0) > 0) ...[
            const SizedBox(height: 8),
            _issuesRow(cs, tt, lib, _libraryIssues[id]!),
          ],
        ])));
  }

  Widget _issuesRow(ColorScheme cs, TextTheme tt, dynamic lib, int count) {
    final l = AppLocalizations.of(context)!;
    return GestureDetector(
      onTap: () async {
        final navigator = _desktopNavigatorKey.currentState ?? Navigator.of(context);
        await navigator.push(MaterialPageRoute(
          builder: (_) => AdminMissingItemsScreen(library: Map<String, dynamic>.from(lib as Map))));
        _loadAll();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.orange.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.orange.withValues(alpha: 0.25)),
        ),
        child: Row(children: [
          Icon(Icons.report_problem_rounded, size: 16, color: Colors.orange.shade700),
          const SizedBox(width: 8),
          Expanded(child: Text(l.adminLibraryIssues(count),
            style: tt.labelMedium?.copyWith(color: cs.onSurface.withValues(alpha: 0.7), fontWeight: FontWeight.w600))),
          Text(l.adminLibraryReview, style: tt.labelSmall?.copyWith(color: Colors.orange.shade700, fontWeight: FontWeight.w700)),
          const SizedBox(width: 2),
          Icon(Icons.chevron_right_rounded, size: 16, color: Colors.orange.shade700),
        ]),
      ),
    );
  }

  Widget _mini(ColorScheme cs, TextTheme tt, String v, String l) => Padding(padding: const EdgeInsets.only(right: 20), child: Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(v, style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w700, color: cs.onSurface, fontSize: 13)),
      Text(l, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.4), fontSize: 10)),
    ]));

  Widget _libAct(ColorScheme cs, TextTheme tt, IconData ic, String l, bool loading, VoidCallback onTap) =>
    GestureDetector(onTap: loading ? null : onTap, child: Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(color: cs.onSurface.withValues(alpha: 0.04), borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.onSurface.withValues(alpha: 0.06))),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        if (loading) SizedBox(width: 14, height: 14, child: AdaptiveSpinner(strokeWidth: 1.5, color: cs.onSurfaceVariant.withValues(alpha: 0.5)))
        else Icon(ic, size: 14, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Text(l, style: tt.labelSmall?.copyWith(color: loading ? cs.onSurface.withValues(alpha: 0.24) : cs.onSurface.withValues(alpha: 0.54), fontWeight: FontWeight.w600, fontSize: 11)),
      ])));

  Widget _sessionCard(ColorScheme cs, TextTheme tt, dynamic session) {
    final l = AppLocalizations.of(context)!;
    final displayTitle = session['displayTitle'] as String? ?? l.unknown;
    final displayAuthor = session['displayAuthor'] as String? ?? '';
    final userName = _userNameForSession(session);
    final currentTime = session['currentTime'] as num? ?? 0;
    final duration = session['duration'] as num? ?? 0;
    final updatedAt = session['updatedAt'] as num? ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    final isActive = (now - updatedAt) < 300000;
    final progress = duration > 0 ? (currentTime / duration).clamp(0.0, 1.0) : 0.0;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Container(padding: const EdgeInsets.all(14), decoration: _cardDeco(cs),
        child: Row(children: [
          Container(width: 8, height: 8, decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: isActive ? const Color(0xFF4CAF50) : cs.onSurface.withValues(alpha: 0.24),
          )),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(displayTitle, style: tt.bodySmall?.copyWith(color: cs.onSurface, fontWeight: FontWeight.w600),
              maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            Text(
              [if (userName.isNotEmpty) userName, if (displayAuthor.isNotEmpty) displayAuthor].join(' · '),
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.5), fontSize: 10),
              maxLines: 1, overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 6),
            ClipRRect(borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(value: progress.toDouble(),
                minHeight: 2, backgroundColor: cs.onSurface.withValues(alpha: 0.06),
                valueColor: AlwaysStoppedAnimation(isActive ? cs.primary : cs.onSurface.withValues(alpha: 0.24)))),
          ])),
          const SizedBox(width: 12),
          Text('${_fmtD(currentTime.toDouble())} / ${_fmtD(duration.toDouble())}',
            style: tt.labelSmall?.copyWith(color: cs.onSurface.withValues(alpha: 0.24), fontSize: 9)),
        ])),
    );
  }

  String _userNameForSession(dynamic session) {
    final userId = session['userId'] as String? ?? '';
    if (userId.isEmpty) return '';
    final user = _users.cast<Map<String, dynamic>?>().firstWhere(
      (u) => u?['id'] == userId, orElse: () => null);
    return user?['username'] as String? ?? '';
  }

  // ─── Actions ────────────────────────────────────────────────

  Future<void> _scanLib(String id, String name, {bool force = true}) async {
    final api = context.read<AuthProvider>().apiService; if (api == null) return;
    setState(() => _scanningLibraries.add(id));
    final ok = await api.scanLibrary(id, force: force);
    if (ok) await _refreshServerTasks();
    if (mounted) {
      final l = AppLocalizations.of(context)!;
      setState(() => _scanningLibraries.remove(id));
      _msg(ok ? l.adminScanStarted(name) : l.adminScanFailed(name),
          icon: ok ? Icons.refresh_rounded : Icons.error_outline_rounded);
    }
  }

  Future<void> _matchLib(String id, String name) async {
    final api = context.read<AuthProvider>().apiService; if (api == null) return;
    final l = AppLocalizations.of(context)!;
    final yes = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text(l.adminMatchAllTitle),
      content: Text(l.adminMatchAllContent(name)),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.cancel)),
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(l.adminMatchAction))],
    ));
    if (yes != true) return;
    setState(() => _matchingLibraries.add(id));
    final ok = await api.matchLibrary(id);
    if (ok) await _refreshServerTasks();
    if (mounted) {
      final l2 = AppLocalizations.of(context)!;
      setState(() => _matchingLibraries.remove(id));
      _msg(ok ? l2.adminMatchingStarted(name) : l2.adminMatchFailed,
          icon: ok ? Icons.manage_search_rounded : Icons.error_outline_rounded);
    }
  }

  Future<void> _createBackup() async {
    final api = context.read<AuthProvider>().apiService; if (api == null) return;
    setState(() => _creatingBackup = true);
    final ok = await api.createBackup();
    if (mounted) {
      final l = AppLocalizations.of(context)!;
      setState(() => _creatingBackup = false);
      _msg(ok ? l.adminBackupCreated : l.adminBackupFailed,
          icon: ok ? Icons.check_circle_outline_rounded : Icons.error_outline_rounded);
      if (ok) _loadAll();
    }
  }

  Future<void> _purgeCache() async {
    final api = context.read<AuthProvider>().apiService; if (api == null) return;
    setState(() => _purgingCache = true);
    final ok = await api.purgeCache();
    if (mounted) {
      final l = AppLocalizations.of(context)!;
      setState(() => _purgingCache = false);
      _msg(ok ? l.adminCachePurged : l.adminPurgeCacheFailed,
          icon: ok ? Icons.cleaning_services_rounded : Icons.error_outline_rounded);
    }
  }

  void _msg(String s, {IconData? icon}) =>
      showOverlayToast(context, s, icon: icon);

  String _fmtB(int b) { if (b < 1024) return '$b B'; if (b < 1048576) return '${(b / 1024).toStringAsFixed(0)} KB';
    if (b < 1073741824) return '${(b / 1048576).toStringAsFixed(1)} MB'; return '${(b / 1073741824).toStringAsFixed(1)} GB'; }
  String _fmtD(double s) { final h = (s / 3600).floor(); if (h > 24) return '${(h / 24).floor()}d ${h % 24}h';
    final m = ((s % 3600) / 60).floor(); return h > 0 ? '${h}h ${m}m' : '${m}m'; }
}

class _AdminConfirmationGateDialog extends StatefulWidget {
  final String title;
  final String message;
  final String expectedText;
  final Future<void> Function() onConfirmed;

  const _AdminConfirmationGateDialog({
    required this.title,
    required this.message,
    required this.expectedText,
    required this.onConfirmed,
  });

  @override
  State<_AdminConfirmationGateDialog> createState() =>
      _AdminConfirmationGateDialogState();
}

class _AdminConfirmationGateDialogState
    extends State<_AdminConfirmationGateDialog> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  bool _isMatching = false;
  bool _isExecuting = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _focusNode = FocusNode();
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _dismiss() {
    _focusNode.unfocus();
    if (mounted && Navigator.of(context, rootNavigator: true).canPop()) {
      Navigator.of(context, rootNavigator: true).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);

    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: cs.error, size: 36),
      title: Text(widget.title,
          style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.message, style: tt.bodyMedium),
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: cs.error.withValues(alpha: 0.3)),
              ),
              child: Text(
                widget.expectedText,
                style: tt.bodyMedium?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.bold,
                  color: cs.error,
                ),
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _controller,
              focusNode: _focusNode,
              autofocus: true,
              enabled: !_isExecuting,
              decoration: InputDecoration(
                hintText: 'Type "${widget.expectedText}"',
                border:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
              onChanged: (val) {
                setState(() {
                  _isMatching = val.trim() == widget.expectedText;
                });
              },
            ),
            if (_isExecuting) ...[
              const SizedBox(height: 16),
              const Center(child: AdaptiveSpinner(strokeWidth: 2)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isExecuting ? null : _dismiss,
          child: Text(l?.cancel ?? 'Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: cs.error,
            foregroundColor: cs.onError,
          ),
          onPressed: (!_isMatching || _isExecuting)
              ? null
              : () async {
                  setState(() => _isExecuting = true);
                  _focusNode.unfocus();
                  try {
                    await widget.onConfirmed();
                    if (mounted &&
                        Navigator.of(context, rootNavigator: true).canPop()) {
                      Navigator.of(context, rootNavigator: true).pop();
                    }
                  } catch (e) {
                    if (mounted) {
                      setState(() => _isExecuting = false);
                      showOverlayToast(context, 'Error: $e',
                          icon: Icons.error_outline_rounded);
                    }
                  }
                },
          child: const Text('Confirm'),
        ),
      ],
    );
  }
}
