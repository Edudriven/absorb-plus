import 'package:flutter/material.dart';
import '../l10n/app_localizations.dart';
import '../services/player_settings.dart';
import '../services/server_backend.dart';

/// What the user picked in [showDeleteConfirmDialog]. [hardDelete] true means
/// the server wipes the files on disk too (`?hard=1`), false means it only
/// drops the entry from its database.
class DeleteChoice {
  final bool hardDelete;
  const DeleteChoice(this.hardDelete);
}

/// Confirm a delete that happens on the Audiobookshelf server, offering the
/// same file-system choice the web UI does. Returns null when cancelled.
///
/// The checkbox starts ticked and remembers the last choice, matching the web
/// UI. [message] should say what is being deleted; the file-system wording is
/// added below it.
Future<DeleteChoice?> showDeleteConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  String? confirmLabel,
}) async {
  if (ServerBackend.active.isDirectCloud) {
    if (!context.mounted) return null;
    final l = AppLocalizations.of(context)!;
    final cleanTitle = title.toLowerCase().contains('server') ? l.remove : title;
    final cleanMsg = message
            .replaceAll(RegExp(r'\s*from Audiobookshelf\??', caseSensitive: false), '')
            .replaceAll(RegExp(r'\s*from server\??', caseSensitive: false), '')
            .trim();
    final cloudName = ServerBackend.active.isMega ? 'MEGA' : 'Google Drive';
    final choice = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: Text(cleanTitle),
          content: Text(
            '${cleanMsg.isNotEmpty ? "$cleanMsg\n\n" : ""}Your files in $cloudName will not be modified.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: FilledButton.styleFrom(
                backgroundColor: cs.error,
                foregroundColor: cs.onError,
              ),
              child: Text(confirmLabel ?? l.remove),
            ),
          ],
        );
      },
    );
    if (choice == true) return const DeleteChoice(false);
    return null;
  }

  // BookOrbit always removes the files with the book, so there is no choice
  // to offer, only the warning.
  final filesAlwaysGo = ServerBackend.active.isBookOrbit;
  final initial = filesAlwaysGo || await PlayerSettings.getDeleteFromFileSystem();
  if (!context.mounted) return null;
  final l = AppLocalizations.of(context)!;
  final choice = await showDialog<DeleteChoice>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final tt = Theme.of(ctx).textTheme;
      bool hard = initial;
      return StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(message),
              const SizedBox(height: 8),
              if (!filesAlwaysGo) InkWell(
                onTap: () => setLocal(() => hard = !hard),
                borderRadius: BorderRadius.circular(10),
                child: Row(children: [
                  Checkbox(
                    value: hard,
                    onChanged: (v) => setLocal(() => hard = v ?? false),
                  ),
                  Expanded(child: Text(l.deleteFilesCheckbox, style: tt.bodyMedium)),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 4, top: 2),
                child: Text(
                  hard ? l.deleteFilesCheckedHint : l.deleteFilesUncheckedHint,
                  style: tt.bodySmall?.copyWith(
                    color: hard ? cs.error : cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, DeleteChoice(hard)),
              style: FilledButton.styleFrom(
                backgroundColor: cs.error,
                foregroundColor: cs.onError,
              ),
              child: Text(hard ? 'Delete Permanently' : (confirmLabel ?? l.remove)),
            ),
          ],
        ),
      );
    },
  );
  if (choice != null && !filesAlwaysGo) {
    await PlayerSettings.setDeleteFromFileSystem(choice.hardDelete);
  }
  return choice;
}
