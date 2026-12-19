import 'dart:convert';
import '../widgets/expressive.dart';
import 'dart:io';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart'
    show ImageRenderMethodForWeb;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/audio_player_service.dart';
import '../services/audiobookbay_service.dart';
import '../services/download_service.dart';
import '../services/ebook_cache.dart';
import '../services/gdrive_api_service.dart';
import '../services/storage_stats_service.dart';
import '../services/torrent_service.dart';
import '../widgets/ebook_router.dart';
import '../widgets/torrent_preview_sheet.dart';
import '../services/wording.dart';
import '../services/share_link_service.dart';
import '../widgets/absorb_page_header.dart';
import '../widgets/card_buttons.dart' show showErrorToast;
import 'app_shell.dart';
import '../widgets/overlay_toast.dart';
import '../l10n/app_localizations.dart';

enum _DownloadSortMode { recent, titleAsc, titleDesc, sizeDesc, sizeAsc }

class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({
    super.key,
    this.initialTab = 0,
    this.initialTorrentSubTab = 0,
  });

  /// 0 = Books, 1 = Torrents.
  final int initialTab;

  /// 0 = Queued, 1 = Completed, 2 = Wishlist (only used when initialTab == 1).
  final int initialTorrentSubTab;

  @override
  State<DownloadsScreen> createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends State<DownloadsScreen> {
  bool _loading = true;
  List<DownloadInfo> _items = [];
  Map<String, int> _fileSizes = {};
  bool _selecting = false;
  final Set<String> _selected = {};
  bool _mergeLibraries = false;

  /// 0 = Books, 1 = Torrents
  late int _activeTab;

  /// 0 = Queued, 1 = Completed, 2 = Wishlist (inside Torrents tab)
  int _torrentSubTab = 0;

  _DownloadSortMode _sortMode = _DownloadSortMode.recent;
  AppStorageBreakdown? _storageBreakdown;
  int _reclaimableBytes = 0;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.initialTab.clamp(0, 1);
    _torrentSubTab = widget.initialTorrentSubTab.clamp(0, 2);
    _load();
  }

  Future<void> _load() async {
    final items = DownloadService().downloadedItems;
    final sizes = <String, int>{};
    for (final item in items) {
      sizes[item.itemId] = DownloadService().getItemFileSize(item.itemId);
    }
    final merge = await PlayerSettings.getMergeAbsorbingLibraries();
    if (!mounted) return;
    final libProv = context.read<LibraryProvider>();
    final bd = await StorageStatsService.compute(
      activeLibraryId: libProv.selectedLibraryId,
      libraries: libProv.libraries,
    );
    final candidates =
        await StorageStatsService.findCleanupCandidates(libProvider: libProv);
    if (mounted) {
      setState(() {
        _items = items;
        _fileSizes = sizes;
        _mergeLibraries = merge;
        _storageBreakdown = bd;
        _reclaimableBytes =
            candidates.fold<int>(0, (s, c) => s + c.sizeBytes);
        _loading = false;
      });
    }
  }

  void _toggleSelect(String itemId) {
    setState(() {
      if (_selected.contains(itemId)) {
        _selected.remove(itemId);
        if (_selected.isEmpty) _selecting = false;
      } else {
        _selected.add(itemId);
      }
    });
  }

  void _enterSelection(String itemId) {
    setState(() {
      _selecting = true;
      _selected.add(itemId);
    });
  }

  void _exitSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  /// The completed downloads and kept ebooks currently visible, honoring the
  /// same library filter as the list - select-all must never grab hidden
  /// items or a bulk delete would remove downloads the user can't see.
  bool _matchesActiveLibrary(
    DownloadInfo d,
    String activeLibId,
  ) {
    if (d.libraryId == null || d.libraryId == activeLibId) return true;
    // Legacy kept_ebooks entries for Google Drive stored itemId as libraryId;
    // match them if the active library contains that book.
    if (d.libraryId == d.itemId) {
      return GDriveApiService.isBookInCachedLibrary(activeLibId, d.itemId);
    }
    return false;
  }

  List<DownloadInfo> _visibleCompleted() {
    final lib = context.read<LibraryProvider>();
    final activeLibId = lib.selectedLibraryId;
    final shouldFilter = !lib.isOffline &&
        !_mergeLibraries &&
        activeLibId != null &&
        activeLibId != GDriveApiService.allLibrariesId;
    final ds = DownloadService();
    final completed = ds.downloadedItems;
    final downloadedIds = completed.map((d) => d.itemId).toSet();
    final all = [...completed, ...ds.keptEbooks.where((e) => !downloadedIds.contains(e.itemId))];
    if (!shouldFilter) return all;
    return all.where((d) => _matchesActiveLibrary(d, activeLibId)).toList();
  }

  List<TorrentEntry> _visibleTorrents() {
    // The Wishlist sub-tab lists wishlist entries, not torrent entries, so
    // there is nothing torrent-backed to select-all on it.
    if (_torrentSubTab == 2) return const [];
    final all = TorrentService.instance.entries;
    final filtered = (_torrentSubTab == 0)
        ? all
            .where((e) =>
                e.state != TorrentState.completed &&
                e.state != TorrentState.imported)
            .toList()
        : all
            .where((e) =>
                e.state == TorrentState.completed ||
                e.state == TorrentState.imported)
            .toList();
    return _sortTorrents(filtered);
  }

  String _downloadTitle(DownloadInfo d) {
    final meta = d.sessionData != null
        ? (jsonDecode(d.sessionData!) as Map<String, dynamic>?)
        : null;
    final li = meta?['libraryItem'] as Map<String, dynamic>?;
    final m = li?['media'] as Map<String, dynamic>?;
    final md = (m?['metadata'] as Map<String, dynamic>?) ??
        (meta?['mediaMetadata'] as Map<String, dynamic>?);
    return (md?['title'] as String? ?? d.itemId).toLowerCase();
  }

  List<DownloadInfo> _sortDownloads(
    List<DownloadInfo> list, {
    required bool isEbook,
  }) {
    if (_sortMode == _DownloadSortMode.recent) return list;
    final copy = List<DownloadInfo>.from(list);
    int sizeOf(DownloadInfo d) =>
        isEbook ? cachedEbookBytesSync(d.itemId) : (_fileSizes[d.itemId] ?? 0);
    copy.sort((a, b) {
      switch (_sortMode) {
        case _DownloadSortMode.titleAsc:
          return _downloadTitle(a).compareTo(_downloadTitle(b));
        case _DownloadSortMode.titleDesc:
          return _downloadTitle(b).compareTo(_downloadTitle(a));
        case _DownloadSortMode.sizeDesc:
          return sizeOf(b).compareTo(sizeOf(a));
        case _DownloadSortMode.sizeAsc:
          return sizeOf(a).compareTo(sizeOf(b));
        case _DownloadSortMode.recent:
          return 0;
      }
    });
    return copy;
  }

  List<TorrentEntry> _sortTorrents(List<TorrentEntry> list) {
    if (_sortMode == _DownloadSortMode.recent) return list;
    final copy = List<TorrentEntry>.from(list);
    copy.sort((a, b) {
      switch (_sortMode) {
        case _DownloadSortMode.titleAsc:
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        case _DownloadSortMode.titleDesc:
          return b.title.toLowerCase().compareTo(a.title.toLowerCase());
        case _DownloadSortMode.sizeDesc:
          return b.totalWanted.compareTo(a.totalWanted);
        case _DownloadSortMode.sizeAsc:
          return a.totalWanted.compareTo(b.totalWanted);
        case _DownloadSortMode.recent:
          return 0;
      }
    });
    return copy;
  }

  void _toggleSelectAll() {
    final visible = _activeTab == 1
        ? _visibleTorrents().map((e) => e.id).toList()
        : _visibleCompleted().map((d) => d.itemId).toList();
    setState(() {
      final allSelected =
          visible.isNotEmpty && visible.every(_selected.contains);
      _selected.clear();
      if (!allSelected) _selected.addAll(visible);
    });
  }

  Future<void> _pauseSelectedTorrents() async {
    final ts = TorrentService.instance;
    for (final id in _selected.toList()) {
      final e = ts.entries.where((t) => t.id == id).firstOrNull;
      if (e != null &&
          (e.state == TorrentState.downloading ||
              e.state == TorrentState.queued)) {
        await ts.pause(id);
      }
    }
    _exitSelection();
  }

  Future<void> _resumeSelectedTorrents() async {
    final ts = TorrentService.instance;
    for (final id in _selected.toList()) {
      final e = ts.entries.where((t) => t.id == id).firstOrNull;
      if (e != null &&
          (e.state == TorrentState.paused || e.state == TorrentState.error)) {
        await ts.resume(id);
      }
    }
    _exitSelection();
  }

  Future<void> _cancelSelectedTorrents() async {
    if (_selected.isEmpty) return;
    final count = _selected.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded,
            color: Theme.of(context).colorScheme.error),
        title: Text('Cancel $count download${count == 1 ? '' : 's'}?'),
        content: const Text(
          'This will stop the selected downloads and permanently delete all partial and staged files from your device.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Keep')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Cancel & Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ts = TorrentService.instance;
    for (final id in _selected.toList()) {
      await ts.cancel(id, deleteFiles: true);
    }
    _exitSelection();
  }

  Future<void> _clearSelectedTorrents() async {
    if (_selected.isEmpty) return;
    final ts = TorrentService.instance;
    for (final id in _selected.toList()) {
      await ts.removeCompleted(id);
    }
    _exitSelection();
  }

  Future<void> _deleteSelected() async {
    if (_selected.isEmpty) return;

    final l = AppLocalizations.of(context)!;
    final count = _selected.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.delete_outline_rounded),
        title: Text(l.downloadsDeleteCount(count)),
        content: Text(l.downloadsDeleteContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    final ds = DownloadService();
    final downloadedIds = ds.downloadedItems.map((d) => d.itemId).toSet();
    for (final itemId in _selected.toList()) {
      if (downloadedIds.contains(itemId)) {
        await ds.deleteDownload(itemId, byUser: true);
      } else {
        await ds.deleteKeptEbook(itemId);
      }
    }

    _exitSelection();
    await _load();

    if (mounted) {
      showOverlayToast(context, l.downloadsDeletedCount(count),
          icon: Icons.delete_outline_rounded);
    }
  }

  Future<void> _deleteSingle(DownloadInfo info) async {
    final l = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.delete_outline_rounded),
        title: Text(l.downloadsRemoveTitle),
        content: Text(l.downloadsRemoveContent(info.title ?? '')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await DownloadService().deleteDownload(info.itemId, byUser: true);
    await _load();
    if (mounted) {
      showOverlayToast(context, l.downloadsRemovedTitle(info.title ?? ''),
          icon: Icons.delete_outline_rounded);
    }
  }

  Future<void> _openEbook(DownloadInfo info) async {
    final l = AppLocalizations.of(context)!;
    final ebookFile = await cachedEbookFileFor(info.itemId);
    if (!mounted) return;
    if (ebookFile == null) {
      showOverlayToast(context, l.findInEbookNoEbook,
          icon: Icons.menu_book_outlined);
      return;
    }
    await openEbookReader(
      context,
      itemId: info.itemId,
      title: info.title ?? '',
      ebookFile: ebookFile,
    );
  }

  Future<void> _deleteEbook(DownloadInfo info) async {
    final l = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.delete_outline_rounded),
        title: Text(l.downloadsDeleteCount(1)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await DownloadService().deleteKeptEbook(info.itemId);
    await _load();
    if (mounted) {
      showOverlayToast(context, l.downloadsRemovedTitle(info.title ?? ''),
          icon: Icons.delete_outline_rounded);
    }
  }

  /// Plays straight from the download record, so it works offline and from
  /// any library - the one way to reach a downloaded podcast when the app
  /// started offline stuck in a book library.
  Future<void> _play(DownloadInfo info) async {
    final api = context.read<AuthProvider>().apiService;
    if (api == null || info.localPaths.isEmpty) return;
    debugPrint(
        '[Downloads] Play ${info.itemId} from the downloads list (library=${info.libraryId})');
    final isEpisode = info.itemId.length > 36;
    final itemId = isEpisode ? info.itemId.substring(0, 36) : info.itemId;
    final episodeId = isEpisode ? info.itemId.substring(37) : null;
    double duration = 0;
    List<dynamic> chapters = const [];
    final sessionJson = info.sessionData;
    if (sessionJson != null) {
      try {
        final session = jsonDecode(sessionJson) as Map<String, dynamic>;
        duration = (session['duration'] as num?)?.toDouble() ?? 0;
        chapters = session['chapters'] as List<dynamic>? ?? const [];
      } catch (_) {}
    }
    final title = info.title ?? '';
    // Episode downloads store the episode as the title and the show as the
    // author, which is what playItem wants for an episode.
    final error = await AudioPlayerService().playItem(
      api: api,
      itemId: itemId,
      title: title,
      author: info.author ?? '',
      coverUrl: api.getCoverUrl(itemId),
      totalDuration: duration,
      chapters: isEpisode ? const [] : chapters,
      episodeId: episodeId,
      episodeTitle: isEpisode ? title : null,
      libraryId: info.libraryId,
      fromUi: true,
    );
    if (!mounted) return;
    if (error != null) {
      showErrorToast(context, error);
      return;
    }
    context.read<LibraryProvider>().addToAbsorbing(info.itemId);
    Navigator.of(context).popUntil((route) => route.isFirst);
    AppShell.goToAbsorbingGlobal();
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context)!;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: _loading
            ? const Center(child: AdaptiveSpinner())
            : Column(
                children: [
                  // Header
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
                    child: Row(children: [
                      Expanded(
                        child: AbsorbPageHeader(
                          title: l.downloadsTitle,
                          padding: EdgeInsets.zero,
                        ),
                      ),
                      if (_selecting) ...[
                        // Listens to DownloadService/TorrentService so changes
                        // mid-selection don't leave a stale all-selected look.
                        ListenableBuilder(
                          listenable: Listenable.merge(
                              [DownloadService(), TorrentService.instance]),
                          builder: (_, __) {
                            final visibleIds = _activeTab == 1
                                ? _visibleTorrents().map((e) => e.id).toList()
                                : _visibleCompleted()
                                    .map((d) => d.itemId)
                                    .toList();
                            final allSelected = visibleIds.isNotEmpty &&
                                visibleIds.every(_selected.contains);
                            return IconButton(
                              icon: Icon(
                                  allSelected
                                      ? Icons.deselect_rounded
                                      : Icons.select_all_rounded,
                                  color: cs.onSurfaceVariant),
                              tooltip: allSelected ? l.deselectAll : l.selectAll,
                              onPressed: _toggleSelectAll,
                            );
                          },
                        ),
                        IconButton(
                          icon: Icon(Icons.close_rounded,
                              color: cs.onSurfaceVariant),
                          tooltip: l.downloadsCancelSelection,
                          onPressed: _exitSelection,
                        ),
                      ] else ...[
                        // Sorting only applies to the Books tab; torrent
                        // sub-tabs have their own fixed ordering.
                        if (_activeTab == 0)
                          PopupMenuButton<_DownloadSortMode>(
                          icon: Icon(Icons.sort_rounded,
                              color: cs.onSurfaceVariant),
                          tooltip: 'Sort',
                          initialValue: _sortMode,
                          onSelected: (mode) =>
                              setState(() => _sortMode = mode),
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: _DownloadSortMode.recent,
                              child: Text('Recent'),
                            ),
                            PopupMenuItem(
                              value: _DownloadSortMode.titleAsc,
                              child: Text('Name (A–Z)'),
                            ),
                            PopupMenuItem(
                              value: _DownloadSortMode.titleDesc,
                              child: Text('Name (Z–A)'),
                            ),
                            PopupMenuItem(
                              value: _DownloadSortMode.sizeDesc,
                              child: Text('Size (Largest first)'),
                            ),
                            PopupMenuItem(
                              value: _DownloadSortMode.sizeAsc,
                              child: Text('Size (Smallest first)'),
                            ),
                          ],
                        ),
                        if (_activeTab == 1)
                          IconButton(
                            icon: Icon(Icons.tune_rounded,
                                color: cs.onSurfaceVariant),
                            tooltip: 'Torrent settings',
                            onPressed: () =>
                                showTorrentSettingsDialog(context),
                          ),
                        if ((_activeTab == 0 &&
                                (_items.isNotEmpty ||
                                    _visibleCompleted().isNotEmpty)) ||
                            (_activeTab == 1 &&
                                _torrentSubTab != 2 &&
                                _visibleTorrents().isNotEmpty))
                          IconButton(
                            icon: Icon(Icons.checklist_rounded,
                                color: cs.onSurfaceVariant),
                            tooltip: l.downloadsSelect,
                            onPressed: () =>
                                setState(() => _selecting = true),
                          ),
                        IconButton(
                          icon: Icon(Icons.close_rounded,
                              color: cs.onSurfaceVariant),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ],
                    ]),
                  ),

                  // ── Books | Torrents segmented switcher ──
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: SegmentedButton<int>(
                      segments: const [
                        ButtonSegment(
                          value: 0,
                          label: Text('Books'),
                          icon: Icon(Icons.download_rounded, size: 18),
                        ),
                        ButtonSegment(
                          value: 1,
                          label: Text('Torrents'),
                          icon: Icon(Icons.cloud_download_rounded, size: 18),
                        ),
                      ],
                      selected: {_activeTab},
                      onSelectionChanged: (sel) {
                        if (_selecting) _exitSelection();
                        setState(() => _activeTab = sel.first);
                      },
                      showSelectedIcon: false,
                      style: ButtonStyle(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),

                  if (_storageBreakdown != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: cs.outlineVariant.withValues(alpha: 0.4),
                          ),
                        ),
                        child: SegmentedStorageBar(
                          breakdown: _storageBreakdown!,
                          activeLibraryName: context
                              .watch<LibraryProvider>()
                              .selectedLibrary?['name'] as String?,
                          reclaimableBytes: _reclaimableBytes,
                          onFreeUpSpace: () =>
                              StorageStatsService.showFreeUpSpaceDialog(
                            context,
                            libProvider: context.read<LibraryProvider>(),
                            onCleaned: _load,
                          ),
                        ),
                      ),
                    ),

                  // ── Tab content ──
                  Expanded(
                    child: _activeTab == 1
                        ? _TorrentsTab(
                            cs: cs,
                            tt: tt,
                            subTab: _torrentSubTab,
                            onSubTabChanged: (t) {
                              if (_selecting) _exitSelection();
                              setState(() => _torrentSubTab = t);
                            },
                            selecting: _selecting,
                            selected: _selected,
                            onToggleSelect: (id) {
                              setState(() {
                                if (!_selected.add(id)) _selected.remove(id);
                              });
                            },
                            onStartSelect: (id) {
                              setState(() {
                                _selecting = true;
                                _selected.add(id);
                              });
                            },
                          )
                        : _buildBooksTab(cs, tt, l),
                  ),

                  // Bottom batch action bar (Books or Torrents)
                  if (_selecting && _selected.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHigh,
                        border: Border(
                          top: BorderSide(
                            color: cs.outlineVariant.withValues(alpha: 0.3),
                          ),
                        ),
                      ),
                      child: SafeArea(
                        top: false,
                        child: _activeTab == 0
                            ? Row(children: [
                                Text(
                                  l.downloadsSelectedCount(_selected.length),
                                  style: tt.bodyMedium
                                      ?.copyWith(color: cs.onSurface),
                                ),
                                const Spacer(),
                                FilledButton.tonalIcon(
                                  icon: const Icon(
                                      Icons.delete_outline_rounded,
                                      size: 18),
                                  label: Text(l.delete),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: cs.errorContainer,
                                    foregroundColor: cs.onErrorContainer,
                                  ),
                                  onPressed: _deleteSelected,
                                ),
                              ])
                            : Row(children: [
                                Text(
                                  '${_selected.length} selected',
                                  style: tt.bodyMedium
                                      ?.copyWith(color: cs.onSurface),
                                ),
                                const Spacer(),
                                if (_torrentSubTab == 0) ...[
                                  IconButton(
                                    icon: const Icon(Icons.pause_rounded),
                                    tooltip: 'Pause selected',
                                    onPressed: _pauseSelectedTorrents,
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.play_arrow_rounded,
                                        color: cs.primary),
                                    tooltip: 'Resume selected',
                                    onPressed: _resumeSelectedTorrents,
                                  ),
                                  const SizedBox(width: 4),
                                  FilledButton.tonalIcon(
                                    icon: const Icon(Icons.close_rounded,
                                        size: 18),
                                    label: const Text('Cancel'),
                                    style: FilledButton.styleFrom(
                                      backgroundColor: cs.errorContainer,
                                      foregroundColor: cs.onErrorContainer,
                                    ),
                                    onPressed: _cancelSelectedTorrents,
                                  ),
                                ] else if (_torrentSubTab == 1) ...[
                                  FilledButton.tonalIcon(
                                    icon: const Icon(Icons.clear_all_rounded,
                                        size: 18),
                                    label: const Text('Clear'),
                                    onPressed: _clearSelectedTorrents,
                                  ),
                                ],
                              ]),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  Widget _buildBooksTab(
      ColorScheme cs, TextTheme tt, AppLocalizations l) {
    return ListenableBuilder(
      listenable: DownloadService(),
      builder: (ctx, _) {
        final ds = DownloadService();
        final lib = context.watch<LibraryProvider>();
        final activeLibId = lib.selectedLibraryId;
        final shouldFilter = !lib.isOffline &&
            !_mergeLibraries &&
            activeLibId != null &&
            activeLibId != GDriveApiService.allLibrariesId;

        List<DownloadInfo> filterByLibrary(List<DownloadInfo> items) {
          if (!shouldFilter) return items;
          return items
              .where((d) => _matchesActiveLibrary(d, activeLibId))
              .toList();
        }

        final active = filterByLibrary(ds.activeDownloads);
        final queued = filterByLibrary(ds.queuedDownloads);
        final completed = _sortDownloads(
            filterByLibrary(ds.downloadedItems),
            isEbook: false);
        final downloadedIds = completed.map((d) => d.itemId).toSet();
        final ebooks = _sortDownloads(
            filterByLibrary(ds.keptEbooks)
                .where((e) => !downloadedIds.contains(e.itemId))
                .toList(),
            isEbook: true);
        final hasAny = active.isNotEmpty ||
            queued.isNotEmpty ||
            completed.isNotEmpty ||
            ebooks.isNotEmpty;

        if (!hasAny) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.download_done_rounded,
                    size: 48,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
                const SizedBox(height: 12),
                Text(l.downloadsNoDownloads,
                    style: tt.bodyLarge
                        ?.copyWith(color: cs.onSurfaceVariant)),
              ],
            ),
          );
        }

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            // Active downloads
            if (active.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 8),
                child: Text(l.downloadsDownloading,
                    style: tt.labelMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600)),
              ),
              for (final info in active)
                _ActiveDownloadCard(
                  info: info,
                  cs: cs,
                  tt: tt,
                  onCancel: () => ds.cancelDownload(info.itemId),
                  mediaHeaders:
                      context.read<LibraryProvider>().mediaHeaders,
                ),
            ],
            // Queued downloads
            if (queued.isNotEmpty) ...[
              Padding(
                padding:
                    const EdgeInsets.only(left: 4, top: 4, bottom: 8),
                child: Text(l.downloadsQueued,
                    style: tt.labelMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600)),
              ),
              for (final info in queued)
                _ActiveDownloadCard(
                  info: info,
                  cs: cs,
                  tt: tt,
                  isQueued: true,
                  onCancel: () => ds.cancelDownload(info.itemId),
                  mediaHeaders:
                      context.read<LibraryProvider>().mediaHeaders,
                ),
            ],
            // Completed downloads
            if (completed.isNotEmpty) ...[
              if (active.isNotEmpty || queued.isNotEmpty)
                Padding(
                  padding:
                      const EdgeInsets.only(left: 4, top: 4, bottom: 8),
                  child: Text(l.downloadsCompleted,
                      style: tt.labelMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                          fontWeight: FontWeight.w600)),
                ),
              for (final info in completed)
                _DownloadCard(
                  info: info,
                  fileSize: _fileSizes[info.itemId] ?? 0,
                  cs: cs,
                  tt: tt,
                  selecting: _selecting,
                  isSelected: _selected.contains(info.itemId),
                  onToggle: () => _toggleSelect(info.itemId),
                  onPlay: () => _play(info),
                  onLongPress: () => _enterSelection(info.itemId),
                  onDelete: () => _deleteSingle(info),
                  formatBytes: _formatBytes,
                  mediaHeaders:
                      context.read<LibraryProvider>().mediaHeaders,
                ),
            ],
            // Ebooks kept from the reader, no audio on the phone
            if (ebooks.isNotEmpty) ...[
              Padding(
                padding:
                    const EdgeInsets.only(left: 4, top: 4, bottom: 8),
                child: Text(l.downloadsEbooks,
                    style: tt.labelMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600)),
              ),
              for (final info in ebooks)
                _DownloadCard(
                  info: info,
                  fileSize: cachedEbookBytesSync(info.itemId),
                  cs: cs,
                  tt: tt,
                  selecting: _selecting,
                  isSelected: _selected.contains(info.itemId),
                  onToggle: () => _toggleSelect(info.itemId),
                  onPlay: () => _openEbook(info),
                  onLongPress: () => _enterSelection(info.itemId),
                  onDelete: () => _deleteEbook(info),
                  formatBytes: _formatBytes,
                  mediaHeaders:
                      context.read<LibraryProvider>().mediaHeaders,
                  playIcon: Icons.menu_book_rounded,
                  playTooltip: l.readEbook,
                ),
            ],
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Torrents Tab
// ---------------------------------------------------------------------------

