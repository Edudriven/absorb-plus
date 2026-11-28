import '../utils/app_platform.dart';
import '../widgets/expressive.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../services/backup_service.dart';
import '../services/cloud_backup_service.dart';
import '../services/server_backend.dart';
import '../services/settings_sync_service.dart';
import '../widgets/backup_restore_dialog.dart';
import '../widgets/cloud_backups_panel.dart';
import '../widgets/overlay_toast.dart';
import 'sync_connection_screen.dart';

/// Backup and sync in one place. They were separate screens, but a backup taken
/// with login info is what sets sync up on a second phone - a relationship
/// neither screen could explain while they sat apart.
class BackupSyncScreen extends StatefulWidget {
  const BackupSyncScreen({super.key});

  @override
  State<BackupSyncScreen> createState() => _BackupSyncScreenState();
}

class _BackupSyncScreenState extends State<BackupSyncScreen> {
  final _sync = SettingsSyncService();

  bool _enabled = false;
  bool _loading = true;
  bool _busy = false;
  bool _syncRmab = false;
  DateTime? _lastSynced;
  String _connectionSummary = '';

  /// Set when the last sync attempt from this screen failed, so the status
  /// banner can say so instead of showing a stale success time.
  String? _lastProblem;
  DateTime? _cloudSettingsBackupTime;
  bool _cloudSettingsBusy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final enabled = await _sync.getEnabled();
    final url = await _sync.getUrl();
    final user = await _sync.getUsername();
    final rmab = await _sync.getSyncRmab();
    final last = await _sync.getLastSyncTime();
    final cloudSettingsAt = ServerBackend.active.isDirectCloud
        ? await CloudBackupService.instance.getCloudSettingsBackupTime()
        : null;
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _syncRmab = rmab;
      _lastSynced = last;
      _cloudSettingsBackupTime = cloudSettingsAt;
      _connectionSummary = _summarise(url, user);
      _loading = false;
    });
  }

  Future<void> _backupSettingsToCloud() async {
    if (_cloudSettingsBusy) return;
    final l = AppLocalizations.of(context)!;
    final includeAccounts = await showIncludeLoginInfoDialog(context);
    if (includeAccounts == null || !mounted) return;

    setState(() => _cloudSettingsBusy = true);
    try {
      final at = await CloudBackupService.instance.backupAppSettingsToCloud(
        includeAccounts: includeAccounts,
      );
      if (!mounted) return;
      setState(() => _cloudSettingsBackupTime = at);
      showOverlayToast(
        context,
        includeAccounts ? l.backupSavedWithAccounts : l.backupSavedSettingsOnly,
        icon: Icons.cloud_done_rounded,
      );
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, l.backupFailed(e.toString()),
            icon: Icons.error_outline_rounded);
      }
    } finally {
      if (mounted) setState(() => _cloudSettingsBusy = false);
    }
  }

  Future<void> _restoreSettingsFromCloud() async {
    if (_cloudSettingsBusy) return;
    final l = AppLocalizations.of(context)!;
    setState(() => _cloudSettingsBusy = true);
    try {
      final data = await CloudBackupService.instance.fetchCloudSettingsBackup();
      if (!mounted) return;
      if (data == null) {
        showOverlayToast(context, 'No cloud app settings backup found yet.',
            icon: Icons.info_outline_rounded);
        return;
      }
      final tsStr = data['cloudSettingsUpdatedAt'] as String?;
      final cloudAt = tsStr != null ? DateTime.tryParse(tsStr)?.toLocal() : null;
      final confirmed = await showRestoreBackupDialog(
        context,
        data,
        cloudUpdatedAt: cloudAt,
      );
      if (confirmed != true || !mounted) return;

      await applyRestoredBackupData(context, data);
      await CloudBackupService.instance.markCloudSettingsBackupHandled(
        timestampMs: cloudAt?.toUtc().millisecondsSinceEpoch,
      );
      await _load();
      if (mounted) {
        showOverlayToast(context, 'Settings restored from cloud',
            icon: Icons.check_circle_outline_rounded);
      }
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, l.restoreFailed(e.toString()),
            icon: Icons.error_outline_rounded);
      }
    } finally {
      if (mounted) setState(() => _cloudSettingsBusy = false);
    }
  }

  static String _summarise(String? url, String? user) {
    if (url == null || url.trim().isEmpty) return '';
    final host = Uri.tryParse(url.trim())?.host ?? url.trim();
    return (user == null || user.isEmpty) ? host : '$host  ·  $user';
  }

  String _timeAgo(AppLocalizations l, DateTime dt) {
    final d = DateTime.now().difference(dt);
    if (d.inSeconds < 60) return l.justNow.toLowerCase();
    if (d.inMinutes < 60) return l.minutesAgo(d.inMinutes);
    if (d.inHours < 24) return l.hoursAgo(d.inHours);
    return l.daysAgo(d.inDays);
  }

  String _describe(AppLocalizations l, SyncResult r) {
    switch (r.status) {
      case SyncStatus.ok:
        return r.message == 'applied'
            ? l.syncSettingsApplied
            : r.message == 'up to date'
                ? l.syncSettingsUpToDate
                : l.syncSettingsOk;
      case SyncStatus.noRemote:
        return l.syncSettingsNoRemote;
      case SyncStatus.authFailed:
        return l.syncSettingsAuthFailed;
      case SyncStatus.notConfigured:
        return l.syncSettingsNotConfigured;
      case SyncStatus.tooLarge:
        return l.syncSettingsTooLarge;
      case SyncStatus.network:
        return l.syncSettingsNetworkError;
    }
  }

  Future<void> _run(Future<SyncResult> Function() action) async {
    final l = AppLocalizations.of(context)!;
    setState(() => _busy = true);
    final result = await action();
    final last = await _sync.getLastSyncTime();
    if (!mounted) return;
    final good = result.ok || result.status == SyncStatus.noRemote;
    setState(() {
      _busy = false;
      _lastSynced = last;
      _lastProblem = good ? null : _describe(l, result);
    });
    // A failure with diagnostics gets a dialog rather than a toast: the useful
    // part is the status line and the exception, which a toast truncates and
    // nobody can copy out of.
    if (!good && result.detail != null) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: const Icon(Icons.error_outline_rounded),
          title: Text(_describe(l, result)),
          content: SingleChildScrollView(
            child: SelectableText(
              result.detail!,
              style: Theme.of(ctx)
                  .textTheme
                  .bodySmall
                  ?.copyWith(fontFamily: 'monospace'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l.ok),
            ),
          ],
        ),
      );
      return;
    }
    showOverlayToast(
      context,
      _describe(l, result),
      icon: good
          ? Icons.check_circle_outline_rounded
          : Icons.error_outline_rounded,
    );
  }

  Future<void> _downloadNow() async {
    final l = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.download_rounded),
        title: Text(l.syncSettingsDownloadWarnTitle),
        content: Text(l.syncSettingsDownloadWarnBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.syncSettingsDownloadWarnConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _run(() => _sync.pull(force: true));
  }

  Future<void> _backupSettings(BuildContext context) async {
    final includeAccounts = await showIncludeLoginInfoDialog(context);
    if (includeAccounts == null || !mounted) return;
    await _performBackup(context, includeAccounts: includeAccounts);
  }

  Future<void> _performBackup(BuildContext context, {required bool includeAccounts}) async {
    final l = AppLocalizations.of(context)!;
    try {
      final data = await BackupService.exportSettings(includeAccounts: includeAccounts);
      final jsonStr = const JsonEncoder.withIndent('  ').convert(data);
      final now = DateTime.now();
      final datePart = '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      final fileName = 'absorb_backup_$datePart.absorb';

      final bytes = Uint8List.fromList(utf8.encode(jsonStr));

      final result = await FilePicker.platform.saveFile(
        dialogTitle: l.saveAbsorbBackup,
        fileName: fileName,
        type: FileType.any,
        bytes: bytes,
      );

      if (result != null) {
        // Desktop platforms need manual file write; mobile writes via bytes param
        if (AppPlatform.isWindows || AppPlatform.isLinux || AppPlatform.isMacOS) {
          await File(result).writeAsString(jsonStr);
        }
        if (mounted) {
          showOverlayToast(
            context,
            includeAccounts
                ? l.backupSavedWithAccounts
                : l.backupSavedSettingsOnly,
            icon: Icons.check_circle_outline_rounded,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, l.backupFailed(e.toString()),
            icon: Icons.error_outline_rounded);
      }
    }
  }

  Future<void> _restoreSettings(BuildContext context) async {
    final l = AppLocalizations.of(context)!;
    try {
      final result = await FilePicker.platform.pickFiles(type: FileType.any);
      if (result == null || result.files.single.path == null) return;

      final file = File(result.files.single.path!);
      final jsonStr = await file.readAsString();
      final data = jsonDecode(jsonStr) as Map<String, dynamic>;

      if (data['version'] == null) {
        if (mounted) {
          showOverlayToast(context, l.invalidBackupFile,
              icon: Icons.error_outline_rounded);
        }
        return;
      }

      if (!mounted) return;

      final confirmed = await showRestoreBackupDialog(context, data);
      if (confirmed != true || !mounted) return;

      await applyRestoredBackupData(context, data);

      // Refresh UI
      await _load();

      if (mounted) {
        showOverlayToast(context, l.settingsRestoredSuccessfully,
            icon: Icons.check_circle_outline_rounded);
      }

      await _sync.resolveSourceAfterRestore();
      await _load();
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, l.restoreFailed(e.toString()),
            icon: Icons.error_outline_rounded);
      }
    }
  }

  Widget _statusBanner(AppLocalizations l, ColorScheme cs, TextTheme tt) {
    final problem = _lastProblem;
    final Color bg;
    final Color fg;
    final IconData icon;
    final String title;
    String? detail;

    if (!_enabled) {
      bg = cs.surfaceContainerHighest;
      fg = cs.onSurfaceVariant;
      icon = Icons.cloud_off_rounded;
      title = l.syncSettingsStatusOff;
    } else if (problem != null) {
      bg = cs.errorContainer;
      fg = cs.onErrorContainer;
      icon = Icons.cloud_off_rounded;
      title = l.syncSettingsStatusProblem;
      detail = problem;
    } else {
      bg = cs.secondaryContainer;
      fg = cs.onSecondaryContainer;
      icon = Icons.cloud_done_rounded;
      final at = _lastSynced;
      title = at == null
          ? l.syncSettingsNever
          : l.syncSettingsLastSynced(_timeAgo(l, at));
      detail = _connectionSummary.isEmpty ? null : _connectionSummary;
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon, size: 20, color: fg),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                title,
                style: tt.bodyMedium
                    ?.copyWith(color: fg, fontWeight: FontWeight.w600),
              ),
            ),
          ]),
          if (detail != null) ...[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 30),
              child: Text(
                detail,
                style: tt.bodySmall?.copyWith(color: fg.withValues(alpha: 0.8)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(title: Text(l.backupAndSync)),
      body: _loading
          ? const Center(child: AdaptiveSpinner())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                if (ServerBackend.active.isDirectCloud) ...[
                  const CloudBackupsPanel(),
                  const SizedBox(height: 22),
                  const Divider(),
                  const SizedBox(height: 16),
                ],
                if (!ServerBackend.active.isDirectCloud) ...[
                  _statusBanner(l, cs, tt),
                  const SizedBox(height: 22),
                ],

                Text(l.syncSettingsBackupFile,
                    style: tt.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(
                  // The "sets sync up on the other phone" half is only true
                  // when sync is actually on, and reads as a puzzle otherwise.
                  _enabled
                      ? l.syncSettingsBackupFileWithSync
                      : l.syncSettingsBackupFilePlain,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      icon: const Icon(Icons.upload_rounded, size: 18),
                      label: Text(l.backUp),
                      onPressed: () => _backupSettings(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(l.restore),
                      onPressed: () => _restoreSettings(context),
                    ),
                  ),
                ]),
                if (ServerBackend.active.isDirectCloud) ...[
                  const SizedBox(height: 18),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.cloud_upload_rounded, size: 18, color: cs.primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Cloud App Settings Backup',
                                style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _cloudSettingsBackupTime != null
                              ? 'Last saved to ${ServerBackend.active.isGDrive ? "Firebase" : ServerBackend.active.displayName}: '
                                  '${_cloudSettingsBackupTime!.year}-${_cloudSettingsBackupTime!.month.toString().padLeft(2, '0')}-${_cloudSettingsBackupTime!.day.toString().padLeft(2, '0')} '
                                  '${_cloudSettingsBackupTime!.hour.toString().padLeft(2, '0')}:${_cloudSettingsBackupTime!.minute.toString().padLeft(2, '0')}'
                              : 'Save your app settings separately to ${ServerBackend.active.isGDrive ? "Firebase" : "${ServerBackend.active.displayName} (.myabsorb/app_settings_backup.json)"} (independent of library backups).',
                          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.tonalIcon(
                                icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                                label: Text(_cloudSettingsBusy ? 'Working...' : 'Back Up to Cloud'),
                                onPressed: _cloudSettingsBusy ? null : _backupSettingsToCloud,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: OutlinedButton.icon(
                                icon: const Icon(Icons.cloud_download_outlined, size: 18),
                                label: const Text('Restore'),
                                onPressed: _cloudSettingsBusy ? null : _restoreSettingsFromCloud,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],

                if (!ServerBackend.active.isDirectCloud) ...[
                  const SizedBox(height: 26),
                  SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.syncSettings,
                      style: tt.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    l.syncSettingsSubtitle,
                    style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  value: _enabled,
                  onChanged: _busy
                      ? null
                      : (v) async {
                          await _sync.setEnabled(v);
                          if (!mounted) return;
                          setState(() => _enabled = v);
                        },
                ),

                // Shown whether sync is on or off: someone deciding whether to
                // turn it on is exactly who needs to read it.
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    border: Border.all(color: cs.outlineVariant),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.science_outlined,
                          size: 18, color: cs.onSurfaceVariant),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(l.syncSettingsExperimental,
                                style: tt.bodySmall?.copyWith(
                                    fontWeight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(
                              l.syncSettingsExperimentalBody,
                              style: tt.bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                if (_enabled) ...[
                  const SizedBox(height: 12),
                  Card(
                    elevation: 0,
                    color: cs.surfaceContainerHigh,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                    child: ListTile(
                      leading: Icon(Icons.dns_rounded, color: cs.primary),
                      title: Text(l.syncSettingsConnection),
                      subtitle: Text(
                        _connectionSummary.isEmpty
                            ? l.syncSettingsConnectionNotSet
                            : _connectionSummary,
                        style:
                            tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      trailing: Icon(Icons.chevron_right_rounded,
                          color: cs.onSurfaceVariant),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const SyncConnectionScreen()),
                        );
                        await _load();
                      },
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l.syncSettingsIncludeRmab),
                    subtitle: Text(
                      l.syncSettingsIncludeRmabSub,
                      style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    value: _syncRmab,
                    onChanged: _busy
                        ? null
                        : (v) async {
                            await _sync.setSyncRmab(v);
                            if (!mounted) return;
                            setState(() => _syncRmab = v);
                          },
                  ),
                  const SizedBox(height: 8),
                  Row(children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        icon: const Icon(Icons.cloud_upload_rounded, size: 18),
                        label: Text(l.syncSettingsUploadNow),
                        onPressed: _busy ? null : () => _run(_sync.push),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        icon:
                            const Icon(Icons.cloud_download_rounded, size: 18),
                        label: Text(l.syncSettingsDownloadNow),
                        onPressed: _busy ? null : _downloadNow,
                      ),
                    ),
                  ]),
                  const SizedBox(height: 20),
                  Text(
                    l.syncSettingsWhatTravels,
                    style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
                ],
              ],
            ),
    );
  }
}
