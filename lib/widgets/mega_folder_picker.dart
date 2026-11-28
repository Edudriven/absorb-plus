import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/mega/mega_api_service.dart';
import '../services/mega/mega_client.dart';
import 'adaptive_modal.dart';
import 'expressive.dart';

/// Shows a bottom sheet to browse and select a MEGA Cloud folder as a library.
Future<Map<String, dynamic>?> showMegaFolderPicker(
  BuildContext context, {
  String? title,
  String? targetLibraryId,
}) async {
  return showAdaptiveActionMenu<Map<String, dynamic>?>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    desktopScrollWrap: false,
    builder: (ctx) => _MegaFolderPickerSheet(
      title: title,
      targetLibraryId: targetLibraryId,
    ),
  );
}

class _MegaFolderPickerSheet extends StatefulWidget {
  final String? title;
  final String? targetLibraryId;
  const _MegaFolderPickerSheet({this.title, this.targetLibraryId});

  @override
  State<_MegaFolderPickerSheet> createState() => _MegaFolderPickerSheetState();
}

class _MegaBreadcrumb {
  final String? handle;
  final String name;
  const _MegaBreadcrumb({required this.handle, required this.name});
}

class _MegaFolderPickerSheetState extends State<_MegaFolderPickerSheet> {
  final List<_MegaBreadcrumb> _breadcrumbs = [
    const _MegaBreadcrumb(handle: null, name: 'MEGA Cloud'),
  ];

  List<MegaNode> _folders = [];
  bool _isLoading = true;
  String? _error;
  MegaNode? _selectedFolder;
  final _nameController = TextEditingController();

