import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../l10n/app_localizations.dart';
import '../providers/library_provider.dart';
import '../services/gdrive_api_service.dart';
import '../services/local_library_service.dart';
import '../services/mega/mega_api_service.dart';
import '../services/onedrive/onedrive_api_service.dart';
import '../services/player_settings.dart';
import '../services/podcast_feed_service.dart';
import 'adaptive_modal.dart';
import 'gdrive_folder_picker.dart';
import 'mega_folder_picker.dart';
import 'onedrive_folder_picker.dart';
import 'podcast_search_sheet.dart';

/// Map an Audiobookshelf library icon name (or null) to a [IconData].
/// Mirrors the mapping in AdminLibrariesScreen so both surfaces agree.
IconData libraryIconData(String? iconName, {bool isPodcast = false}) {
  if (isPodcast) return Icons.podcasts_rounded;
  switch (iconName) {
    case 'database':
      return Icons.storage_rounded;
    case 'audiobookshelf':
    case 'headphones':
      return Icons.headphones_rounded;
    case 'book':
      return Icons.menu_book_rounded;
    case 'books':
      return Icons.auto_stories_rounded;
    case 'podcast':
      return Icons.podcasts_rounded;
    case 'folder':
      return Icons.folder_rounded;
    case 'music':
      return Icons.music_note_rounded;
    case 'microphone':
      return Icons.mic_rounded;
    default:
      return Icons.auto_stories_rounded;
  }
}

Future<bool> _ensureStoragePermissions() async {
  if (Platform.isAndroid) {
    var manageStatus = await Permission.manageExternalStorage.status;
    if (!manageStatus.isGranted) {
      manageStatus = await Permission.manageExternalStorage.request();
    }
    if (manageStatus.isGranted) return true;

    var audioStatus = await Permission.audio.status;
    if (!audioStatus.isGranted) {
      audioStatus = await Permission.audio.request();
    }
    if (audioStatus.isGranted) return true;

    var storageStatus = await Permission.storage.status;
    if (!storageStatus.isGranted) {
      storageStatus = await Permission.storage.request();
    }
    return storageStatus.isGranted;
  }
  return true;
}

Future<void> _pickAndAddLocalContent(
  BuildContext ctx,
  LibraryProvider lib, {
  String? targetLibraryId,
}) async {
  final choice = await showModalBottomSheet<String>(
    context: ctx,
    showDragHandle: true,
    builder: (sheetCtx) {
      final cs = Theme.of(sheetCtx).colorScheme;
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.create_new_folder_rounded, color: cs.primary),
              title: const Text('Pick Device Folder'),
              subtitle: const Text('Scan a folder for audiobooks & ebooks'),
              onTap: () => Navigator.pop(sheetCtx, 'folder'),
            ),
            ListTile(
              leading: Icon(Icons.audio_file_rounded, color: cs.primary),
              title: const Text('Pick Book File(s)'),
              subtitle: const Text('Select audio, EPUB, PDF, or CBZ files'),
              onTap: () => Navigator.pop(sheetCtx, 'files'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
  if (choice == null || !ctx.mounted) return;
  if (!await _ensureStoragePermissions()) {
    if (ctx.mounted) {
      ScaffoldMessenger.of(ctx).showSnackBar(
        const SnackBar(
          content: Text('Storage permission is required to access local files.'),
        ),
      );
    }
    return;
  }
  if (choice == 'folder') {
    final path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Select Audiobook / Ebook Folder',
    );
    if (path != null && path.isNotEmpty) {
      final segments = path.split(Platform.pathSeparator).where((s) => s.isNotEmpty).toList();
      final dirName = segments.isNotEmpty ? segments.last : 'Local Audiobooks';
      final newLib = await LocalLibraryService.instance.addLocalFolder(
        name: dirName,
        folderPath: path,
        libraryId: targetLibraryId,
      );
      await lib.loadLibraries();
      await lib.selectLibrary(newLib['id'] as String);
      if (ctx.mounted) Navigator.pop(ctx);
    }
  } else if (choice == 'files') {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const [
        'mp3',
        'm4b',
        'm4a',
        'aac',
        'flac',
        'ogg',
        'opus',
        'wav',
        'epub',
        'pdf',
        'cbz',
      ],
      allowMultiple: true,
      dialogTitle: 'Select Audiobook / Ebook Files',
    );
    if (result != null) {
      final paths = result.paths.whereType<String>().toList();
      if (paths.isNotEmpty) {
        final newLib = await LocalLibraryService.instance.addLocalFiles(
          filePaths: paths,
          libraryId: targetLibraryId,
        );
        await lib.loadLibraries();
        await lib.selectLibrary(newLib['id'] as String);
        if (ctx.mounted) Navigator.pop(ctx);
      }
    }
  }
}

