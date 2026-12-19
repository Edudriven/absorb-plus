import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../providers/library_provider.dart';
import 'download_service.dart';
import 'gdrive_api_service.dart';
import 'local_library_service.dart';

/// Breakdown of storage used by Absorb+ across downloads, torrents, local files,
/// caches, and overall device storage.
class AppStorageBreakdown {
  final int totalDownloadsBytes;
  final int activeLibraryDownloadsBytes;
  final int torrentsBytes;
  final int localFilesBytes;
  final int cacheBytes;
  final int deviceTotalBytes;
  final int deviceAvailableBytes;
  final List<({String libraryId, String name, int bytes})> perLibraryDownloads;

  const AppStorageBreakdown({
    required this.totalDownloadsBytes,
    required this.activeLibraryDownloadsBytes,
    required this.torrentsBytes,
    required this.localFilesBytes,
    required this.cacheBytes,
    this.deviceTotalBytes = 0,
    this.deviceAvailableBytes = 0,
    required this.perLibraryDownloads,
  });

  int get otherLibrariesDownloadsBytes =>
      (totalDownloadsBytes - activeLibraryDownloadsBytes)
          .clamp(0, totalDownloadsBytes);

  int get totalBytes =>
      totalDownloadsBytes + torrentsBytes + localFilesBytes + cacheBytes;

  int get otherDeviceUsedBytes {
    if (deviceTotalBytes <= 0) return 0;
    return (deviceTotalBytes - deviceAvailableBytes - totalBytes)
        .clamp(0, deviceTotalBytes);
  }
}

/// An eligible book/audiobook for the dynamic "Free up space" cleanup dialog.
class CleanupCandidate {
  final String id;
  final String title;
  final String origin;
  final String reason;
  final int sizeBytes;
  final bool isLocalOrTorrent;
  final bool isKeptEbook;

  const CleanupCandidate({
    required this.id,
    required this.title,
    required this.origin,
    required this.reason,
    required this.sizeBytes,
    required this.isLocalOrTorrent,
    required this.isKeptEbook,
  });
}

class StorageStatsService {
  static Future<int> _dirSize(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  static String _resolveLibraryName(
    String libId,
    List<dynamic> libraries,
  ) {
    if (libId == 'local_lib_device') return 'Local Books';
    for (final lib in libraries) {
      if (lib is Map && lib['id'] == libId) {
        final name = lib['name'] as String?;
        if (name != null && name.isNotEmpty) return name;
      }
    }
    if (libId.startsWith('gdrive_lib_')) return 'Google Drive';
    return 'Library';
  }

  static Future<AppStorageBreakdown> compute({
    String? activeLibraryId,
    List<dynamic> libraries = const [],
  }) async {
    final ds = DownloadService();
    final seenIds = <String>{};
    final byLib = <String, int>{};
    var totalDownloads = 0;

    for (final item in ds.downloadedItems) {
      seenIds.add(item.itemId);
      final sz = ds.getItemFileSize(item.itemId);
      totalDownloads += sz;
      final libId = item.libraryId ?? 'unknown';
      byLib[libId] = (byLib[libId] ?? 0) + sz;
    }

    final appSupport = await getApplicationSupportDirectory();
    final ebookCacheDir = Directory('${appSupport.path}/ebook_cache');
    for (final ebook in ds.keptEbooks) {
      if (seenIds.contains(ebook.itemId)) continue;
      seenIds.add(ebook.itemId);
      var sz = ds.getItemFileSize(ebook.itemId);
      if (sz == 0 && await ebookCacheDir.exists()) {
        for (final ext in const ['epub', 'pdf', 'kepub']) {
          final f = File('${ebookCacheDir.path}/${ebook.itemId}.$ext');
          if (await f.exists()) {
            try {
              sz += await f.length();
            } catch (_) {}
          }
        }
      }
      totalDownloads += sz;
      var libId = ebook.libraryId ?? 'unknown';
      if (libId == ebook.itemId &&
          activeLibraryId != null &&
          GDriveApiService.isBookInCachedLibrary(activeLibraryId, ebook.itemId)) {
        libId = activeLibraryId;
      }
      byLib[libId] = (byLib[libId] ?? 0) + sz;
    }

    final activeLibBytes = (activeLibraryId != null &&
            activeLibraryId != GDriveApiService.allLibrariesId)
        ? (byLib[activeLibraryId] ?? 0)
        : totalDownloads;

    final perLib = byLib.entries
        .where((e) => e.value > 0)
        .map((e) => (
              libraryId: e.key,
              name: _resolveLibraryName(e.key, libraries),
              bytes: e.value,
            ))
        .toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));