/// Action sheet for adding a torrent when tapping the FAB.
Future<void> _showAddTorrentSheet(BuildContext context) async {
  final cs = Theme.of(context).colorScheme;
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (ctx) => Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 20),
              decoration: BoxDecoration(
                color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.link_rounded),
              title: const Text('Paste magnet link'),
              onTap: () async {
                Navigator.pop(ctx);
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                final text = data?.text?.trim() ?? '';
                if (!context.mounted) return;
                if (text.startsWith('magnet:')) {
                  await showTorrentPreviewFromUri(context,
                      magnetOrPath: text);
                } else {
                  // Show dialog to paste manually.
                  final ctrl = TextEditingController(text: text);
                  final uri = await showDialog<String>(
                    context: context,
                    builder: (dctx) => AlertDialog(
                      title: const Text('Enter magnet link'),
                      content: TextField(
                        controller: ctrl,
                        decoration: const InputDecoration(
                            hintText: 'magnet:?xt=…'),
                        autofocus: true,
                      ),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(dctx),
                            child: const Text('Cancel')),
                        FilledButton(
                            onPressed: () =>
                                Navigator.pop(dctx, ctrl.text.trim()),
                            child: const Text('OK')),
                      ],
                    ),
                  );
                  if (uri != null &&
                      uri.isNotEmpty &&
                      context.mounted) {
                    await showTorrentPreviewFromUri(context,
                        magnetOrPath: uri);
                  }
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.folder_open_rounded),
              title: const Text('Open .torrent file'),
              onTap: () async {
                Navigator.pop(ctx);
                final result = await FilePicker.platform.pickFiles(
                  type: FileType.any,
                  allowMultiple: false,
                );
                final path = result?.files.single.path;
                if (path != null && context.mounted) {
                  await showTorrentPreviewFromUri(context,
                      magnetOrPath: path, isFile: true);
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.search_rounded),
              title: const Text('Search Internet'),
              onTap: () async {
                Navigator.pop(ctx);
                if (!context.mounted) return;
                await _showAbbSearchDialog(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.settings_rounded),
              title: const Text('Configure ABB hostname'),
              onTap: () {
                Navigator.pop(ctx);
                _showAbbHostnameDialog(context);
              },
            ),
          ],
        ),
      ),
    ),
  );
}

