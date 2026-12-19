import 'package:flutter/material.dart';
import 'expressive.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../utils/app_platform.dart';
import 'overlay_toast.dart';
import 'sign_in_again.dart';

/// Cloud icon in page headers showing online/offline state.
///
/// Tap when offline triggers an immediate reconnect attempt; on failure shows
/// a "still offline" toast. Tap when online runs [onTapWhenOnline] (typically
/// switches to manual offline + stops the player when nothing is downloaded).
class OfflineStatusIcon extends StatelessWidget {
  static const String _prefKey = 'show_connection_toggle_in_topbar';
  static final ValueNotifier<bool> showInTopbarNotifier =
      ValueNotifier<bool>(false);
  static bool _prefLoaded = false;

  static Future<void> loadShowInTopbar() async {
    if (_prefLoaded) return;
    _prefLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      showInTopbarNotifier.value = prefs.getBool(_prefKey) ?? false;
    } catch (_) {}
  }

  static Future<void> setShowInTopbar(bool visible) async {
    _prefLoaded = true;
    showInTopbarNotifier.value = visible;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefKey, visible);
    } catch (_) {}
  }

  final VoidCallback? onTapWhenOnline;

  const OfflineStatusIcon({super.key, this.onTapWhenOnline});

  @override
  Widget build(BuildContext context) {
    if (AppPlatform.lacksPhonePlugins) return const SizedBox.shrink();
    if (!_prefLoaded) {
      loadShowInTopbar();
    }
    return ValueListenableBuilder<bool>(
      valueListenable: showInTopbarNotifier,
      builder: (context, visible, _) {
        if (!visible) return const SizedBox.shrink();
        final lib = context.watch<LibraryProvider>();
        final auth = context.watch<AuthProvider>();
        final l = AppLocalizations.of(context)!;
        final offline = lib.isOffline;
        final reconnecting = lib.isReconnecting;
        final onLocal = !offline && auth.useLocalServer;
        if (auth.isSignedOut) {
          return Semantics(
            button: true,
            label: l.signedOutTapToSignIn,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => openSignInAgain(context),
              child: const Padding(
                padding: EdgeInsets.all(8),
                child: Icon(Icons.cloud_off_rounded, size: 20, color: Colors.redAccent),
              ),
            ),
          );
        }
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: reconnecting
              ? null
              : () async {
                  if (offline) {
                    final ok = await lib.tryReconnect();
                    if (!ok && context.mounted) {
                      showOverlayToast(context, l.stillOffline,
                          icon: Icons.cloud_off_rounded);
                    }
                  } else {
                    onTapWhenOnline?.call();
                  }
                },
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: SizedBox(
              width: 20,
              height: 20,
              child: reconnecting
                  ? const Padding(
                      padding: EdgeInsets.all(1),
                      child: AdaptiveSpinner(
                        strokeWidth: 2,
                        color: Colors.orange,
                      ),
                    )
                  : Icon(
                      offline ? Icons.cloud_off_rounded : Icons.cloud_done_rounded,
                      size: 20,
                      color: offline
                          ? Colors.orange
                          : onLocal
                              ? Colors.lightBlueAccent
                              : Colors.green,
                    ),
            ),
          ),
        );
      },
    );
  }
}