    final torrentsBytes =
        await _dirSize(Directory('${appSupport.path}/local_books')) +
            await _dirSize(Directory('${appSupport.path}/torrent_staging'));

    final localFilesBytes =
        await _dirSize(Directory('${appSupport.path}/local_imports')) +
            await _dirSize(Directory('${appSupport.path}/local_covers'));

    final tempDir = await getTemporaryDirectory();
    final cacheBytes = await _dirSize(tempDir);

    final devStorage = await DownloadService.getDeviceStorage();
    final devTotal = devStorage?['totalBytes'] ?? 0;
    final devFree = devStorage?['availableBytes'] ?? 0;

    return AppStorageBreakdown(
      totalDownloadsBytes: totalDownloads,
      activeLibraryDownloadsBytes: activeLibBytes,
      torrentsBytes: torrentsBytes,
      localFilesBytes: localFilesBytes,
      cacheBytes: cacheBytes,
      deviceTotalBytes: devTotal,
      deviceAvailableBytes: devFree,
      perLibraryDownloads: perLib,
    );
  }

  static String _titleFromSessionData(String? sessionData, String fallback) {
    if (sessionData == null || sessionData.isEmpty) return fallback;
    try {
      final map = jsonDecode(sessionData) as Map<String, dynamic>;
      final li = map['libraryItem'] as Map<String, dynamic>?;
      final m = li?['media'] as Map<String, dynamic>?;
      final md = (m?['metadata'] as Map<String, dynamic>?) ??
          (map['mediaMetadata'] as Map<String, dynamic>?);
      return (md?['title'] as String?) ?? fallback;
    } catch (_) {
      return fallback;
    }
  }

  static bool _isProgressFinished(Map<String, dynamic>? prog) {
    if (prog == null) return false;
    if (prog['isFinished'] == true) return true;
    final p = (prog['progress'] as num?)?.toDouble() ?? 0.0;
    final ep = (prog['ebookProgress'] as num?)?.toDouble() ?? 0.0;
    return p >= 0.99 || ep >= 0.99;
  }

  /// Finds all books/audiobooks eligible for cleanup:
  /// - Cloud / ABS / BookOrbit downloads older than 30 days on disk
  /// - Any fully absorbed (finished) book regardless of origin (Cloud, ABS, Local, Torrent)
  static Future<List<CleanupCandidate>> findCleanupCandidates({
    LibraryProvider? libProvider,
  }) async {
    final ds = DownloadService();
    final now = DateTime.now();
    final appSupport = await getApplicationSupportDirectory();
    final ebookCacheDir = Directory('${appSupport.path}/ebook_cache');
    final candidates = <String, CleanupCandidate>{};

    Future<bool> isFinished(String id) async {
      if (_isProgressFinished(libProvider?.getProgressData(id))) return true;
      final localProg = await LocalLibraryService.instance.getLocalProgress(id);
      return _isProgressFinished(localProg);
    }

    // 1. Downloaded items (Cloud / ABS / BookOrbit).
    for (final item in ds.downloadedItems) {
      final paths = ds.getLocalPaths(item.itemId) ?? const <String>[];
      DateTime? oldestMtime;
      for (final p in paths) {
        try {
          final st = await File(p).stat();
          if (st.type != FileSystemEntityType.notFound) {
            if (oldestMtime == null || st.modified.isBefore(oldestMtime)) {
              oldestMtime = st.modified;
            }
          }
        } catch (_) {}
      }
      final ageDays = oldestMtime != null ? now.difference(oldestMtime).inDays : 0;
      final isOld = ageDays >= 30;
      final finished = await isFinished(item.itemId);
      if (!isOld && !finished) continue;

      final sz = ds.getItemFileSize(item.itemId);
      if (sz <= 0) continue;
      final reason = [
        if (finished) 'Finished',
        if (isOld) '${ageDays}d old',
      ].join(' · ');

      candidates[item.itemId] = CleanupCandidate(
        id: item.itemId,
        title: _titleFromSessionData(item.sessionData, item.itemId),
        origin: LocalLibraryService.isLocalItem(item.itemId)
            ? 'Local'
            : 'Cloud / Server',
        reason: reason,
        sizeBytes: sz,
        isLocalOrTorrent: false,
        isKeptEbook: false,
      );
    }

    // 2. Kept ebooks (Cloud / ABS / BookOrbit / Local).
    for (final ebook in ds.keptEbooks) {
      if (candidates.containsKey(ebook.itemId)) continue;
      var sz = ds.getItemFileSize(ebook.itemId);
      DateTime? mtime;
      for (final ext in const ['epub', 'pdf', 'kepub']) {
        final f = File('${ebookCacheDir.path}/${ebook.itemId}.$ext');
        if (await f.exists()) {
          try {
            final st = await f.stat();
            if (sz == 0) sz += st.size;
            if (mtime == null || st.modified.isBefore(mtime)) {
              mtime = st.modified;
            }
          } catch (_) {}
        }
      }
      if (sz <= 0) continue;
      final ageDays = mtime != null ? now.difference(mtime).inDays : 0;
      final isOld =
          !LocalLibraryService.isLocalItem(ebook.itemId) && ageDays >= 30;
      final finished = await isFinished(ebook.itemId);
      if (!isOld && !finished) continue;

      final reason = [
        if (finished) 'Finished',
        if (isOld) '${ageDays}d old',
      ].join(' · ');

      candidates[ebook.itemId] = CleanupCandidate(
        id: ebook.itemId,
        title: _titleFromSessionData(ebook.sessionData, ebook.itemId),
        origin: LocalLibraryService.isLocalItem(ebook.itemId)
            ? 'Local'
            : 'Cloud / Server',
        reason: reason,
        sizeBytes: sz,
        isLocalOrTorrent: false,
        isKeptEbook: true,
      );
    }

    // 3. Local & Torrent books (finished regardless of age).
    final localLibs = await LocalLibraryService.instance.getLocalLibraries();
    for (final lib in localLibs) {
      final libId = lib['id'] as String?;
      if (libId == null) continue;
      final books = await LocalLibraryService.instance.getLocalBooks(libId);
      for (final b in books) {
        final id = b['id'] as String?;
        if (id == null || candidates.containsKey(id)) continue;
        if (!await isFinished(id)) continue;

        final media = b['media'] as Map?;
        final meta = media?['metadata'] as Map?;
        final title = (meta?['title'] as String?) ?? id;
        var sz = (media?['size'] as num?)?.toInt() ?? 0;
        if (sz <= 0) {
          final tracks = media?['tracks'] as List?;
          if (tracks != null) {
            for (final t in tracks) {
              if (t is Map) {
                sz += ((t['metadata'] as Map?)?['size'] as num?)?.toInt() ?? 0;
              }
            }
          }
        }
        if (sz <= 0) continue;
        final isTorrent = await LocalLibraryService.instance.isTorrentBook(id);
        candidates[id] = CleanupCandidate(
          id: id,
          title: title,
          origin: isTorrent ? 'Torrent' : 'Local',
          reason: 'Finished',
          sizeBytes: sz,
          isLocalOrTorrent: true,
          isKeptEbook: false,
        );
      }
    }

    final list = candidates.values.toList()
      ..sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    return list;
  }

  static Future<void> deleteCleanupCandidates(
      List<CleanupCandidate> items) async {
    final ds = DownloadService();
    for (final item in items) {
      if (item.isLocalOrTorrent) {
        await LocalLibraryService.instance
            .removeLocalBook(item.id, deleteFiles: true);
      } else if (item.isKeptEbook) {
        await ds.deleteKeptEbook(item.id);
      } else {
        await ds.deleteDownload(item.id, byUser: true);
      }
    }
  }

  static Future<void> showFreeUpSpaceDialog(
    BuildContext context, {
    LibraryProvider? libProvider,
    VoidCallback? onCleaned,
  }) async {
    final candidates = await findCleanupCandidates(libProvider: libProvider);
    if (!context.mounted) return;
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No old or finished downloads to clean up')),
      );
      return;
    }

    final selected = candidates.map((c) => c.id).toSet();
    var deleting = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) {
          final cs = Theme.of(ctx).colorScheme;
          final tt = Theme.of(ctx).textTheme;
          final totalSelectedBytes = candidates
              .where((c) => selected.contains(c.id))
              .fold<int>(0, (sum, c) => sum + c.sizeBytes);
          final allSelected = selected.length == candidates.length;

          return AlertDialog(
            title: const Text('Free up space'),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Select finished books or cloud/server downloads older than 30 days to remove from this device.',
                    style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      TextButton.icon(
                        onPressed: deleting
                            ? null
                            : () => setDlgState(() {
                                  if (allSelected) {
                                    selected.clear();
                                  } else {
                                    selected
                                        .addAll(candidates.map((c) => c.id));
                                  }
                                }),
                        icon: Icon(
                          allSelected
                              ? Icons.deselect_rounded
                              : Icons.select_all_rounded,
                          size: 18,
                        ),
                        label: Text(allSelected ? 'Deselect all' : 'Select all'),
                      ),
                      const Spacer(),
                      Text(
                        '${selected.length}/${candidates.length}',
                        style:
                            tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                  const Divider(height: 1),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: candidates.length,
                      itemBuilder: (_, i) {
                        final item = candidates[i];
                        final checked = selected.contains(item.id);
                        return CheckboxListTile(
                          value: checked,
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          onChanged: deleting
                              ? null
                              : (v) => setDlgState(() {
                                    if (v == true) {
                                      selected.add(item.id);
                                    } else {
                                      selected.remove(item.id);
                                    }
                                  }),
                          title: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${item.origin} · ${item.reason} · ${formatBytes(item.sizeBytes)}',
                            style: tt.labelSmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: deleting ? null : () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: cs.error,
                  foregroundColor: cs.onError,
                ),
                onPressed: (deleting || selected.isEmpty)
                    ? null
                    : () async {
                        setDlgState(() => deleting = true);
                        final toDelete = candidates
                            .where((c) => selected.contains(c.id))
                            .toList();
                        await deleteCleanupCandidates(toDelete);
                        if (ctx.mounted) Navigator.pop(ctx);
                        onCleaned?.call();
                      },
                child: Text(
                  deleting
                      ? 'Deleting…'
                      : 'Delete (${formatBytes(totalSelectedBytes)})',
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  static String formatBytes(int bytes) {
    if (bytes < 1000) return '$bytes B';
    if (bytes < 1000 * 1000) return '${(bytes / 1000).toStringAsFixed(1)} KB';
    if (bytes < 1000 * 1000 * 1000) {
      return '${(bytes / (1000 * 1000)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1000 * 1000 * 1000)).toStringAsFixed(2)} GB';
  }
}

/// Whole-device segmented storage bar with legend for Settings and Downloads.
class SegmentedStorageBar extends StatelessWidget {
  final AppStorageBreakdown breakdown;
  final bool showPerLibrary;
  final String? activeLibraryName;
  final int reclaimableBytes;
  final VoidCallback? onFreeUpSpace;

  const SegmentedStorageBar({
    super.key,
    required this.breakdown,
    this.showPerLibrary = false,
    this.activeLibraryName,
    this.reclaimableBytes = 0,
    this.onFreeUpSpace,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final hasDevice = breakdown.deviceTotalBytes > 0;
    final barTotal =
        hasDevice ? breakdown.deviceTotalBytes : breakdown.totalBytes;

    final hasLibSplit = activeLibraryName != null &&
        breakdown.activeLibraryDownloadsBytes > 0 &&
        breakdown.otherLibrariesDownloadsBytes > 0;

    final appSegments = <({String label, int bytes, Color color, bool highlight})>[
      if (hasLibSplit) ...[
        (
          label: activeLibraryName!,
          bytes: breakdown.activeLibraryDownloadsBytes,
          color: cs.primary,
          highlight: true,
        ),
        (
          label: 'Other libraries',
          bytes: breakdown.otherLibrariesDownloadsBytes,
          color: cs.tertiary,
          highlight: false,
        ),
      ] else
        (
          label: 'Downloads',
          bytes: breakdown.totalDownloadsBytes,
          color: cs.primary,
          highlight: false,
        ),
      (
        label: 'Torrents',
        bytes: breakdown.torrentsBytes,
        color: Colors.teal,
        highlight: false,
      ),
      (
        label: 'Local files',
        bytes: breakdown.localFilesBytes,
        color: Colors.amber.shade700,
        highlight: false,
      ),
      (
        label: 'Cache',
        bytes: breakdown.cacheBytes,
        color: cs.secondary,
        highlight: false,
      ),
    ];

    final allBarSegments = <({String label, int bytes, Color color, bool highlight})>[
      ...appSegments,
      if (hasDevice && breakdown.otherDeviceUsedBytes > 0)
        (
          label: 'Other Apps',
          bytes: breakdown.otherDeviceUsedBytes,
          color: cs.onSurfaceVariant.withValues(alpha: 0.25),
          highlight: false,
        ),
      if (hasDevice && breakdown.deviceAvailableBytes > 0)
        (
          label: 'Free',
          bytes: breakdown.deviceAvailableBytes,
          color: cs.surfaceContainerHighest,
          highlight: false,
        ),
    ];

    final nonZeroBar = allBarSegments.where((s) => s.bytes > 0).toList();
    final nonZeroLegend = [
      ...appSegments.where((s) => s.bytes > 0),
      if (hasDevice && breakdown.otherDeviceUsedBytes > 0)
        (
          label: 'Other Apps',
          bytes: breakdown.otherDeviceUsedBytes,
          color: cs.onSurfaceVariant.withValues(alpha: 0.25),
          highlight: false,
        ),
      if (hasDevice && breakdown.deviceAvailableBytes > 0)
        (
          label: 'Free',
          bytes: breakdown.deviceAvailableBytes,
          color: cs.surfaceContainerHighest,
          highlight: false,
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'Absorb+: ${StorageStatsService.formatBytes(breakdown.totalBytes)}',
              style: tt.labelMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            if (hasDevice)
              Text(
                '${StorageStatsService.formatBytes(breakdown.deviceAvailableBytes)} free of ${StorageStatsService.formatBytes(breakdown.deviceTotalBytes)}',
                style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 12,
            child: nonZeroBar.isEmpty || barTotal <= 0
                ? Container(color: cs.surfaceContainerHighest)
                : Row(
                    children: [
                      for (final seg in nonZeroBar)
                        Expanded(
                          flex: (seg.bytes / barTotal * 1000)
                              .round()
                              .clamp(12, 1000),
                          child: Container(
                            decoration: seg.highlight
                                ? BoxDecoration(
                                    color: seg.color,
                                    border: Border.all(
                                      color: cs.onPrimary,
                                      width: 1.5,
                                    ),
                                  )
                                : BoxDecoration(color: seg.color),
                          ),
                        ),
                    ],
                  ),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            for (final seg in nonZeroLegend)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: seg.highlight ? 10 : 8,
                    height: seg.highlight ? 10 : 8,
                    decoration: BoxDecoration(
                      color: seg.color,
                      shape: BoxShape.circle,
                      border: seg.highlight
                          ? Border.all(color: cs.onSurface, width: 1.2)
                          : null,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '${seg.label} · ${StorageStatsService.formatBytes(seg.bytes)}',
                    style: tt.labelSmall?.copyWith(
                      color: seg.highlight ? cs.primary : cs.onSurfaceVariant,
                      fontWeight:
                          seg.highlight ? FontWeight.w700 : FontWeight.normal,
                    ),
                  ),
                ],
              ),
          ],
        ),
        if (reclaimableBytes > 0 && onFreeUpSpace != null) ...[
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: onFreeUpSpace,
              icon: const Icon(Icons.cleaning_services_rounded, size: 16),
              label: Text(
                  'Free up ${StorageStatsService.formatBytes(reclaimableBytes)}'),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