/// Shared Torrent Settings dialog (used from DownloadsScreen and SettingsScreen).
Future<void> showTorrentSettingsDialog(BuildContext context) async {
  final ts = TorrentService.instance;
  final currentHost = await AudiobookBayService.getCustomHostname() ?? '';
  if (!context.mounted) return;
  final hostCtrl = TextEditingController(text: currentHost);
  bool infiniteSearch = ts.infinitePeerSearch;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        title: const Text('Torrent Settings'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Infinite peer search'),
                subtitle: const Text(
                  'When 0 peers are found for 1 min, keep searching silently without notification and notify again when peers appear. When off, pauses after 1 min.',
                  style: TextStyle(fontSize: 12),
                ),
                value: infiniteSearch,
                onChanged: (v) async {
                  setDialogState(() => infiniteSearch = v);
                  await ts.setInfinitePeerSearch(v);
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: hostCtrl,
                decoration: const InputDecoration(
                  labelText: 'Search source hostname',
                  hintText: 'Optional custom mirror hostname',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
          FilledButton(
            onPressed: () async {
              await AudiobookBayService.setHostname(hostCtrl.text.trim());
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}

Future<void> _showAbbSearchDialog(BuildContext context) async {
  final ctrl = TextEditingController();
  final query = await showDialog<String>(
    context: context,
    builder: (dctx) => AlertDialog(
      title: const Text('Search Internet'),
      content: TextField(
        controller: ctrl,
        decoration: const InputDecoration(hintText: 'Title or author…'),
        autofocus: true,
        onSubmitted: (v) => Navigator.pop(dctx, v.trim()),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(dctx),
            child: const Text('Cancel')),
        FilledButton(
            onPressed: () => Navigator.pop(dctx, ctrl.text.trim()),
            child: const Text('Search')),
      ],
    ),
  );
  if (query == null || query.isEmpty || !context.mounted) return;
  await _showAbbResultsSheet(context, query);
}

Future<void> _showAbbResultsSheet(
    BuildContext context, String query) async {
  final cs = Theme.of(context).colorScheme;
  final tt = Theme.of(context).textTheme;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _AbbResultsSheet(
        query: query, cs: cs, tt: tt),
  );
}

void _showAbbHostnameDialog(BuildContext context) {
  AudiobookBayService.getCustomHostname().then((current) {
    if (!context.mounted) return;
    final ctrl = TextEditingController(text: current ?? '');
    showDialog<void>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Search Source Hostname'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: 'Optional custom mirror hostname',
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () {
                AudiobookBayService.setHostname(ctrl.text.trim());
                Navigator.pop(dctx);
              },
              child: const Text('Save')),
        ],
      ),
    );
  });
}