  MegaClient? _client;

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
    if (api is MegaApiService) {
      _client = api.client;
    } else {
      _client = MegaClient();
      await _client!.restoreSession();
    }
    await _loadCurrentFolder();
  }

  String? get _currentHandle => _breadcrumbs.last.handle;

  Future<void> _loadCurrentFolder() async {
    setState(() {
      _isLoading = true;
      _error = null;
      _selectedFolder = null;
    });

    try {
      final client = _client;
      if (client == null || !client.isLoggedIn) {
        setState(() {
          _error = 'Not signed in to MEGA';
          _isLoading = false;
        });
        return;
      }

      if (client.nodes.isEmpty) {
        await client.fetchNodes();
      }

      final handle = _currentHandle ?? client.rootHandle;
      if (handle == null) {
        setState(() {
          _folders = client.getRootFolders();
          _isLoading = false;
        });
        return;
      }

      final children = client.getChildren(handle);
      final folders = children.where((n) => n.isFolder && !n.isTrash).toList();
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
          _error = 'Failed to load MEGA folders: $e';
          _isLoading = false;
        });
      }
    }
  }

  void _navigateToFolder(MegaNode folder) {
    setState(() {
      _breadcrumbs.add(_MegaBreadcrumb(handle: folder.handle, name: folder.name));
      _selectedFolder = null;
      _nameController.text = folder.name;
    });
    _loadCurrentFolder();
  }

  void _navigateToBreadcrumb(int index) {
    if (index == _breadcrumbs.length - 1) return;
    setState(() {
      _breadcrumbs.removeRange(index + 1, _breadcrumbs.length);
      _selectedFolder = null;
      if (_breadcrumbs.length > 1) {
        _nameController.text = _breadcrumbs.last.name;
      } else {
        _nameController.clear();
      }
    });
    _loadCurrentFolder();
  }

  Future<void> _confirmSelection() async {
    final targetHandle = _selectedFolder?.handle ?? _currentHandle ?? _client?.rootHandle;
    final folderName = _nameController.text.trim().isNotEmpty
        ? _nameController.text.trim()
        : (_selectedFolder?.name ?? (_breadcrumbs.length > 1 ? _breadcrumbs.last.name : 'MEGA Cloud'));

    if (targetHandle == null || targetHandle.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select a folder')),
      );
      return;
    }

    try {
      if (widget.targetLibraryId != null) {
        await MegaApiService.addFolderToLibrary(
          libraryId: widget.targetLibraryId!,
          folderHandle: targetHandle,
          folderName: folderName,
        );
        if (mounted) {
          final libProv = context.read<LibraryProvider>();
          await libProv.refresh();
          final api = context.read<AuthProvider>().apiService;
          if (api != null) {
            unawaited(api.scanLibrary(widget.targetLibraryId!));
          }
          Navigator.of(context).pop({'folderId': targetHandle, 'name': folderName});
        }
        return;
      }

      final newLib = await MegaApiService.addLibraryFolder(
        name: folderName,
        folderHandle: targetHandle,
      );

      if (mounted) {
        final libProv = context.read<LibraryProvider>();
        await libProv.refresh();
        final api = context.read<AuthProvider>().apiService;
        if (api != null) {
          unawaited(api.scanLibrary(newLib['id'] as String));
        }
        Navigator.of(context).pop(newLib);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to add MEGA library: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Handle bar
            Center(
              child: Container(
                margin: const EdgeInsets.only(top: 8, bottom: 4),
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.onSurfaceVariant.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 16, 8),
              child: Row(
                children: [
                  const Icon(Icons.cloud_circle_rounded, size: 28, color: Color(0xFFD9272E)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      widget.title ?? 'Select MEGA Library Folder',
                      style: tt.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded),
                    tooltip: 'Refresh',
                    onPressed: _loadCurrentFolder,
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),

            // Breadcrumbs
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                children: [
                  for (var i = 0; i < _breadcrumbs.length; i++) ...[
                    if (i > 0)
                      Icon(Icons.chevron_right_rounded,
                          size: 18, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: i == _breadcrumbs.length - 1 ? null : () => _navigateToBreadcrumb(i),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        child: Text(
                          _breadcrumbs[i].name,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: i == _breadcrumbs.length - 1
                                ? FontWeight.bold
                                : FontWeight.normal,
                            color: i == _breadcrumbs.length - 1
                                ? cs.primary
                                : cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const Divider(height: 1),

            // Folder list or loading
            Expanded(
              child: _isLoading
                  ? const Center(child: AdaptiveSpinner(strokeWidth: 2))
                  : _error != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.error_outline_rounded, size: 40, color: cs.error),
                                const SizedBox(height: 12),
                                Text(_error!, textAlign: TextAlign.center),
                                const SizedBox(height: 16),
                                FilledButton(
                                  onPressed: _loadCurrentFolder,
                                  child: const Text('Retry'),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _folders.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.folder_open_rounded,
                                      size: 48,
                                      color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
                                  const SizedBox(height: 8),
                                  Text(
                                    'No subfolders here',
                                    style: TextStyle(
                                        color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
                                  ),
                                ],
                              ),
                            )
                          : ListView.builder(
                              itemCount: _folders.length,
                              itemBuilder: (ctx, i) {
                                final folder = _folders[i];
                                final isSelected = _selectedFolder?.handle == folder.handle;
                                return ListTile(
                                  leading: Icon(
                                    Icons.folder_rounded,
                                    color: isSelected ? const Color(0xFFD9272E) : cs.primary,
                                  ),
                                  title: Text(folder.name),
                                  selected: isSelected,
                                  trailing: IconButton(
                                    icon: const Icon(Icons.arrow_forward_ios_rounded, size: 16),
                                    onPressed: () => _navigateToFolder(folder),
                                  ),
                                  onTap: () {
                                    setState(() {
                                      _selectedFolder = isSelected ? null : folder;
                                      _nameController.text = _selectedFolder?.name ??
                                          (_breadcrumbs.length > 1
                                              ? _breadcrumbs.last.name
                                              : '');
                                    });
                                  },
                                );
                              },
                            ),
            ),

            const Divider(height: 1),

            // Bottom action panel
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  TextField(
                    controller: _nameController,
                    decoration: InputDecoration(
                      labelText: 'Library Name',
                      hintText: 'e.g. Audiobooks',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFD9272E),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      icon: const Icon(Icons.check_rounded),
                      label: Text(
                        _selectedFolder != null
                            ? 'Add Selected Folder'
                            : (_breadcrumbs.length > 1
                                ? 'Add Current Folder'
                                : (_client?.rootHandle != null ? 'Add Entire MEGA Cloud' : 'Select a Folder')),
                      ),
                      onPressed: (_selectedFolder != null ||
                              _breadcrumbs.length > 1 ||
                              _client?.rootHandle != null)
                          ? _confirmSelection
                          : null,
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
