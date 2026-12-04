import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'welcome_sheet.dart';

/// After an update, offers the GitHub release notes for the new build.
class WhatsNewPrompt {
  static const _lastBuildKey = 'whats_new_last_build';
  static const _enabledKey = 'whats_new_enabled';
  static const _isDevBuild = bool.fromEnvironment('DEV_BUILD');

  /// Some people read the release notes on GitHub anyway, so the prompt can
  /// be turned off, from the prompt itself or in Settings.
  static Future<bool> isEnabled() async =>
      (await SharedPreferences.getInstance()).getBool(_enabledKey) ?? true;

  static Future<void> setEnabled(bool on) async =>
      (await SharedPreferences.getInstance()).setBool(_enabledKey, on);

  /// Loads CHANGELOG.md from app bundle and shows it in a bottom sheet.
  static Future<void> showChangelogSheet(BuildContext context) async {
    final String changelog;
    try {
      changelog = await rootBundle.loadString('CHANGELOG.md');
    } catch (_) {
      return;
    }
    if (!context.mounted) return;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.75,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (_, scrollController) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      "What's New & Fixes",
                      style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                child: MarkdownBody(
                  data: changelog,
                  styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(ctx)),
                  onTapLink: (_, href, __) async {
                    if (href != null) {
                      final uri = Uri.tryParse(href);
                      if (uri != null) {
                        await launchUrl(uri, mode: LaunchMode.externalApplication);
                      }
                    }
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Call before [WelcomeSheet.showIfNeeded]: a fresh install hasn't seen the
  /// welcome yet, and that's how it's told apart from an update.
  static Future<void> showIfUpdated(BuildContext context) async {
    if (kIsWeb || _isDevBuild) return;
    final prefs = await SharedPreferences.getInstance();
    final freshInstall = prefs.getBool(WelcomeSheet.prefKey) != true;
    final info = await PackageInfo.fromPlatform();
    final build = int.tryParse(info.buildNumber);
    if (build == null) return;
    final lastBuild = prefs.getInt(_lastBuildKey);
    await prefs.setInt(_lastBuildKey, build);
    if (freshInstall || (lastBuild != null && build <= lastBuild)) return;
    if (prefs.getBool(_enabledKey) == false) return;

    // Let launch settle so this doesn't land on top of the first frames.
    await Future.delayed(const Duration(milliseconds: 1200));
    if (!context.mounted) return;

    // Show the in-app changelog sheet instead of opening a browser.
    await showChangelogSheet(context);
  }
}
