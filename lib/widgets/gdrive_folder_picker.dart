import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import '../services/gdrive_api_service.dart';
import 'adaptive_modal.dart';
import 'expressive.dart';

/// Shows a bottom sheet to browse and pick a Google Drive folder or shortcut
/// to add as an Audiobookshelf-style Library.
Future<Map<String, dynamic>?> showGDriveFolderPicker(
  BuildContext context, {
  String? targetLibraryId,
  String? title,
}) async {
  return showAdaptiveActionMenu<Map<String, dynamic>?>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    desktopScrollWrap: false,
    builder: (ctx) => _GDriveFolderPickerSheet(
      targetLibraryId: targetLibraryId,
      title: title,
    ),
  );
}

class _GDriveFolderPickerSheet extends StatefulWidget {
  final String? targetLibraryId;
  final String? title;

  const _GDriveFolderPickerSheet({
    this.targetLibraryId,
    this.title,
  });

  @override
  State<_GDriveFolderPickerSheet> createState() => _GDriveFolderPickerSheetState();
}

class _GDriveFolderPickerBreadcrumb {
  final String? id;
  final String name;

  const _GDriveFolderPickerBreadcrumb({this.id, required this.name});
}

class _GDriveFolderPickerSheetState extends State<_GDriveFolderPickerSheet> {
  final List<_GDriveFolderPickerBreadcrumb> _breadcrumbs = [
    const _GDriveFolderPickerBreadcrumb(id: null, name: 'Google Drive'),
  ];

  List<GDriveFolderItem>? _items;
  bool _isLoading = true;
  String? _error;

  GDriveFolderItem? _selectedItem;
  final _nameController = TextEditingController();
  final _urlOrIdController = TextEditingController();
  bool _showDirectInput = false;
  bool _isResolvingDirect = false;

  @override
  void initState() {
    super.initState();
    _loadCurrentFolder();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlOrIdController.dispose();
    super.dispose();
  }

  String? get _currentParentId => _breadcrumbs.last.id;

  Future<void> _loadCurrentFolder() async {
    setState(() {
      _isLoading = true;
      _error = null;
      _selectedItem = null;
    });

    try {
      final items = await GDriveApiService.listDriveFolders(
        parentId: _currentParentId,
      );
      if (mounted) {
        setState(() {
          _items = items;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Failed to load folders: $e';
          _isLoading = false;
        });
      }
    }
  }

  void _navigateToSubfolder(GDriveFolderItem item) {
    setState(() {
      _breadcrumbs.add(
        _GDriveFolderPickerBreadcrumb(
          id: item.targetFolderId,
          name: item.name,
        ),
      );
    });
    _loadCurrentFolder();
  }

  void _navigateUp() {
    if (_breadcrumbs.length > 1) {
      setState(() {
        _breadcrumbs.removeLast();
      });
      _loadCurrentFolder();
    }
  }

  void _selectItem(GDriveFolderItem item) {
    setState(() {
      _selectedItem = item;
      _nameController.text = item.name;
    });
  }

