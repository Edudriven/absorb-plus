import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/auth_provider.dart';
import '../services/onedrive/onedrive_api_service.dart';
import '../services/onedrive/onedrive_client.dart';
import 'adaptive_modal.dart';
import 'expressive.dart';

/// Shows a bottom sheet to browse and select a Microsoft OneDrive folder as a library.
Future<Map<String, dynamic>?> showOneDriveFolderPicker(
  BuildContext context, {
  String? title,
}) async {
  return showAdaptiveActionMenu<Map<String, dynamic>?>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    desktopScrollWrap: false,
    builder: (ctx) => _OneDriveFolderPickerSheet(title: title),
  );
}

class _OneDriveBreadcrumb {
  final String id;
  final String name;
  const _OneDriveBreadcrumb({required this.id, required this.name});
}

class _OneDriveFolderPickerSheet extends StatefulWidget {
  final String? title;
  const _OneDriveFolderPickerSheet({this.title});

  @override
  State<_OneDriveFolderPickerSheet> createState() => _OneDriveFolderPickerSheetState();
}

class _OneDriveFolderPickerSheetState extends State<_OneDriveFolderPickerSheet> {
  final List<_OneDriveBreadcrumb> _breadcrumbs = [
    const _OneDriveBreadcrumb(id: 'root', name: 'OneDrive'),
  ];

  List<OneDriveNode> _folders = [];
  bool _isLoading = true;
  String? _error;
  OneDriveNode? _selectedFolder;
  final _nameController = TextEditingController();

  OneDriveClient? _client;

