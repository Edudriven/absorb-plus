import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';
import '../main.dart';
import '../providers/library_provider.dart';
import '../services/audio_player_service.dart';
import '../services/backup_service.dart';

/// Shows the "Include login info?" dialog when at least one ABS or BookOrbit
/// account is present. Returns `false` immediately (without showing a dialog)
/// when only Direct Cloud accounts exist, since cloud tokens are never saved.
Future<bool?> showIncludeLoginInfoDialog(BuildContext context) async {
  final accounts = BackupService.describeAccounts();
  if (accounts.isEmpty) return false;

  final l = AppLocalizations.of(context)!;
  final cs = Theme.of(context).colorScheme;
  final tt = Theme.of(context).textTheme;

  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.shield_rounded),
      title: Text(l.includeLoginInfoTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.includeLoginInfoContent),
            const SizedBox(height: 12),
            Text(
              'Accounts to include (${accounts.length}):',
              style: tt.labelMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            ...accounts.map(
              (a) => Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    Icon(Icons.person_rounded, size: 15, color: cs.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        a,
                        style: tt.bodySmall?.copyWith(color: cs.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Only Audiobookshelf & BookOrbit accounts are saved. Cloud accounts are excluded for security.',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(l.noSettingsOnly),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(l.yesIncludeAccounts),
        ),
      ],
    ),
  );
}

/// Shows a unified restore confirmation dialog with backup date, app version,
/// and the list of included Audiobookshelf / BookOrbit accounts.
Future<bool?> showRestoreBackupDialog(
  BuildContext context,
  Map<String, dynamic> data, {
  String? title,
  String? primaryLabel,
  String? cancelLabel,
  DateTime? cloudUpdatedAt,
}) {
  final l = AppLocalizations.of(context)!;
  final cs = Theme.of(context).colorScheme;
  final tt = Theme.of(context).textTheme;

  final accountSummaries =
      BackupService.describeAccounts(data['accounts'] as List<dynamic>?);
  final hasAccounts = accountSummaries.isNotEmpty;
  final hasCustomHeaders = data['customHeaders'] != null;
  final createdAt = data['createdAt'] as String?;
  final appVersion = data['appVersion'] as String?;

  String details = '';
  if (appVersion != null) details += l.fromAbsorbVersion(appVersion);
  final dt = cloudUpdatedAt ?? (createdAt != null ? DateTime.tryParse(createdAt) : null);
  if (dt != null) {
    final local = dt.toLocal();
    details += details.isEmpty ? '' : l.backupDetailsSeparator;
    details += l.backupDateFormat(local.month, local.day, local.year);
  }

  Widget chip(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: cs.primary),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              color: cs.onSurface,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.restore_rounded),
      title: Text(title ?? l.restoreBackupTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.restoreBackupContent),
            if (details.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                details,
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
              ),
            ],
            if (hasAccounts || hasCustomHeaders) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (hasAccounts)
                    chip(Icons.people_rounded,
                        l.restoreAccountsChip(accountSummaries.length)),
                  if (hasCustomHeaders)
                    chip(Icons.vpn_key_rounded, l.restoreCustomHeadersChip),
                ],
              ),
            ],
            if (hasAccounts) ...[
              const SizedBox(height: 10),
              ...accountSummaries.map(
                (a) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    children: [
                      Icon(Icons.person_rounded, size: 15, color: cs.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          a,
                          style: tt.bodySmall?.copyWith(color: cs.onSurface),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(cancelLabel ?? l.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(primaryLabel ?? l.restore),
        ),
      ],
    ),
  );
}

/// Imports [data], applies theme/orientation immediately, and reloads
/// [LibraryProvider] prefs-backed state if mounted.
Future<void> applyRestoredBackupData(
  BuildContext context,
  Map<String, dynamic> data,
) async {
  await BackupService.importSettings(data);
  await applyAppearanceFromPrefs();

  snappyTransitionsNotifier.value = await PlayerSettings.getSnappyTransitions();
  final lang = await PlayerSettings.getLanguage();
  localeNotifier.value = lang.isNotEmpty ? Locale(lang) : null;

  if (context.mounted) {
    try {
      await context.read<LibraryProvider>().reloadPrefsBackedState();
    } catch (_) {}
  }
}