/// Bottom-sheet library switcher shared by the Home/Library headers and the
/// bottom-nav long-press. Supports Audiobookshelf and Google Drive multi-library switching.
Future<void> showLibraryPickerSheet(
  BuildContext context,
  LibraryProvider lib,
) async {
  String? excludeLibraryId;
  if (await PlayerSettings.getPodcastTabEnabled()) {
    final id = await PlayerSettings.getPodcastTabLibraryId();
    if (id.isNotEmpty) excludeLibraryId = id;
  }
  if (!context.mounted) return;

  final isGDrive = lib.backend.isGDrive;
  final isMega = lib.backend.isMega;
  final isOneDrive = lib.backend.isOneDrive;
  final isDirectCloud = lib.backend.isDirectCloud;

  showAdaptiveActionMenu(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    desktopScrollWrap: false,
    builder: (ctx) {
      final expandedLibraries = <String>{};
      var editMode = false;
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          return AnimatedBuilder(
        animation: lib,
        builder: (ctx, _) {
          final cs = Theme.of(ctx).colorScheme;
          final tt = Theme.of(ctx).textTheme;
          final l = AppLocalizations.of(ctx)!;
          final desktop = ModalSurface.isDesktopOf(ctx);
          final bottomPad = MediaQuery.of(ctx).viewPadding.bottom;

          final allLibraries = lib.libraries
              .whereType<Map<String, dynamic>>()
              .where((library) => library['id'] != excludeLibraryId)
              .toList();

          return Container(
            constraints: desktop
                ? null
                : BoxConstraints(
                    maxHeight: MediaQuery.of(ctx).size.height *
                        (MediaQuery.of(ctx).orientation == Orientation.landscape
                            ? 0.9
                            : 0.78),
                  ),
            decoration: desktop
                ? null
                : BoxDecoration(
                    color: cs.surface,
                    borderRadius:
                        const BorderRadius.vertical(top: Radius.circular(24)),
                  ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!desktop) ...[
                  const SizedBox(height: 12),
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          isGDrive
                              ? 'Google Drive Libraries'
                              : isMega
                                  ? 'MEGA Libraries'
                                  : isOneDrive
                                      ? 'OneDrive Libraries'
                                      : l.selectLibrary,
                          style: tt.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (isDirectCloud)
                        IconButton(
                          tooltip: editMode ? 'Done' : 'Add or Manage Libraries',
                          icon: Icon(
                            editMode
                                ? Icons.close_rounded
                                : Icons.add_circle_outline_rounded,
                          ),
                          onPressed: () {
                            setSheetState(() {
                              editMode = !editMode;
                            });
                          },
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                if (allLibraries.isEmpty)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_open_rounded,
                            size: 48,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.4),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            isGDrive
                                ? 'No Google Drive libraries added yet'
                                : isMega
                                    ? 'No MEGA libraries added yet'
                                    : l.yourLibraryIsEmpty,
                            style: tt.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else ...[
                  if (isDirectCloud &&
                      allLibraries
                              .where((l) =>
                                  (l['mediaType'] as String? ?? 'book') !=
                                  'podcast')
                              .length >=
                          2) ...[
                    Builder(
                      builder: (ctx) {
                        final isAllSelected = lib.selectedLibraryId == GDriveApiService.allLibrariesId;
                        return ListTile(
                          leading: Icon(
                            Icons.collections_bookmark_rounded,
                            color: isAllSelected ? cs.primary : cs.onSurfaceVariant,
                          ),
                          title: Text(
                            'All Books',
                            style: TextStyle(
                              fontWeight: isAllSelected ? FontWeight.w600 : FontWeight.normal,
                            ),
                          ),
                          subtitle: Text(
                            'Unified view across all libraries',
                            style: tt.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                            ),
                          ),
                          trailing: isAllSelected
                              ? Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Icon(Icons.check_circle_rounded, color: cs.primary),
                                )
                              : null,
                          selected: isAllSelected,
                          onTap: () {
                            Navigator.pop(ctx);
                            if (!isAllSelected) lib.selectLibrary(GDriveApiService.allLibrariesId);
                          },
                        );
                      },
                    ),
                    const Divider(height: 1, indent: 16, endIndent: 16),
                  ],
                    ListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      padding: EdgeInsets.only(
                        bottom: isDirectCloud ? 8 : (bottomPad + 16),
                      ),
                      itemCount: allLibraries.length,
                      itemBuilder: (_, i) {
                        final library = allLibraries[i];
                        final id = library['id'] as String;
                        final name =
                            library['name'] as String? ?? l.libraryFallback;
                        final mediaType =
                            library['mediaType'] as String? ?? 'book';
                        final isSelected = id == lib.selectedLibraryId;
                        final isLocal = library['type'] == 'local' || id.startsWith('local_lib_');
                        final isPodcast = mediaType == 'podcast' || id == PodcastFeedService.podcastLibraryId;
                        final folderCount = (library['folders'] as List?)?.length ?? 1;

                        final rawFolders = (library['folders'] as List<dynamic>?) ?? [];
                        final folders = rawFolders
                            .map((f) => Map<String, dynamic>.from(f as Map))
                            .toList();
                        final isExpanded = expandedLibraries.contains(id);

                        final customIcon = library['icon'] as String?;
                        final hasCustomIcon = customIcon != null &&
                            customIcon.isNotEmpty &&
                            customIcon != 'audiobookshelf' &&
                            customIcon != 'database';
                        final libTile = ListTile(
                          leading: Icon(
                            isPodcast
                                ? Icons.podcasts_rounded
                                : hasCustomIcon
                                    ? libraryIconData(
                                        customIcon,
                                        isPodcast: mediaType == 'podcast',
                                      )
                                    : isLocal
                                        ? Icons.phone_android_rounded
                                        : isGDrive
                                            ? Icons.add_to_drive_rounded
                                            : isMega
                                                ? Icons.cloud_outlined
                                                : isOneDrive
                                                    ? Icons.cloud_queue_rounded
                                                    : library['bookDock'] == true
                                                        ? Icons.move_to_inbox_rounded
                                                        : libraryIconData(
                                                            customIcon,
                                                            isPodcast: mediaType == 'podcast',
                                                          ),
                            color: isSelected
                                ? cs.primary
                                : isGDrive && !isPodcast && !isLocal
                                    ? const Color(0xFF0F9D58)
                                    : isMega && !isPodcast && !isLocal
                                        ? const Color(0xFFD9272E)
                                        : isOneDrive && !isPodcast && !isLocal
                                            ? const Color(0xFF0078D4)
                                            : cs.onSurfaceVariant,
                          ),
                          title: Text(
                            name,
                            style: TextStyle(
                              fontWeight: isSelected
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                          subtitle: isDirectCloud
                              ? Text(
                                  isPodcast
                                      ? 'Web Podcasts • ${PodcastFeedService.instance.shows.length} show(s)'
                                      : isLocal
                                          ? 'Local Storage • $folderCount folder(s)'
                                          : isMega
                                              ? 'MEGA Cloud • $folderCount folder(s)'
                                              : isOneDrive
                                                  ? 'OneDrive • $folderCount folder(s)'
                                                  : 'Google Drive • $folderCount folder(s)',
                                  style: tt.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                                  ),
                                )
                              : null,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isSelected)
                                Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Icon(
                                    Icons.check_circle_rounded,
                                    color: cs.primary,
                                  ),
                                ),
                              if (isDirectCloud) ...[
                                if (!isPodcast && folders.length > 1)
                                  IconButton(
                                    icon: Icon(
                                      isExpanded
                                          ? Icons.expand_less_rounded
                                          : Icons.expand_more_rounded,
                                      size: 20,
                                      color: cs.onSurfaceVariant,
                                    ),
                                    tooltip: isExpanded ? 'Collapse Folders' : 'Expand Folders',
                                    onPressed: () {
                                      setSheetState(() {
                                        if (isExpanded) {
                                          expandedLibraries.remove(id);
                                        } else {
                                          expandedLibraries.add(id);
                                        }
                                      });
                                    },
                                  ),
                                if (editMode && (isGDrive || isMega || isLocal) && !isPodcast)
                                  IconButton(
                                    icon: Icon(
                                      Icons.create_new_folder_outlined,
                                      size: 20,
                                      color: cs.onSurfaceVariant,
                                    ),
                                    tooltip: 'Add Folder to Library',
                                    onPressed: () async {
                                      if (isLocal) {
                                        await _pickAndAddLocalContent(
                                          ctx,
                                          lib,
                                          targetLibraryId: id,
                                        );
                                      } else if (isMega) {
                                        final picked = await showMegaFolderPicker(
                                          context,
                                          targetLibraryId: id,
                                          title: 'Add Folder to Library',
                                        );
                                        if (picked != null) {
                                          await lib.loadLibraries();
                                        }
                                      } else {
                                        final picked = await showGDriveFolderPicker(
                                          context,
                                          targetLibraryId: id,
                                          title: 'Add Folder to Library',
                                        );
                                        if (picked != null) {
                                          await GDriveApiService.addFolderToLibrary(
                                            libraryId: id,
                                            folderId: picked['folderId'] as String,
                                            folderName: picked['name'] as String,
                                          );
                                          await lib.loadLibraries();
                                        }
                                      }
                                    },
                                  ),
                                if (editMode)
                                  IconButton(
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 20,
                                      color: cs.onSurfaceVariant,
                                    ),
                                    tooltip: isPodcast ? 'Remove Podcast Library' : 'Remove Library',
                                  onPressed: () async {
                                    final count = isLocal
                                        ? await LocalLibraryService.instance.getLocalLibraryBooksCount(id)
                                        : isMega
                                            ? await MegaApiService.getLibraryBooksCount(id)
                                            : isOneDrive
                                                ? 0
                                                : await GDriveApiService.getLibraryBooksCount(id);
                                    if (!ctx.mounted) return;
                                    final confirm = await showDialog<bool>(
                                      context: ctx,
                                      builder: (dCtx) => AlertDialog(
                                        title: Text(isPodcast ? 'Remove Podcasts?' : 'Remove Library?'),
                                        content: Text(
                                          isPodcast
                                              ? 'Remove podcast library from MyAbsorb? This will unsubscribe from all ${PodcastFeedService.instance.shows.length} podcasts.'
                                              : isLocal
                                                  ? 'Remove "$name" from MyAbsorb?\n\nThis will remove $count book(s) from your library. Your audio files on device storage will remain untouched.'
                                                  : 'Remove "$name" from MyAbsorb?\n\nThis will remove $count book(s) from your library. Your files in ${isMega ? 'MEGA' : isOneDrive ? 'OneDrive' : 'Google Drive'} will remain untouched.',
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.pop(dCtx, false),
                                            child: Text(
                                              MaterialLocalizations.of(dCtx)
                                                  .cancelButtonLabel,
                                            ),
                                          ),
                                          FilledButton(
                                            style: FilledButton.styleFrom(
                                              backgroundColor: cs.error,
                                              foregroundColor: cs.onError,
                                            ),
                                            onPressed: () =>
                                                Navigator.pop(dCtx, true),
                                            child: const Text('Remove'),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (confirm == true) {
                                      if (isPodcast) {
                                        for (final s in List.of(PodcastFeedService.instance.shows)) {
                                          await PodcastFeedService.instance.unsubscribe(s.id);
                                        }
                                      } else if (isLocal) {
                                        await LocalLibraryService.instance.removeLocalLibrary(id);
                                      } else if (isMega) {
                                        await MegaApiService.removeLibraryFolder(id);
                                      } else if (isOneDrive) {
                                        await OneDriveApiService.removeLibraryFolder(id);
                                      } else {
                                        await GDriveApiService.removeLibraryFolder(id);
                                      }
                                      await lib.loadLibraries();
                                      if (lib.selectedLibraryId == id) {
                                        final remaining = lib.libraries.where((l) => l['id'] != id).toList();
                                        if (remaining.isNotEmpty) {
                                          await lib.selectLibrary(remaining.first['id'] as String);
                                        }
                                      }
                                    }
                                  },
                                ),
                              ],
                            ],
                          ),
                          selected: isSelected,
                          onTap: () {
                            Navigator.pop(ctx);
                            if (!isSelected) lib.selectLibrary(id);
                          },
                        );

                        if ((isGDrive || isMega || isLocal) && !isPodcast && folders.length > 1 && isExpanded) {
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              libTile,
                              Padding(
                                padding: const EdgeInsets.only(left: 48, right: 16, bottom: 6),
                                child: Column(
                                  children: folders.map((f) {
                                    final fId = f['id'] as String? ?? '';
                                    final fName = f['name'] as String? ?? fId;
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 2),
                                      child: Row(
                                        children: [
                                          Icon(Icons.folder_outlined, size: 16, color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              fName,
                                              style: tt.bodySmall?.copyWith(
                                                color: cs.onSurfaceVariant,
                                              ),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          if (editMode)
                                            IconButton(
                                              icon: Icon(Icons.close_rounded, size: 16, color: cs.error),
                                              tooltip: 'Remove Folder',
                                            padding: EdgeInsets.zero,
                                            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                            onPressed: () async {
                                              final count = isLocal
                                                  ? await LocalLibraryService.instance.getLocalLibraryBooksCount(id)
                                                  : isMega
                                                      ? await MegaApiService.getFolderBooksCount(id, fId)
                                                      : await GDriveApiService.getFolderBooksCount(id, fId);
                                              if (!ctx.mounted) return;
                                              final confirm = await showDialog<bool>(
                                                context: ctx,
                                                builder: (dCtx) => AlertDialog(
                                                  title: const Text('Remove Folder?'),
                                                  content: Text(
                                                    'Are you sure you want to remove folder "$fName"?\n\nThis will remove $count book(s) from your library. Your underlying files will remain untouched.',
                                                  ),
                                                  actions: [
                                                    TextButton(
                                                      onPressed: () => Navigator.pop(dCtx, false),
                                                      child: Text(MaterialLocalizations.of(dCtx).cancelButtonLabel),
                                                    ),
                                                    FilledButton(
                                                      style: FilledButton.styleFrom(
                                                        backgroundColor: cs.error,
                                                        foregroundColor: cs.onError,
                                                      ),
                                                      onPressed: () => Navigator.pop(dCtx, true),
                                                      child: const Text('Remove'),
                                                    ),
                                                  ],
                                                ),
                                              );
                                              if (confirm == true) {
                                                if (isLocal) {
                                                  await LocalLibraryService.instance.removeLocalFolder(id, fId);
                                                } else if (isMega) {
                                                  await MegaApiService.removeFolderFromLibrary(
                                                    libraryId: id,
                                                    folderHandle: fId,
                                                  );
                                                } else {
                                                  await GDriveApiService.removeFolderFromLibrary(
                                                    libraryId: id,
                                                    folderId: fId,
                                                  );
                                                }
                                                await lib.loadLibraries();
                                              }
                                            },
                                          ),
                                        ],
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            ],
                          );
                        }

                        return libTile;
                      },
                    ),
                ],
                if (isDirectCloud && (editMode || allLibraries.isEmpty)) ...[
                  Padding(
                    padding: EdgeInsets.fromLTRB(20, 8, 20, bottomPad + 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          icon: Icon(
                            isMega
                                ? Icons.cloud_outlined
                                : isOneDrive
                                    ? Icons.cloud_queue_rounded
                                    : Icons.add_to_drive_rounded,
                            color: isMega
                                ? const Color(0xFFD9272E)
                                : isOneDrive
                                    ? const Color(0xFF0078D4)
                                    : const Color(0xFF0F9D58),
                          ),
                          label: Text(isMega
                              ? 'Add MEGA Folder'
                              : isOneDrive
                                  ? 'Add OneDrive Folder'
                                  : 'Add Google Drive Folder'),
                          onPressed: () async {
                            Navigator.pop(ctx);
                            final newLib = isMega
                                ? await showMegaFolderPicker(context)
                                : isOneDrive
                                    ? await showOneDriveFolderPicker(context)
                                    : await showGDriveFolderPicker(context);
                            if (newLib != null) {
                              await lib.loadLibraries();
                              await lib.selectLibrary(newLib['id'] as String);
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          icon: const Icon(Icons.phone_android_rounded),
                          label: const Text('Add Local Folder / Book(s)'),
                          onPressed: () => _pickAndAddLocalContent(ctx, lib),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          icon: const Icon(Icons.podcasts_rounded),
                          label: const Text('Add Podcast (RSS / Search)'),
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await showPodcastSearchSheet(context);
                          },
                        ),
                      ],
                    ),
                  ),
                ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
        },
      );
    },
  );
}