class _AbbResultsSheet extends StatefulWidget {
  const _AbbResultsSheet(
      {required this.query, required this.cs, required this.tt});

  final String query;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  State<_AbbResultsSheet> createState() => _AbbResultsSheetState();
}

class _AbbResultsSheetState extends State<_AbbResultsSheet> {
  List<AbbSearchResult>? _results;
  String? _error;

  // Pagination: ABB serves results page by page, so "load more" fetches the
  // next page and appends until a page comes back empty.
  int _page = 1;
  bool _hasMore = true;
  bool _loadingMore = false;

  @override
  void initState() {
    super.initState();
    _search();
  }

  Future<void> _search({String? query}) async {
    final q = query ?? widget.query;
    setState(() {
      _page = 1;
      _hasMore = true;
      _loadingMore = false;
    });
    try {
      final svc = AudiobookBayService();
      final res = await svc.search(q);
      if (!mounted) return;
      setState(() {
        _results = res;
        _hasMore = res.isNotEmpty;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _error = AudiobookBayService.friendlyError(e));
      }
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore || _results == null) return;
    setState(() => _loadingMore = true);
    try {
      final svc = AudiobookBayService();
      final res =
          await svc.search(widget.query, page: _page + 1);
      if (!mounted) return;
      setState(() {
        _page = _page + 1;
        _loadingMore = false;
        if (res.isEmpty) {
          _hasMore = false;
        } else {
          _results = [..._results!, ...res];
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loadingMore = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = widget.cs;
    final tt = widget.tt;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.8,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (_, ctrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text(
                'Search: "${widget.query}"',
                style: tt.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            Expanded(
              child: _error != null
                  ? Center(
                      child: Text(_error!,
                          style: tt.bodyMedium
                              ?.copyWith(color: cs.error)))
                  : _results == null
                  ? const Center(child: AdaptiveSpinner())
                  : _results!.isEmpty
                  ? Center(
                      child: Text('No results',
                          style: tt.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant)))
                  : ListView.builder(
                      controller: ctrl,
                      itemCount: _results!.length + (_hasMore ? 1 : 0),
                      itemBuilder: (_, i) {
                        if (i == _results!.length) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                                vertical: 12, horizontal: 20),
                            child: Center(
                              child: _loadingMore
                                  ? const AdaptiveSpinner()
                                  : TextButton.icon(
                                      icon: const Icon(
                                          Icons.expand_more_rounded),
                                      label: const Text(
                                          'Load more results'),
                                      onPressed: _loadMore,
                                    ),
                            ),
                          );
                        }
                        final r = _results![i];
                        return ListTile(
                          leading: r.coverUrl != null
                              ? ClipRRect(
                                  borderRadius:
                                      BorderRadius.circular(6),
                                  child: SizedBox(
                                    width: 48,
                                    height: 48,
                                    child: CachedNetworkImage(
                                      imageRenderMethodForWeb:
                                          ImageRenderMethodForWeb
                                              .HttpGet,
                                      imageUrl: r.coverUrl!,
                                      fit: BoxFit.cover,
                                      errorWidget: (_, __, ___) =>
                                          const Icon(Icons
                                              .headphones_rounded),
                                    ),
                                  ),
                                )
                              : const Icon(Icons.headphones_rounded),
                          title: Text(r.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            [
                              if (r.postDate != 'N/A') r.postDate,
                              if (r.language != 'N/A') r.language,
                              if (r.format != 'N/A') r.format,
                              if (r.bitrate != 'N/A') r.bitrate,
                              if (r.uploader != null) 'by ${r.uploader}',
                            ].join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: ListenableBuilder(
                            listenable: TorrentService.instance,
                            builder: (_, __) {
                              final ts = TorrentService.instance;
                              final wished = ts.isWishlisted(
                                detailsLink: r.link,
                              );
                              return IconButton(
                                icon: Icon(
                                  wished
                                      ? Icons.favorite_rounded
                                      : Icons.favorite_border_rounded,
                                  color: wished
                                      ? cs.error
                                      : cs.onSurfaceVariant,
                                  size: 20,
                                ),
                                tooltip: wished
                                    ? 'Remove from wishlist'
                                    : 'Add to wishlist',
                                onPressed: () {
                                  ts.toggleWishlist(
                                    TorrentWishlistItem(
                                      id: r.link,
                                      title: r.title,
                                      coverUrl: r.coverUrl,
                                      detailsLink: r.link,
                                      sizeLabel: r.fileSize,
                                      addedAt: DateTime.now(),
                                    ),
                                  );
                                },
                              );
                            },
                          ),
                          onTap: () async {
                            if (!mounted) return;
                            await showTorrentPreviewFromAbb(
                              context,
                              r,
                              onSearchQuery: (q) {
                                if (!mounted) return;
                                setState(() {
                                  _results = null;
                                  _error = null;
                                });
                                _search(query: q);
                              },
                            );
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TorrentsTab extends StatelessWidget {
  const _TorrentsTab({
    required this.cs,
    required this.tt,
    required this.subTab,
    required this.onSubTabChanged,
    required this.selecting,
    required this.selected,
    required this.onToggleSelect,
    required this.onStartSelect,
  });

  final ColorScheme cs;
  final TextTheme tt;
  final int subTab;
  final ValueChanged<int> onSubTabChanged;
  final bool selecting;
  final Set<String> selected;
  final ValueChanged<String> onToggleSelect;
  final ValueChanged<String> onStartSelect;

  static String _speed(int bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec < 1024) return '$bytesPerSec B/s';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  /// Confirms before wiping every wishlist entry.  The wishlist is only ever
  /// cleared through this explicit user action.
  static Future<void> _confirmClearWishlist(
      BuildContext context, TorrentService ts) async {
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.favorite_rounded, color: cs.error),
        title: const Text('Clear wishlist?'),
        content: const Text(
          'This removes every saved wishlist entry. Books already in Local Books or in your download history are not affected.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Keep')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear')),
        ],
      ),
    );
    if (confirmed == true) await ts.clearWishlist();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        ListenableBuilder(
          listenable: TorrentService.instance,
          builder: (ctx, _) {
            final ts = TorrentService.instance;
            final all = ts.entries;
            final queued = all
                .where((e) =>
                    e.state != TorrentState.completed &&
                    e.state != TorrentState.imported)
                .toList();
            final completed = all
                .where((e) =>
                    e.state == TorrentState.completed ||
                    e.state == TorrentState.imported)
                .toList();
            final wishlist = ts.wishlist;
            final entries = subTab == 0 ? queued : completed;

            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: SegmentedButton<int>(
                    segments: [
                      ButtonSegment(
                        value: 0,
                        label: Text('Queued (${queued.length})'),
                      ),
                      ButtonSegment(
                        value: 1,
                        label: Text('Completed (${completed.length})'),
                      ),
                      ButtonSegment(
                        value: 2,
                        label: Text('Wishlist (${wishlist.length})'),
                      ),
                    ],
                    selected: {subTab},
                    onSelectionChanged: (s) => onSubTabChanged(s.first),
                    showSelectedIcon: false,
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ),

                // Wishlist header: manual clear only; download lifecycle
                // flows never remove wishlist entries on their own.
                if (subTab == 2 && wishlist.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Row(
                      children: [
                        const Spacer(),
                        TextButton.icon(
                          icon: const Icon(Icons.clear_all_rounded, size: 18),
                          label: const Text('Clear'),
                          onPressed: () =>
                              _confirmClearWishlist(context, ts),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: subTab == 2
                      ? (wishlist.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.favorite_rounded,
                                    size: 48,
                                    color: cs.onSurfaceVariant
                                        .withValues(alpha: 0.4),
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    'Your wishlist is empty',
                                    style: tt.bodyLarge
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'Tap the heart on a search result to save it for later',
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            )
                          : ListView.builder(
                              padding: EdgeInsets.fromLTRB(
                                  16, 0, 16, selecting ? 20 : 96),
                              itemCount: wishlist.length,
                              itemBuilder: (_, i) => _WishlistCard(
                                item: wishlist[i],
                                cs: cs,
                                tt: tt,
                              ),
                            ))
                      : entries.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                subTab == 0
                                    ? Icons.cloud_download_rounded
                                    : Icons.task_alt_rounded,
                                size: 48,
                                color:
                                    cs.onSurfaceVariant.withValues(alpha: 0.4),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                subTab == 0
                                    ? 'No queued or active torrents'
                                    : 'No completed torrents',
                                style: tt.bodyLarge
                                    ?.copyWith(color: cs.onSurfaceVariant),
                              ),
                              if (subTab == 0) ...[
                                const SizedBox(height: 8),
                                Text(
                                  'Tap + to add a magnet link or .torrent file',
                                  style: tt.bodySmall
                                      ?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              ],
                            ],
                          ),
                        )
                      : ListView.builder(
                          padding: EdgeInsets.fromLTRB(
                              16, 0, 16, selecting ? 20 : 96),
                          itemCount: entries.length,
                          itemBuilder: (_, i) {
                            final e = entries[i];
                            return _TorrentCard(
                              entry: e,
                              cs: cs,
                              tt: tt,
                              speedLabel: _speed,
                              selecting: selecting,
                              selected: selected.contains(e.id),
                              onToggleSelect: () => onToggleSelect(e.id),
                              onLongPress: () => onStartSelect(e.id),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),

        // ── FAB (hidden during selection mode) ──
        if (!selecting)
          Positioned(
            right: 20,
            bottom: 20,
            child: FloatingActionButton.extended(
              heroTag: 'torrent_fab',
              icon: const Icon(Icons.add_rounded),
              label: const Text('Add'),
              onPressed: () => _showAddTorrentSheet(context),
            ),
          ),
      ],
    );
  }
}

/// One saved wishlist entry: cover/title/size/date, a remove action, and a
/// status button computed live from TorrentService state plus a cached
/// Local Books existence check.
class _WishlistCard extends StatefulWidget {
  const _WishlistCard({
    required this.item,
    required this.cs,
    required this.tt,
  });

  final TorrentWishlistItem item;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  State<_WishlistCard> createState() => _WishlistCardState();
}

class _WishlistCardState extends State<_WishlistCard> {
  /// Memoized so progress notifications rebuilding the list don't re-run the
  /// Local Books scan on every frame.
  Future<bool>? _inLocalLibrary;

  @override
  void initState() {
    super.initState();
    _inLocalLibrary = TorrentService.instance.isAlreadyInLocalLibrary(
      widget.item.title,
      magnetOrPath: widget.item.magnetUri,
    );
  }

  @override
  void didUpdateWidget(covariant _WishlistCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.title != widget.item.title ||
        oldWidget.item.magnetUri != widget.item.magnetUri) {
      _inLocalLibrary = TorrentService.instance.isAlreadyInLocalLibrary(
        widget.item.title,
        magnetOrPath: widget.item.magnetUri,
      );
    }
  }

  static String _formatDate(DateTime d) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  void _startDownload(BuildContext context) {
    final item = widget.item;
    final detailsLink = item.detailsLink?.trim();
    if (detailsLink != null && detailsLink.isNotEmpty) {
      showTorrentPreviewFromAbb(
        context,
        AbbSearchResult(
          title: item.title,
          link: detailsLink,
          coverUrl: item.coverUrl,
          language: 'N/A',
          postDate: 'N/A',
          format: 'N/A',
          bitrate: 'N/A',
          fileSize: item.sizeLabel ?? 'N/A',
        ),
      );
      return;
    }
    final magnet = item.magnetUri?.trim();
    if (magnet != null && magnet.isNotEmpty) {
      showTorrentPreviewFromUri(
        context,
        magnetOrPath: magnet,
        title: item.title,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final cs = widget.cs;
    final tt = widget.tt;
    final ts = TorrentService.instance;

    // Live status: the parent list rebuilds on every TorrentService notify,
    // so this re-reads current entry state on each build.
    final existing = ts.findExisting(
      item.magnetUri ?? item.detailsLink ?? '',
      infoHash: item.infoHash,
    );

    String label;
    VoidCallback? onPressed;
    IconData icon;
    if (existing != null) {
      switch (existing.state) {
        case TorrentState.queued:
        case TorrentState.downloading:
          label = existing.state == TorrentState.queued
              ? 'Queued'
              : 'Downloading';
          icon = Icons.downloading_rounded;
          onPressed = null;
          break;
        case TorrentState.completed:
        case TorrentState.imported:
          label = 'Completed';
          icon = Icons.task_alt_rounded;
          onPressed = null;
          break;
        case TorrentState.paused:
        case TorrentState.error:
          label = 'Resume';
          icon = Icons.play_arrow_rounded;
          onPressed = () => ts.resume(existing.id);
          break;
      }
    } else {
      label = 'Download';
      icon = Icons.download_rounded;
      onPressed = (item.detailsLink == null && item.magnetUri == null)
          ? null
          : () => _startDownload(context);
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        elevation: 0,
        color: cs.surfaceContainerHigh,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (item.coverUrl != null) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: SizedBox(
                        width: 56,
                        height: 56,
                        child: CachedNetworkImage(
                          imageRenderMethodForWeb:
                              ImageRenderMethodForWeb.HttpGet,
                          imageUrl: item.coverUrl!,
                          fit: BoxFit.cover,
                          errorWidget: (_, __, ___) =>
                              const Icon(Icons.headphones_rounded),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title,
                          style: tt.titleSmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (item.author != null &&
                            item.author!.trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            item.author!,
                            style: tt.bodySmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        const SizedBox(height: 4),
                        Text(
                          [
                            if (item.sizeLabel != null &&
                                item.sizeLabel!.trim().isNotEmpty)
                              item.sizeLabel!,
                            'Saved ${_formatDate(item.addedAt)}',
                          ].join(' · '),
                          style: tt.labelSmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.share_rounded,
                        color: cs.onSurfaceVariant, size: 20),
                    tooltip: 'Share',
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      if (context.read<LibraryProvider>().isOffline) {
                        await ShareLinkService.showShareErrorDialog(
                          context,
                          message: ShareLinkService.offlineMessage,
                        );
                        return;
                      }
                      final ok = await ShareLinkService.shareWishlistItem(item);
                      if (!ok && context.mounted) {
                        await ShareLinkService.showShareErrorDialog(context);
                      }
                    },
                  ),
                  IconButton(
                    icon: Icon(Icons.favorite_rounded,
                        color: cs.error, size: 20),
                    tooltip: 'Remove from wishlist',
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('Remove from Wishlist?'),
                          content: Text(
                              'Remove "${item.title}" from your wishlist?'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('Cancel'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: const Text('Remove'),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) ts.removeWishlist(item.id);
                    },
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: FutureBuilder<bool>(
                      future: _inLocalLibrary,
                      builder: (_, snap) {
                        var text = label;
                        var action = onPressed;
                        var actionIcon = icon;
                        if (snap.data == true) {
                          text = 'Already in Local Books';
                          actionIcon = Icons.collections_bookmark_rounded;
                          action = null;
                        }
                        return Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.tonalIcon(
                            icon: Icon(actionIcon, size: 18),
                            label: Text(text),
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: action,
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TorrentCard extends StatelessWidget {
  const _TorrentCard({
    required this.entry,
    required this.cs,
    required this.tt,
    required this.speedLabel,
    required this.selecting,
    required this.selected,
    required this.onToggleSelect,
    required this.onLongPress,
  });

  final TorrentEntry entry;
  final ColorScheme cs;
  final TextTheme tt;
  final String Function(int) speedLabel;
  final bool selecting;
  final bool selected;
  final VoidCallback onToggleSelect;
  final VoidCallback onLongPress;

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Color _stateColor() {
    return switch (entry.state) {
      TorrentState.downloading => cs.primary,
      TorrentState.completed => Colors.green,
      TorrentState.imported => Colors.green,
      TorrentState.error => cs.error,
      TorrentState.paused => cs.onSurfaceVariant,
      TorrentState.queued => cs.tertiary,
    };
  }

  String _stateLabel() {
    return switch (entry.state) {
      TorrentState.downloading => 'Downloading',
      TorrentState.completed => 'Completed',
      TorrentState.imported => 'Imported',
      TorrentState.error => 'Error',
      TorrentState.paused => 'Paused',
      TorrentState.queued => 'Queued',
    };
  }

  @override
  Widget build(BuildContext context) {
    final ts = TorrentService.instance;
    final isActive = entry.state == TorrentState.downloading ||
        entry.state == TorrentState.queued;
    final isPaused = entry.state == TorrentState.paused;
    final isDone = entry.state == TorrentState.completed ||
        entry.state == TorrentState.imported;
    final pct = (entry.progress * 100).round();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        elevation: 0,
        color: selected
            ? cs.primaryContainer.withValues(alpha: 0.45)
            : cs.surfaceContainerHigh,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: selecting ? onToggleSelect : null,
          onLongPress: selecting ? null : onLongPress,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Title + state chip (plus checkbox in selection mode)
                Row(
                  children: [
                    if (selecting) ...[
                      Checkbox(
                        value: selected,
                        onChanged: (_) => onToggleSelect(),
                        visualDensity: VisualDensity.compact,
                      ),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                    child: Text(
                      entry.title,
                      style: tt.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w600),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: _stateColor().withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      _stateLabel(),
                      style: tt.labelSmall?.copyWith(
                          color: _stateColor(),
                          fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 8),

              // Progress bar
              if (!isDone) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: entry.state == TorrentState.queued
                        ? null
                        : entry.progress,
                    minHeight: 6,
                    backgroundColor: cs.surfaceContainerHighest,
                    valueColor: AlwaysStoppedAnimation(_stateColor()),
                  ),
                ),
                const SizedBox(height: 6),
              ],

              // Stats row
              Row(
                children: [
                  if (!isDone && entry.state != TorrentState.queued) ...[
                    Text('$pct%',
                        style: tt.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w600)),
                    const SizedBox(width: 8),
                    if (entry.totalWanted > 0)
                      Text(
                        '${_formatBytes(entry.totalDone)} / '
                        '${_formatBytes(entry.totalWanted)}',
                        style: tt.labelSmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                  ] else if (isDone && entry.totalWanted > 0)
                    Text(
                      _formatBytes(entry.totalWanted),
                      style: tt.labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  const Spacer(),
                  if (entry.state == TorrentState.downloading) ...[
                    if (entry.downloadRate > 0) ...[
                      Icon(Icons.arrow_downward_rounded,
                          size: 12, color: cs.primary),
                      Text(speedLabel(entry.downloadRate),
                          style: tt.labelSmall
                              ?.copyWith(color: cs.primary)),
                      const SizedBox(width: 8),
                    ],
                    Icon(Icons.person_rounded,
                        size: 12, color: cs.onSurfaceVariant),
                    Text(
                      '${entry.numSeeds}S / ${entry.numPeers}P',
                      style: tt.labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                  if (entry.error != null) ...[
                    Icon(Icons.error_outline_rounded,
                        size: 14, color: cs.error),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        entry.error!,
                        style: tt.labelSmall
                            ?.copyWith(color: cs.error),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ],
              ),

              // Action buttons (hidden in selection mode)
              if (!selecting) ...[
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (isActive)
                      IconButton(
                        icon: Icon(Icons.pause_rounded,
                            color: cs.onSurfaceVariant, size: 20),
                        tooltip: 'Pause',
                        onPressed: () => ts.pause(entry.id),
                        visualDensity: VisualDensity.compact,
                      ),
                    if (isPaused || entry.state == TorrentState.error)
                      IconButton(
                        icon: Icon(Icons.play_arrow_rounded,
                            color: cs.primary, size: 20),
                        tooltip: 'Resume',
                        onPressed: () => ts.resume(entry.id),
                        visualDensity: VisualDensity.compact,
                      ),
                    if (!isDone)
                      IconButton(
                        icon: Icon(Icons.close_rounded,
                            color: cs.error, size: 20),
                        tooltip: 'Cancel download',
                        onPressed: () => _confirmCancel(context, ts),
                        visualDensity: VisualDensity.compact,
                      ),
                    if (isDone)
                      Tooltip(
                        message:
                            'Clear from list (keeps book in Local Books)',
                        child: TextButton.icon(
                          icon: Icon(Icons.clear_all_rounded,
                              color: cs.onSurfaceVariant, size: 18),
                          label: Text(
                            'Clear',
                            style: tt.labelMedium
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                          onPressed: () => ts.removeCompleted(entry.id),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding:
                                const EdgeInsets.symmetric(horizontal: 10),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        ),
      ),
    );
  }

  Future<void> _confirmCancel(
      BuildContext context, TorrentService ts) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded, color: cs.error),
        title: const Text('Cancel download?'),
        content: Text(
          'Cancel "${entry.title}"? All partial and staged files will be permanently deleted from your device.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Keep')),
          FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: cs.error,
                foregroundColor: cs.onError,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Cancel & Delete')),
        ],
      ),
    );
    if (confirmed == true) await ts.cancel(entry.id, deleteFiles: true);
  }
}

class _DownloadCard extends StatelessWidget {
  final DownloadInfo info;
  final int fileSize;
  final ColorScheme cs;
  final TextTheme tt;
  final bool selecting;
  final bool isSelected;
  final VoidCallback onToggle;
  final VoidCallback onPlay;
  final VoidCallback onLongPress;
  final VoidCallback onDelete;
  final String Function(int) formatBytes;
  final Map<String, String> mediaHeaders;
  final IconData playIcon;
  final String? playTooltip;

  const _DownloadCard({
    required this.info,
    required this.fileSize,
    required this.cs,
    required this.tt,
    required this.selecting,
    required this.isSelected,
    required this.onToggle,
    required this.onPlay,
    required this.onLongPress,
    required this.onDelete,
    required this.formatBytes,
    required this.mediaHeaders,
    this.playIcon = Icons.play_circle_outline_rounded,
    this.playTooltip,
  });

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: selecting ? onToggle : onPlay,
        onLongPress: !selecting ? onLongPress : null,
        child: Card(
          elevation: 0,
          color: cs.surfaceContainerHigh,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                if (selecting)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: Icon(
                      isSelected
                          ? Icons.check_circle_rounded
                          : Icons.circle_outlined,
                      size: 22,
                      color: isSelected
                          ? cs.primary
                          : cs.onSurfaceVariant.withValues(alpha: 0.5),
                    ),
                  ),
                // Cover art
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: _buildCover(),
                  ),
                ),
                const SizedBox(width: 12),
                // Title, author, size
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info.title ?? l.unknown,
                        style: tt.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (info.author != null && info.author!.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            info.author!,
                            style: tt.bodySmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      if (fileSize > 0)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            formatBytes(fileSize),
                            style: tt.labelSmall?.copyWith(
                              color:
                                  cs.onSurfaceVariant.withValues(alpha: 0.7),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (!selecting)
                  IconButton(
                    icon: Icon(playIcon, color: cs.primary, size: 26),
                    tooltip: playTooltip ?? Wording.of(context).absorb,
                    onPressed: onPlay,
                  ),
                if (!selecting)
                  IconButton(
                    icon: Icon(Icons.delete_outline_rounded,
                        color: cs.error, size: 22),
                    tooltip: l.delete,
                    onPressed: onDelete,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCover() {
    // Try local cover first (offline-safe)
    if (info.localCoverPath != null && info.localCoverPath!.isNotEmpty) {
      final file = File(info.localCoverPath!);
      if (file.existsSync()) {
        return Image.file(file,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _coverPlaceholder());
      }
    }

    // Try coverUrl via CachedNetworkImage
    if (info.coverUrl != null && info.coverUrl!.isNotEmpty) {
      if (info.coverUrl!.startsWith('/')) {
        final file = File(info.coverUrl!);
        if (file.existsSync()) {
          return Image.file(file,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => _coverPlaceholder());
        }
        return _coverPlaceholder();
      }
      return CachedNetworkImage(imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet, 
        imageUrl: info.coverUrl!,
        fit: BoxFit.cover,
        httpHeaders: mediaHeaders,
        placeholder: (_, __) => _coverPlaceholder(),
        errorWidget: (_, __, ___) => _coverPlaceholder(),
      );
    }

    return _coverPlaceholder();
  }

  Widget _coverPlaceholder() {
    return Container(
      color: cs.surfaceContainerHighest,
      child: Center(
        child: Icon(Icons.headphones_rounded,
            size: 24, color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
      ),
    );
  }
}

class _ActiveDownloadCard extends StatelessWidget {
  final DownloadInfo info;
  final ColorScheme cs;
  final TextTheme tt;
  final bool isQueued;
  final VoidCallback onCancel;
  final Map<String, String> mediaHeaders;

  const _ActiveDownloadCard({
    required this.info,
    required this.cs,
    required this.tt,
    this.isQueued = false,
    required this.onCancel,
    required this.mediaHeaders,
  });

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final progress = info.progress;
    final pct = (progress * 100).round();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        elevation: 0,
        color: cs.surfaceContainerHigh,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              // Cover art
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: _buildCover(),
                ),
              ),
              const SizedBox(width: 12),
              // Title, status, progress
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.title ?? l.unknown,
                      style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    if (isQueued)
                      Text(l.downloadsWaiting,
                          style: tt.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant))
                    else ...[
                      Row(
                        children: [
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: progress,
                                minHeight: 6,
                                backgroundColor: cs.surfaceContainerHighest,
                                valueColor: AlwaysStoppedAnimation(cs.primary),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text('$pct%',
                              style: tt.labelSmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                  fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: Icon(Icons.close_rounded,
                    color: cs.onSurfaceVariant, size: 20),
                tooltip: l.cancel,
                onPressed: onCancel,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCover() {
    if (info.coverUrl != null && info.coverUrl!.isNotEmpty) {
      if (info.coverUrl!.startsWith('/')) {
        final file = File(info.coverUrl!);
        if (file.existsSync()) {
          return Image.file(file,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => _coverPlaceholder());
        }
        return _coverPlaceholder();
      }
      return CachedNetworkImage(imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet, 
        imageUrl: info.coverUrl!,
        fit: BoxFit.cover,
        httpHeaders: mediaHeaders,
        placeholder: (_, __) => _coverPlaceholder(),
        errorWidget: (_, __, ___) => _coverPlaceholder(),
      );
    }
    return _coverPlaceholder();
  }

  Widget _coverPlaceholder() {
    return Container(
      color: cs.surfaceContainerHighest,
      child: Center(
        child: Icon(Icons.headphones_rounded,
            size: 24, color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
      ),
    );
  }
}