  @override
  void initState() {
    super.initState();
    _initClientAndLoad();
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _initClientAndLoad() async {
    final api = context.read<AuthProvider>().apiService;
    if (api is OneDriveApiService) {
      _client = api.client;
    } else {
      _client = OneDriveClient.instance;
      await _client!.restoreSession();
    }
    await _loadCurrentFolder();
  }

  String get _currentFolderId => _breadcrumbs.last.id;

  Future<void> _loadCurrentFolder() async {
    setState(() {
      _isLoading = true;
      _error = null;
      _selectedFolder = null;
    });

    try {
      final client = _client ?? OneDriveClient.instance;
      if (!client.isLoggedIn) {
        setState(() {
          _error = 'Not signed in to OneDrive';
          _isLoading = false;
        });
        return;
      }

      final children = await client.getChildren(_currentFolderId);
      final folders = children.where((n) => n.isFolder && !n.name.startsWith('.')).toList();
      folders.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

      if (mounted) {
        setState(() {
          _folders = folders;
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

  void _navigateToFolder(OneDriveNode folder) {
    setState(() {
      _breadcrumbs.add(_OneDriveBreadcrumb(id: folder.id, name: folder.name));
    });
    _loadCurrentFolder();
  }

  void _navigateUpTo(int index) {
    if (index >= _breadcrumbs.length - 1) return;
    setState(() {
      _breadcrumbs.removeRange(index + 1, _breadcrumbs.length);
    });
    _loadCurrentFolder();
  }

  Future<void> _createNewFolder() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Folder'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Folder Name',
            hintText: 'Audiobooks',
          ),
          textCapitalization: TextCapitalization.words,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );

    if (name == null || name.isEmpty || !mounted) return;

    try {
      final client = _client ?? OneDriveClient.instance;
      final created = await client.createFolder(name, parentId: _currentFolderId);
      if (created != null) {
        await _loadCurrentFolder();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to create folder: $e')),
        );
      }
    }
  }

  Future<void> _confirmSelection() async {
    final folder = _selectedFolder;
    final folderId = folder?.id ?? _currentFolderId;
    final folderName = folder?.name ?? _breadcrumbs.last.name;

    var libName = _nameController.text.trim();
    if (libName.isEmpty) {
      libName = folderName == 'OneDrive' ? 'My Audiobooks' : folderName;
    }

    final api = context.read<AuthProvider>().apiService;
    if (api is! OneDriveApiService) {
      Navigator.pop(context);
      return;
    }

    try {
      final newLib = await api.createLibrary({
        'name': libName,
        'mediaType': 'book',
        'icon': 'audiobookshelf',
        'folderId': folderId,
        'folders': [
          {'id': folderId, 'name': folderName, 'fullPath': folderName}
        ],
      });

      if (mounted) {
        Navigator.pop(context, newLib);
        unawaited(api.scanLibrary(newLib?['id'] as String? ?? ''));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to add library: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Container(
      height: MediaQuery.of(context).size.height * 0.75,
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: Column(
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                const Icon(Icons.cloud_queue_rounded, color: Color(0xFF0078D4)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.title ?? 'Choose OneDrive Folder',
                    style: tt.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.create_new_folder_outlined),
                  tooltip: 'Create New Folder',
                  onPressed: _createNewFolder,
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),
          const Divider(height: 1),

          // Breadcrumbs
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (int i = 0; i < _breadcrumbs.length; i++) ...[
                    if (i > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Icon(Icons.chevron_right_rounded,
                            size: 16, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
                      ),
                    InkWell(
                      onTap: i < _breadcrumbs.length - 1 ? () => _navigateUpTo(i) : null,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text(
                          _breadcrumbs[i].name,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: i == _breadcrumbs.length - 1
                                ? FontWeight.bold
                                : FontWeight.normal,
                            color: i == _breadcrumbs.length - 1
                                ? cs.onSurface
                                : cs.primary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // Folder List
          Expanded(
            child: _isLoading
                ? const Center(child: AdaptiveSpinner())
                : _error != null
                    ? Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(_error!, style: TextStyle(color: cs.error)),
                            const SizedBox(height: 12),
                            OutlinedButton(
                              onPressed: _loadCurrentFolder,
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      )
                    : _folders.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.folder_open_rounded,
                                    size: 48,
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
                                const SizedBox(height: 8),
                                Text(
                                  'No subfolders here',
                                  style: tt.bodyMedium?.copyWith(
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                TextButton.icon(
                                  icon: const Icon(Icons.add_rounded),
                                  label: const Text('Create Folder'),
                                  onPressed: _createNewFolder,
                                ),
                              ],
                            ),
                          )
                        : ListView.builder(
                            itemCount: _folders.length,
                            itemBuilder: (ctx, i) {
                              final f = _folders[i];
                              final isSelected = _selectedFolder?.id == f.id;
                              return ListTile(
                                leading: Icon(
                                  isSelected
                                      ? Icons.folder_rounded
                                      : Icons.folder_outlined,
                                  color: isSelected ? const Color(0xFF0078D4) : cs.primary,
                                ),
                                title: Text(f.name),
                                trailing: IconButton(
                                  icon: const Icon(Icons.chevron_right_rounded),
                                  tooltip: 'Open folder',
                                  onPressed: () => _navigateToFolder(f),
                                ),
                                selected: isSelected,
                                selectedTileColor:
                                    const Color(0xFF0078D4).withValues(alpha: 0.1),
                                onTap: () {
                                  setState(() {
                                    if (_selectedFolder?.id == f.id) {
                                      _selectedFolder = null;
                                    } else {
                                      _selectedFolder = f;
                                      _nameController.text = f.name;
                                    }
                                  });
                                },
                              );
                            },
                          ),
          ),

          const Divider(height: 1),

          // Bottom Bar
          Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              12,
              16,
              12 + MediaQuery.of(context).viewInsets.bottom,
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _nameController,
                    decoration: InputDecoration(
                      labelText: 'Library Name',
                      hintText: _selectedFolder?.name ?? _breadcrumbs.last.name,
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF0078D4),
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                  ),
                  icon: const Icon(Icons.check_rounded),
                  label: Text(_selectedFolder != null
                      ? 'Select "${_selectedFolder!.name}"'
                      : 'Use "${_breadcrumbs.last.name}"'),
                  onPressed: _confirmSelection,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
