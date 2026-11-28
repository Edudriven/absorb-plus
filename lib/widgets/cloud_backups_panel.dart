import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/library_provider.dart';
import '../services/cloud_backup_service.dart';
import '../services/server_backend.dart';
import 'expressive.dart';
import 'overlay_toast.dart';

/// Reusable panel for managing manual disaster-recovery cloud backups
/// (up to 5 snapshots, stored separately from automatic DB/progress sync).
class CloudBackupsPanel extends StatefulWidget {
  final VoidCallback? onRestored;
  final bool showDelete;

  const CloudBackupsPanel({
    super.key,
    this.onRestored,
    this.showDelete = false,
  });

  @override
  State<CloudBackupsPanel> createState() => _CloudBackupsPanelState();
}

class _CloudBackupsPanelState extends State<CloudBackupsPanel> {
  List<CloudBackupInfo> _backups = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String? _successMessage;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (!ServerBackend.active.isDirectCloud) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await CloudBackupService.instance.listBackups();
      if (!mounted) return;
      setState(() {
        _backups = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _createBackup() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _successMessage = null;
    });
    try {
      final created = await CloudBackupService.instance.createBackup();
      await _refresh();
      if (!mounted) return;
      final msg =
          'Backup saved at ${_formatTime(created.createdAt)} (${_backups.length}/${CloudBackupService.maxBackups})';
      setState(() => _successMessage = msg);
      showOverlayToast(context, msg, icon: Icons.backup_rounded);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
      showOverlayToast(context, 'Backup failed: $e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreBackup(CloudBackupInfo backup) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restore Cloud Backup?'),
        content: Text(
          'Restore snapshot from ${_formatTime(backup.createdAt)}?\n\n'
          'This will restore ${backup.libraryCount} libraries, '
          '${backup.progressCount} progress entries, '
          '${backup.podcastCount} podcast subscriptions with episode progress, '
          'plus bookmarks and notes.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Restore'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _successMessage = null;
    });
    try {
      final libProvider = context.read<LibraryProvider>();
      await CloudBackupService.instance.restoreBackup(backup);
      await libProvider.loadLibraries();
      widget.onRestored?.call();
      if (!mounted) return;
      final msg = 'Restored snapshot from ${_formatTime(backup.createdAt)}';
      setState(() => _successMessage = msg);
      showOverlayToast(context, msg, icon: Icons.restore_rounded);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
      showOverlayToast(context, 'Restore failed: $e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteBackup(CloudBackupInfo backup) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Backup Snapshot?'),
        content: Text(
          'Permanently delete backup from ${_formatTime(backup.createdAt)}? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      await CloudBackupService.instance.deleteBackup(backup);
      await _refresh();
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, 'Delete failed: $e', icon: Icons.error_outline_rounded);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _formatTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 KB';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final backend = ServerBackend.active;
    final storagePlace = backend.isGDrive
        ? 'Firebase'
        : '${backend.displayName} (.myabsorb/backups)';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.backup_rounded, color: cs.primary, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Cloud Backups',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${_backups.length} / ${CloudBackupService.maxBackups}',
                  style: tt.labelSmall?.copyWith(
                    color: cs.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.refresh_rounded, size: 20),
                tooltip: 'Refresh backups',
                onPressed: _loading || _busy ? null : _refresh,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Includes libraries, progress, podcast subscriptions + progress, bookmarks (audiobook & ebook), notes, and private notes. '
            'Saved to $storagePlace separately from auto-sync (max ${CloudBackupService.maxBackups}, oldest auto-deleted).',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.backup_rounded, size: 18),
              label: Text(_busy ? 'Working...' : 'Create Backup Snapshot'),
              onPressed: _busy ? null : _createBackup,
            ),
          ),
          if (_successMessage != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.check_circle_rounded, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _successMessage!,
                      style: tt.bodySmall?.copyWith(
                        color: cs.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: tt.bodySmall?.copyWith(color: cs.error),
            ),
          ],
          const SizedBox(height: 12),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Center(child: AdaptiveSpinner()),
            )
          else if (_backups.isEmpty)
            Text(
              'No backup snapshots yet.',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            )
          else
            ..._backups.map(
              (b) => Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                decoration: BoxDecoration(
                  color: cs.surface,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(Icons.history_rounded, color: cs.primary, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _formatTime(b.createdAt),
                            style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${b.libraryCount} libs · ${b.progressCount} progress · ${b.podcastCount} podcasts · ${_formatBytes(b.sizeBytes)}',
                            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _restoreBackup(b),
                      child: const Text('Restore'),
                    ),
                    if (widget.showDelete)
                      IconButton(
                        icon: Icon(Icons.delete_outline_rounded, size: 19, color: cs.error),
                        tooltip: 'Delete backup',
                        onPressed: _busy ? null : () => _deleteBackup(b),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