  Future<void> _resolveDirectInput() async {
    final input = _urlOrIdController.text.trim();
    if (input.isEmpty) return;

    setState(() => _isResolvingDirect = true);
    final resolved = await GDriveApiService.resolveFolderOrShortcut(input);
    if (mounted) {
      setState(() => _isResolvingDirect = false);
      if (resolved != null) {
        _selectItem(resolved);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Found: "${resolved.name}"')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not find folder with that ID or link')),
        );
      }
    }
  }

  Future<void> _confirmSelection() async {
    final selected = _selectedItem;
    if (selected == null) return;

    if (widget.targetLibraryId != null) {
      if (mounted) {
        Navigator.pop(context, {
          'folderId': selected.targetFolderId,
          'name': selected.name,
        });
      }
      return;
    }

    final name = _nameController.text.trim().isNotEmpty
        ? _nameController.text.trim()
        : selected.name;

    final newLib = await GDriveApiService.addLibraryFolder(
      name: name,
      folderId: selected.targetFolderId,
    );

    if (mounted) {
      Navigator.pop(context, newLib);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final viewInsets = MediaQuery.of(context).viewInsets.bottom;
    final bottomPad = max(MediaQuery.of(context).viewPadding.bottom, 0.0);
    final maxHeight = MediaQuery.of(context).size.height * 0.85;
    final headerTitle = widget.title ??
        (widget.targetLibraryId != null
            ? 'Add Folder to Library'
            : 'Select Library Folder');

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets),
      child: Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle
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
            const SizedBox(height: 12),

            // Header
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Icon(Icons.add_to_drive_rounded, color: const Color(0xFF0F9D58), size: 28),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          headerTitle,
                          style: tt.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          'Pick a folder or shortcut from your Google Drive',
                          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 8),

          // Breadcrumbs
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
            child: Row(
              children: [
                if (_breadcrumbs.length > 1)
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, size: 20),
                    onPressed: _navigateUp,
                    tooltip: 'Up one level',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                if (_breadcrumbs.length > 1) const SizedBox(width: 8),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (int i = 0; i < _breadcrumbs.length; i++) ...[
                          if (i > 0)
                            Icon(Icons.chevron_right_rounded,
                                size: 16, color: cs.onSurfaceVariant),
                          Text(
                            _breadcrumbs[i].name,
                            style: tt.bodyMedium?.copyWith(
                              fontWeight: i == _breadcrumbs.length - 1
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                              color: i == _breadcrumbs.length - 1
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                  onPressed: _loadCurrentFolder,
                  tooltip: 'Refresh',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
          ),

          // Toggle direct link / folder ID input
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: TextButton.icon(
              icon: Icon(
                _showDirectInput
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.link_rounded,
                size: 18,
              ),
              label: Text(
                _showDirectInput
                    ? 'Hide Folder Link / ID box'
                    : 'Paste Google Drive Folder Link or ID instead',
                style: const TextStyle(fontSize: 12),
              ),
              onPressed: () =>
                  setState(() => _showDirectInput = !_showDirectInput),
            ),
          ),

          if (_showDirectInput)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _urlOrIdController,
                      decoration: InputDecoration(
                        labelText: 'Drive Folder URL or ID',
                        hintText: 'https://drive.google.com/drive/folders/...',
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _isResolvingDirect ? null : _resolveDirectInput,
                    child: _isResolvingDirect
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: AdaptiveSpinner(strokeWidth: 2),
                          )
                        : const Text('Resolve'),
                  ),
                ],
              ),
            ),

          const Divider(height: 1),

          // Folder items list
          Expanded(
            child: _isLoading
                ? const Center(child: AdaptiveSpinner(strokeWidth: 2.5))
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.error_outline_rounded,
                                  color: cs.error, size: 36),
                              const SizedBox(height: 8),
                              Text(_error!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: cs.error)),
                              const SizedBox(height: 12),
                              FilledButton.tonal(
                                onPressed: _loadCurrentFolder,
                                child: const Text('Retry'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : (_items == null || _items!.isEmpty)
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.folder_off_outlined,
                                      color: cs.onSurfaceVariant, size: 48),
                                  const SizedBox(height: 12),
                                  Text(
                                    'No subfolders or shortcuts found here',
                                    style: tt.bodyMedium?.copyWith(
                                        color: cs.onSurfaceVariant),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Make sure your folder is shared or has a shortcut in Drive',
                                    style: tt.bodySmall?.copyWith(
                                        color: cs.onSurfaceVariant
                                            .withValues(alpha: 0.7)),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ),
                            ),
                          )
                        : ListView.separated(
                            itemCount: _items!.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1, indent: 64),
                            itemBuilder: (context, index) {
                              final item = _items![index];
                              final isSelected =
                                  _selectedItem?.targetFolderId ==
                                      item.targetFolderId;

                              return ListTile(
                                leading: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Icon(
                                      item.isShared
                                          ? Icons.folder_shared_rounded
                                          : Icons.folder_rounded,
                                      size: 36,
                                      color: isSelected
                                          ? cs.primary
                                          : (item.isShared
                                              ? cs.tertiary
                                              : cs.secondary),
                                    ),
                                    if (item.isShortcut)
                                      Positioned(
                                        right: -2,
                                        bottom: -2,
                                        child: Container(
                                          padding: const EdgeInsets.all(2),
                                          decoration: BoxDecoration(
                                            color: cs.primaryContainer,
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(
                                            Icons.shortcut_rounded,
                                            size: 14,
                                            color: cs.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                title: Text(
                                  item.name,
                                  style: tt.titleSmall?.copyWith(
                                    fontWeight: isSelected
                                        ? FontWeight.bold
                                        : FontWeight.w500,
                                    color: isSelected ? cs.primary : null,
                                  ),
                                ),
                                subtitle: Text(
                                  item.isShortcut
                                      ? 'Shortcut to shared folder'
                                      : item.isShared
                                          ? 'Shared with me'
                                          : 'Folder',
                                  style: tt.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant
                                        .withValues(alpha: 0.8),
                                  ),
                                ),
                                selected: isSelected,
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (isSelected)
                                      Icon(Icons.check_circle_rounded,
                                          color: cs.primary),
                                    const SizedBox(width: 4),
                                    IconButton(
                                      icon: const Icon(
                                          Icons.arrow_forward_ios_rounded,
                                          size: 16),
                                      onPressed: () =>
                                          _navigateToSubfolder(item),
                                      tooltip: 'Open subfolder',
                                    ),
                                  ],
                                ),
                                onTap: () => _selectItem(item),
                              );
                            },
                          ),
          ),

          // Bottom action panel
          Container(
            padding: EdgeInsets.fromLTRB(20, 12, 20, bottomPad + 12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
              border: Border(
                top: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.3),
                ),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.targetLibraryId == null && _selectedItem != null) ...[
                  TextField(
                    controller: _nameController,
                    decoration: InputDecoration(
                      labelText: 'Library Display Name',
                      hintText: 'e.g. Stories, Audiobooks',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      prefixIcon: const Icon(Icons.edit_rounded, size: 20),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.library_add_rounded),
                    label: Text(
                      _selectedItem != null
                          ? (widget.targetLibraryId != null
                              ? 'Add "${_selectedItem!.name}" to Library'
                              : 'Add "${_nameController.text.isNotEmpty ? _nameController.text : _selectedItem!.name}" as Library')
                          : 'Select a Folder or Shortcut above',
                    ),
                    onPressed: _selectedItem != null ? _confirmSelection : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
  }
}
