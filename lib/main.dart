import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';
// Flutter 3.44 moved CupertinoPageTransitionsBuilder from material.dart to
// cupertino.dart. Older SDKs (incl. local) still re-export it from material,
// so the lint flags this as unnecessary, but Codemagic's stable channel
// needs the explicit cupertino import to compile.
// ignore: unnecessary_import
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:app_links/app_links.dart';
import 'package:provider/provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'l10n/app_localizations.dart';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'providers/auth_provider.dart';
import 'providers/library_provider.dart';
import 'services/audio_player_service.dart';
import 'services/api_service.dart';
import 'services/backup_service.dart';
import 'services/narration_service.dart';
import 'services/download_service.dart';
import 'services/progress_sync_service.dart';
import 'services/local_session_service.dart';
import 'services/local_library_service.dart';
import 'services/notification_cover.dart';
import 'services/equalizer_service.dart';
import 'services/sleep_timer_service.dart';
import 'services/settings_sync_service.dart';
import 'services/scoped_prefs.dart';
import 'services/user_account_service.dart';
import 'services/android_auto_service.dart';
import 'services/carplay_service.dart';
import 'services/chromecast_service.dart';
import 'services/episode_notification_service.dart';
import 'services/home_widget_service.dart';
import 'services/siri_service.dart';
import 'widgets/backup_restore_dialog.dart';
import 'services/narrated_books.dart';
import 'services/read_listen_sync.dart';
import 'services/windows_media_controls.dart';
import 'services/log_service.dart';
import 'services/quick_actions_service.dart';
import 'services/setup_link_service.dart';
import 'services/firebase_sync_service.dart';
import 'services/gdrive_api_service.dart';
import 'services/gdrive_scan_notification_service.dart';
import 'services/tv_pairing.dart';
import 'screens/sign_in_tv_screen.dart';
import 'tv/tv_focus_ring.dart';
import 'utils/cover_accent.dart';
import 'tv/tv_pip.dart';
import 'tv/tv_shell.dart';
import 'tv/tv_pair_screen.dart';
import 'widgets/overlay_toast.dart';
import 'services/wording.dart';
import 'utils/app_platform.dart';
import 'screens/login_screen.dart';
import 'screens/app_shell.dart';
import 'widgets/auth_loading_screen.dart';

import 'widgets/expressive.dart';
import 'widgets/beta_logging_notice.dart';
import 'widgets/setup_link_login.dart';
import 'widgets/bookorbit_password_session.dart';
import 'widgets/book_detail_sheet.dart';
import 'services/app_icon_service.dart';

/// Global notifier so any widget (e.g. settings) can change the theme instantly.
final ValueNotifier<ThemeMode> themeNotifier = ValueNotifier(ThemeMode.dark);

/// Whether the flat (no-gradient) background is active. In dark mode this also
/// switches surfaces to pure black (OLED); in light mode to clean flat white.
final ValueNotifier<bool> flatNotifier = ValueNotifier(false);

/// App color source: 'dynamic' tints the app to the playing book cover,
/// 'manual' pins it to [manualSeedNotifier].
final ValueNotifier<String> colorSourceNotifier = ValueNotifier('dynamic');

/// Fixed seed color used when [colorSourceNotifier] is 'manual'.
final ValueNotifier<Color> manualSeedNotifier = ValueNotifier(const Color(0xFF7C6FBF));

/// Top alpha of the primary-tinted background gradient (0 = flat). Read by
/// screens that paint the gradient so the intensity slider applies everywhere.
final ValueNotifier<double> gradientIntensityNotifier = ValueNotifier(0.06);

/// When true (and color source is manual), the fixed app color is also used on
/// per-book surfaces (detail sheets, the absorbing card background) instead of
/// each book's own cover color.
final ValueNotifier<bool> useColorEverywhereNotifier = ValueNotifier(false);

/// Builds a ColorScheme whose primary accent is exactly [seed] rather than the
/// lighter, desaturated tone Material's seed mapping would pick (which turns a
/// chosen red into pink). Used for the manual app color so swatches read true.
ColorScheme manualColorScheme(Color seed, Brightness brightness) {
  final base = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
  );
  final onSeed = ThemeData.estimateBrightnessForColor(seed) == Brightness.dark
      ? Colors.white
      : Colors.black;
  return base.copyWith(primary: seed, onPrimary: onSeed);
}

/// Material 3's Typography adds a small letterSpacing (0.1-0.5) to every
/// body/title/label style. Devanagari shaping joins matras to the base
/// consonant, and those extra per-character gaps split them apart, so Hindi
/// text in descriptions and highlights renders as broken letters. Zero the
/// spacing and re-assert the Devanagari font fallback on the styles that run
/// actual reading content (display/headline are large numerals/headings that
/// rarely carry Devanagari body text, so they keep their tracking).
TextTheme devanagariSafeTextTheme(TextTheme base, List<String> fontFamilyFallback) {
  TextStyle fix(TextStyle? s) => (s ?? const TextStyle())
      .copyWith(letterSpacing: 0.0, fontFamilyFallback: fontFamilyFallback);
  return base.copyWith(
    bodyLarge: fix(base.bodyLarge),
    bodyMedium: fix(base.bodyMedium),
    bodySmall: fix(base.bodySmall),
    titleLarge: fix(base.titleLarge),
    titleMedium: fix(base.titleMedium),
    titleSmall: fix(base.titleSmall),
    labelLarge: fix(base.labelLarge),
    labelMedium: fix(base.labelMedium),
    labelSmall: fix(base.labelSmall),
  );
}
/// Route transition that just shows the page - e-ink panels smear animations
/// into a mess of ghosting, so pages should simply appear.
class _InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const _InstantPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) =>
      child;
}

/// Whether to disable the fade animation when switching bottom nav tabs.
final ValueNotifier<bool> snappyTransitionsNotifier = ValueNotifier(false);

/// User-selected language override. null means follow the system language.
final ValueNotifier<Locale?> localeNotifier = ValueNotifier(null);


/// The color picked from the playing item's cover, which the theme is built
/// from. null when nothing is playing or the cover hasn't loaded yet.
final ValueNotifier<Color?> coverSeedNotifier = ValueNotifier(null);

/// Cover colors kept close to the cover instead of softened.
final ValueNotifier<bool> trueCoverColorsNotifier = ValueNotifier(false);

/// Whether to trust all certificates (for self-signed / custom CA setups).
/// Checked dynamically by [_CertOverrides] when any HttpClient is created.
bool trustAllCerts = false;

/// Keeps iOS from freezing the app halfway through a token refresh, which
/// loses the new pair and signs the user out later (GH #501).
void _wireIosRefreshGuard() {
  const channel = MethodChannel('com.barnabas.absorb/background');
  ApiService.beginBackgroundWork = () async {
    try {
      return await channel.invokeMethod<int>('beginWork');
    } catch (_) {
      return null;
    }
  };
  ApiService.endBackgroundWork = (token) {
    channel.invokeMethod<void>('endWork', token).catchError((_) {});
  };
  ApiService.holdRefreshForNow = () {
    final player = AudioPlayerService();
    return player.isBackgrounded &&
        !player.isPlaying &&
        !CarPlayService().isConnected &&
        !EpisodeNotificationService.backgroundCheckRunning;
  };
}

/// Allows Dart's HTTP stack to trust user-installed / self-signed certificates.
/// Android's network_security_config.xml only covers the native layer; Dart's
/// BoringSSL ignores it, so we override badCertificateCallback globally.
/// Installed once at startup; checks [trustAllCerts] at HttpClient creation time
/// so that CachedNetworkImage / flutter_cache_manager pick up the setting.
class _CertOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    // Always install the callback so it works even for HttpClient instances
    // created before trustAllCerts is loaded from SharedPreferences.
    // flutter_cache_manager (CachedNetworkImage) caches its HttpClient, so
    // checking the flag at validation time (not creation time) is essential.
    client.badCertificateCallback = (_, __, ___) => trustAllCerts;
    return client;
  }
}

/// Enable or disable the global trust-all-certs override.
void applyTrustAllCerts(bool enabled) {
  trustAllCerts = enabled;
}

/// Global navigator key so non-widget code (e.g. app-icon shortcut handlers)
/// can push routes without needing a BuildContext.
final GlobalKey<NavigatorState> rootNavigatorKey =
    GlobalKey<NavigatorState>();

ThemeMode parseThemeMode(String value) {
  switch (value) {
    case 'light': return ThemeMode.light;
    case 'system': return ThemeMode.system;
    case 'oled': return ThemeMode.dark;
    default: return ThemeMode.dark;
  }
}

void applyThemeMode(String value) {
  themeNotifier.value = parseThemeMode(value);
  // Legacy 'oled' is now expressed as dark + flat background.
  if (value == 'oled') flatNotifier.value = true;
}

void applyFlatBackground(bool value) => flatNotifier.value = value;
void applyColorSource(String value) => colorSourceNotifier.value = value;
void applyManualSeed(int argb) => manualSeedNotifier.value = Color(argb);
void applyGradientIntensity(double value) => gradientIntensityNotifier.value = value;
void applyUseColorEverywhere(bool value) => useColorEverywhereNotifier.value = value;
void applyTrueCoverColors(bool value) => trueCoverColorsNotifier.value = value;

/// E-ink mode overrides the theme (light, flat, monochrome, no animations)
/// without touching the user's saved appearance settings. The notifier drives
/// the theme rebuild; PlayerSettings.einkMode is the cheap check for
/// non-widget code (socket gating, card backgrounds).
final ValueNotifier<bool> einkModeNotifier = ValueNotifier(false);
void applyEinkModeTheme(bool value) {
  PlayerSettings.einkMode = value;
  einkModeNotifier.value = value;
}

/// Push every appearance setting from storage into the notifiers that drive
/// the theme. The individual appliers above are called by the settings screen
/// as the user changes each one; this is for when the whole store is replaced
/// underneath a running app - a settings-sync pull or a restore - where
/// nothing has told the theme it moved.
Future<void> applyAppearanceFromPrefs() async {
  applyThemeMode(await PlayerSettings.getThemeMode());
  applyFlatBackground(await PlayerSettings.getFlatBackground());
  applyEinkModeTheme(await PlayerSettings.getEinkMode());
  // A TV has only the Expressive look.
  expressiveNotifier.value = AppPlatform.isTv ||
      (AppPlatform.isAndroid && await PlayerSettings.getMaterialExpressive());
  applyColorSource(await PlayerSettings.getColorSource());
  applyManualSeed(await PlayerSettings.getManualSeedColor());
  applyGradientIntensity(await PlayerSettings.getGradientIntensity());
  applyUseColorEverywhere(await PlayerSettings.getUseColorEverywhere());
  applyTrueCoverColors(await PlayerSettings.getTrueCoverColors());
  await applyOrientationLock();
}

/// Apply the saved rotation preference. When "lock portrait" is on the app is
/// pinned to portrait; otherwise all orientations are allowed (the default).
/// Safe to call any time the setting changes.
Future<void> applyOrientationLock() async {
  if (AppPlatform.lacksPhonePlugins) return;
  final lock = await PlayerSettings.getLockPortrait();
  await SystemChrome.setPreferredOrientations(lock
      ? const [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown]
      : const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
}

void main(List<String> args) async {
  // On Windows and Linux the single sign-on window draws its title bar with
  // a second run of main, handed these args. Without this, that run started
  // all of Absorb inside the sign-in window and the sign-in never finished.
  if (runWebViewTitleBarWidget(args)) return;
  if (!AppPlatform.isWeb) HttpOverrides.global = _CertOverrides();
  final widgetsBinding = WidgetsFlutterBinding.ensureInitialized();
  ReadListenSync.instance.start();
  WindowsMediaControls.instance.start();

  try {
    await FirebaseSyncService.instance.initialize();
  } catch (e) {
    debugPrint('[Main] Firebase init error: $e');
  }
  GDriveApiService.initConnectivity();
  GDriveScanNotificationService.init();
  BookOrbitApiService.placeReadingSpot = NarrationService.readingSpotSeconds;
  wireBoPasswordSession();
  unawaited(AppIconService.load());
  BookOrbitApiService.keptNarration = NarrationService.instance.localOverlay;
  ApiService.pageReadElsewhere = NarrationService.pageReadElsewhere;
  if (AppPlatform.isIOS) _wireIosRefreshGuard();
  unawaited(NarratedBooks.load().catchError((_) {}));
  final setupLinkStream = AppPlatform.lacksPhonePlugins ? null : AppLinks().uriLinkStream;

  // These calls use platform channels that require an Activity. When Android
  // Auto cold-starts the app for the MediaBrowserService, no Activity exists
  // and these calls can hang forever - blocking runApp() and freezing on the
  // splash screen. Wrap in try-catch with a timeout so we always reach runApp().
  if (!AppPlatform.lacksPhonePlugins) {
    try {
      FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);
    } catch (_) {}
  }

  // Run orientation lock, TV detection, and flavor detection in parallel.
  await Future.wait([
    () async {
      try {
        await applyOrientationLock().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }(),
    if (AppPlatform.isAndroid) ...[
      () async {
        try {
          final info = await DeviceInfoPlugin().androidInfo.timeout(const Duration(seconds: 2));
          AppPlatform.isTv = info.systemFeatures.contains('android.software.leanback');
        } catch (_) {}
      }(),
      () async {
        try {
          final pkg = await PackageInfo.fromPlatform();
          AppPlatform.isDevFlavor = pkg.packageName.endsWith('.dev');
        } catch (_) {}
      }(),
    ],
  ]);
  if (AppPlatform.isTv) {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
  }

  // Load saved theme preference so we render the correct theme immediately
  try {
    var savedTheme = await PlayerSettings.getThemeMode();
    // Migrate legacy OLED mode to dark + flat background.
    if (savedTheme == 'oled') {
      await PlayerSettings.setThemeMode('dark');
      await PlayerSettings.setFlatBackground(true);
      savedTheme = 'dark';
    }
    applyThemeMode(savedTheme);
    flatNotifier.value = await PlayerSettings.getFlatBackground();
    applyEinkModeTheme(await PlayerSettings.getEinkMode());
    // A TV has only the Expressive look.
    expressiveNotifier.value = AppPlatform.isTv ||
        (AppPlatform.isAndroid && await PlayerSettings.getMaterialExpressive());
    colorSourceNotifier.value = await PlayerSettings.getColorSource();
    manualSeedNotifier.value = Color(await PlayerSettings.getManualSeedColor());
    gradientIntensityNotifier.value = await PlayerSettings.getGradientIntensity();
    useColorEverywhereNotifier.value = await PlayerSettings.getUseColorEverywhere();
    trueCoverColorsNotifier.value = await PlayerSettings.getTrueCoverColors();
    final savedLang = await PlayerSettings.getLanguage();
    if (savedLang.isNotEmpty) localeNotifier.value = Locale(savedLang);
    snappyTransitionsNotifier.value = await PlayerSettings.getSnappyTransitions();
    classicWordingNotifier.value = await PlayerSettings.getClassicWording();
    PlayerSettings.showExplicitBadge = await PlayerSettings.getShowExplicitBadge();
    PlayerSettings.showEbookBadge = await PlayerSettings.getShowEbookBadge();
    PlayerSettings.mp3IndexSeeking = await PlayerSettings.getMp3IndexSeeking();
    PlayerSettings.coverSize = await PlayerSettings.getCoverSize();
    PlayerSettings.cardButtonFill = await PlayerSettings.getCardButtonFill();
    // Restore last cover seed color so the theme doesn't flash on startup
    {
      final seedInt = await PlayerSettings.getCoverSeedColor();
      if (seedInt != null) {
        final seedColor = Color(seedInt);
        coverSeedNotifier.value = seedColor;
      }
    }
  } catch (_) {}

  // Trust user-installed / self-signed certificates if the user opted in
  try {
    trustAllCerts = await PlayerSettings.getTrustAllCerts();
  } catch (_) {}

  // Capture Flutter framework errors (widget build failures, etc.)
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    LogService().log('[CRASH] FlutterError: ${details.exceptionAsString()}\n${details.stack}');
  };

  // Capture unhandled Dart exceptions (async errors, null dereferences, etc.)
  PlatformDispatcher.instance.onError = (error, stack) {
    LogService().log('[CRASH] Unhandled: $error\n$stack');
    return true;
  };

  // Cap decoded image cache so large cloud book covers don't bloat RSS and
  // trigger Android low-memory kills.
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  PaintingBinding.instance.imageCache.maximumSize = 150;

  // Remove native splash — Flutter will render the AuthGate splash immediately
  if (!AppPlatform.lacksPhonePlugins) {
    try {
      FlutterNativeSplash.remove();
    } catch (_) {}
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthProvider()),
        ChangeNotifierProxyProvider<AuthProvider, LibraryProvider>(
          create: (_) => LibraryProvider(),
          update: (_, auth, lib) => lib!..updateAuth(auth),
        ),
      ],
      child: AbsorbApp(setupLinkStream: setupLinkStream),
    ),
  );
}

class AbsorbApp extends StatelessWidget {
  final Stream<Uri>? setupLinkStream;

  const AbsorbApp({super.key, this.setupLinkStream});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        themeNotifier,
        flatNotifier,
        localeNotifier,
        coverSeedNotifier,
        trueCoverColorsNotifier,
        classicWordingNotifier,
        colorSourceNotifier,
        manualSeedNotifier,
        gradientIntensityNotifier,
        useColorEverywhereNotifier,
        einkModeNotifier,
      ]),
      builder: (context, _) {
        final isEink = einkModeNotifier.value;
        final currentMode = isEink ? ThemeMode.light : themeNotifier.value;
        final isFlat = flatNotifier.value || isEink;
        final overrideLocale = localeNotifier.value;
        // Japanese shares many codepoints with Chinese (Han unification) but
        // draws some kanji differently. Flutter on Android doesn't hint the
        // text engine per locale, so it falls back to Chinese glyph shapes.
        // When the app is running in Japanese, prepend a bundled Japanese font
        // so kanji render with the right shapes. Other languages are untouched.
        final isJapanese =
            (overrideLocale ?? WidgetsBinding.instance.platformDispatcher.locale)
                .languageCode == 'ja';
        // Devanagari (Hindi/Marathi book titles, authors, chapter names) is
        // always in the fallback chain: many Android builds ship no complete
        // Devanagari face (missing conjuncts), so we bundle Noto ones and
        // keep them last so the platform font is preferred when complete.
        final fontFallback = isJapanese
            ? const ['NotoSansJP', 'NotoSansDevanagari']
            : const ['NotoSansDevanagari'];
        final isManual = colorSourceNotifier.value == 'manual';

        // Set system chrome to match active theme
        final isDark = currentMode == ThemeMode.dark ||
            (currentMode == ThemeMode.system &&
                WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                    Brightness.dark);
        SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
          systemNavigationBarColor: isDark
              ? Colors.black
              : (isFlat ? Colors.white : const Color(0xFFF5F5F5)),
          systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        ));

        const defaultSeed = Color(0xFF7C6FBF); // deep muted purple
        final seedColor = isManual
            ? manualSeedNotifier.value
            : (coverSeedNotifier.value ?? defaultSeed);

        // Manual presets use the vibrant variant so the app color closely
        // matches the chosen swatch. Flat mode also goes vibrant: with the
        // gradient glow gone, the accent color is the only place color shows,
        // so it needs to pop. Dynamic + non-flat keeps the softer default.
        // True cover colors keeps the main color close to the cover.
        final variant = (isManual || isFlat)
            ? DynamicSchemeVariant.vibrant
            : DynamicSchemeVariant.tonalSpot;
        final trueCover = !isManual && trueCoverColorsNotifier.value && coverSeedNotifier.value != null;

        ColorScheme darkScheme = isManual
            ? manualColorScheme(seedColor, Brightness.dark)
            : ColorScheme.fromSeed(
                seedColor: seedColor,
                brightness: Brightness.dark,
                dynamicSchemeVariant: variant,
              );

        if (trueCover) darkScheme = trueCoverScheme(seedColor, darkScheme);

        // Keep dark surfaces neutral so cards/sheets match the scaffold and
        // app bars; the seed color shows through the gradient glow and accents,
        // not tinted surfaces (tinted dark surfaces read as muddy/mismatched).
        // Flat goes pure black so OLED pixels turn fully off.
        darkScheme = darkScheme.copyWith(
          surface: isFlat ? Colors.black : const Color(0xFF0E0E0E),
          surfaceContainerLowest: isFlat ? Colors.black : const Color(0xFF0A0A0A),
          surfaceContainerLow: isFlat ? Colors.black : const Color(0xFF141414),
          surfaceContainer: isFlat ? const Color(0xFF050505) : const Color(0xFF181818),
          surfaceContainerHigh: isFlat ? const Color(0xFF0A0A0A) : const Color(0xFF1E1E1E),
          surfaceContainerHighest: isFlat ? const Color(0xFF0F0F0F) : const Color(0xFF242424),
        );

        ColorScheme lightScheme = isManual
            ? manualColorScheme(seedColor, Brightness.light)
            : ColorScheme.fromSeed(
                seedColor: seedColor,
                brightness: Brightness.light,
                dynamicSchemeVariant: variant,
              );

        if (trueCover) lightScheme = trueCoverScheme(seedColor, lightScheme);

        // Same idea in light: neutral surfaces, color from the glow + accents.
        // Flat goes clean white.
        lightScheme = lightScheme.copyWith(
          surface: isFlat ? Colors.white : const Color(0xFFF6F6F6),
          surfaceContainerLowest: Colors.white,
          surfaceContainerLow: isFlat ? Colors.white : const Color(0xFFF1F1F1),
          surfaceContainer: isFlat ? const Color(0xFFF7F7F7) : const Color(0xFFECECEC),
          surfaceContainerHigh: isFlat ? const Color(0xFFF2F2F2) : const Color(0xFFE6E6E6),
          surfaceContainerHighest: isFlat ? const Color(0xFFEDEDED) : const Color(0xFFE0E0E0),
        );

        // E-ink panels dither mid greys into visible noise, so the light
        // scheme goes monochrome high-contrast: black ink on white paper, and
        // the color accents (which would render as grey anyway) become black.
        if (isEink) {
          lightScheme = lightScheme.copyWith(
            primary: Colors.black,
            onPrimary: Colors.white,
            primaryContainer: Colors.white,
            onPrimaryContainer: Colors.black,
            secondary: Colors.black,
            onSecondary: Colors.white,
            // Selected chips/segments paint secondaryContainer - near-white
            // reads as "nothing selected" on e-ink, so selection goes solid
            // black with white text.
            secondaryContainer: Colors.black,
            onSecondaryContainer: Colors.white,
            tertiary: Colors.black,
            onTertiary: Colors.white,
            tertiaryContainer: const Color(0xFFEFEFEF),
            onTertiaryContainer: Colors.black,
            onSurface: Colors.black,
            onSurfaceVariant: Colors.black,
            outline: Colors.black,
            outlineVariant: Colors.black54,
            surfaceTint: Colors.transparent,
            inverseSurface: Colors.black,
            onInverseSurface: Colors.white,
            inversePrimary: Colors.white,
          );
        }

            final pageTransition = isEink
                ? const PageTransitionsTheme(
                    builders: {
                      TargetPlatform.android: _InstantPageTransitionsBuilder(),
                      TargetPlatform.iOS: _InstantPageTransitionsBuilder(),
                    },
                  )
                : const PageTransitionsTheme(
                    builders: {
                      TargetPlatform.android: CupertinoPageTransitionsBuilder(),
                      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
                    },
                  );

            // Themes are built as locals so the resolved TextTheme can be
            // patched afterwards: Material 3's default typography adds
            // letterSpacing to every body/title/label style, which splits
            // Devanagari matras apart in Hindi text (see
            // devanagariSafeTextTheme). Patching the resolved theme keeps
            // the font fallbacks ThemeData already applied from
            // fontFamilyFallback.
            final lightThemeBase = ThemeData(
              useMaterial3: true,
              colorScheme: lightScheme,
              fontFamilyFallback: fontFallback,
              scaffoldBackgroundColor: lightScheme.surface,
              // Ink ripples ghost on e-ink, so touch feedback goes silent.
              splashFactory: isEink ? NoSplash.splashFactory : null,
              highlightColor: isEink ? Colors.transparent : null,
              cardTheme: CardThemeData(
                color: lightScheme.surfaceContainerHigh,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  // Near-white surfaces blend together on e-ink; a hairline
                  // keeps cards readable as cards.
                  side: isEink
                      ? const BorderSide(color: Colors.black38)
                      : BorderSide.none,
                ),
              ),
              navigationBarTheme: NavigationBarThemeData(
                backgroundColor: lightScheme.surface,
                // E-ink: a solid black pill with a white icon beats a 15%
                // tint that dithers away.
                indicatorColor: isEink
                    ? Colors.black
                    : lightScheme.primary.withValues(alpha: 0.15),
                iconTheme: isEink
                    ? WidgetStateProperty.resolveWith(
                        (states) => IconThemeData(
                          color: states.contains(WidgetState.selected)
                              ? Colors.white
                              : Colors.black,
                        ),
                      )
                    // The selected tab wears the app's color.
                    : WidgetStateProperty.resolveWith(
                        (states) => IconThemeData(
                          size: 24,
                          color: states.contains(WidgetState.selected)
                              ? lightScheme.primary
                              : lightScheme.onSurfaceVariant,
                        ),
                      ),
                labelTextStyle: WidgetStatePropertyAll(
                  TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: lightScheme.onSurfaceVariant,
                  ),
                ),
              ),
              appBarTheme: AppBarTheme(
                backgroundColor: lightScheme.surface,
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
              ),
              searchBarTheme: SearchBarThemeData(
                backgroundColor: WidgetStatePropertyAll(
                  lightScheme.surfaceContainerHigh,
                ),
                elevation: const WidgetStatePropertyAll(0),
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              bottomSheetTheme: BottomSheetThemeData(
                backgroundColor: lightScheme.surfaceContainerLow,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
                constraints: AppPlatform.lacksPhonePlugins
                    ? const BoxConstraints(maxWidth: 640)
                    : null,
              ),
              snackBarTheme: SnackBarThemeData(
                backgroundColor: lightScheme.inverseSurface,
                contentTextStyle: TextStyle(color: lightScheme.onInverseSurface),
                actionTextColor: lightScheme.inversePrimary,
                behavior: SnackBarBehavior.floating,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              pageTransitionsTheme: pageTransition,
            );
            final lightTheme = lightThemeBase.copyWith(
              textTheme: devanagariSafeTextTheme(lightThemeBase.textTheme, fontFallback),
            );
            final darkThemeBase = ThemeData(
              useMaterial3: true,
              colorScheme: darkScheme,
              fontFamilyFallback: fontFallback,
              scaffoldBackgroundColor: isFlat ? Colors.black : const Color(0xFF0E0E0E),
              cardTheme: CardThemeData(
                color: darkScheme.surfaceContainerHigh,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              navigationBarTheme: NavigationBarThemeData(
                backgroundColor: isFlat ? Colors.black : const Color(0xFF0E0E0E),
                indicatorColor: darkScheme.primary.withValues(alpha: 0.15),
                iconTheme: WidgetStateProperty.resolveWith(
                  (states) => IconThemeData(
                    size: 24,
                    color: states.contains(WidgetState.selected)
                        ? darkScheme.primary
                        : darkScheme.onSurfaceVariant,
                  ),
                ),
                labelTextStyle: WidgetStatePropertyAll(
                  TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: darkScheme.onSurfaceVariant,
                  ),
                ),
              ),
              appBarTheme: AppBarTheme(
                backgroundColor: isFlat ? Colors.black : const Color(0xFF0E0E0E),
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
              ),
              searchBarTheme: SearchBarThemeData(
                backgroundColor: WidgetStatePropertyAll(
                  darkScheme.surfaceContainerHigh,
                ),
                elevation: const WidgetStatePropertyAll(0),
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              bottomSheetTheme: BottomSheetThemeData(
                backgroundColor: isFlat ? Colors.black : const Color(0xFF1A1A1A),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
                constraints: AppPlatform.lacksPhonePlugins
                    ? const BoxConstraints(maxWidth: 640)
                    : null,
              ),
              snackBarTheme: SnackBarThemeData(
                backgroundColor: darkScheme.surfaceContainerHighest,
                contentTextStyle: TextStyle(color: darkScheme.onSurface),
                actionTextColor: darkScheme.primary,
                behavior: SnackBarBehavior.floating,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              pageTransitionsTheme: pageTransition,
            );
            final darkTheme = darkThemeBase.copyWith(
              textTheme: devanagariSafeTextTheme(darkThemeBase.textTheme, fontFallback),
            );


            return MaterialApp(
              navigatorKey: rootNavigatorKey,
              title: 'Absorb+',
              debugShowCheckedModeBanner: false,
              scrollBehavior:
                  AppPlatform.lacksPhonePlugins ? const _AppScrollBehavior() : null,
              builder: AppPlatform.isTv
                  ? (context, child) {
                      final theme = Theme.of(context);
                      return MediaQuery(
                        data: MediaQuery.of(context).copyWith(navigationMode: NavigationMode.directional),
                        child: Theme(
                          data: theme.copyWith(focusColor: theme.colorScheme.onSurface.withValues(alpha: 0.32)),
                          // The ring over everything shows where the remote is
                          // on every standard control, sheets and dialogs too.
                          // In the corner window it shows only the cover;
                          // the app stays as it was underneath.
                          child: ValueListenableBuilder<bool>(
                            valueListenable: TvPip.inPip,
                            builder: (context, pip, _) => Stack(children: [
                              Offstage(offstage: pip, child: TickerMode(enabled: !pip, child: child!)),
                              if (!pip) const TvFocusRing(),
                              if (pip) const Positioned.fill(child: TvPipView()),
                            ]),
                          ),
                        ),
                      );
                    }
                  : AppPlatform.isDevFlavor
                  ? (context, child) => Stack(
                      children: [
                        child!,
                        Positioned(
                          top: MediaQuery.of(context).padding.top + 6,
                          right: 10,
                          child: IgnorePointer(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: const Color(0xFFE65100).withValues(alpha: 0.92),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: const Text(
                                'DEV',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.2,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    )
                  : null,
              locale: overrideLocale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              localeResolutionCallback: (locale, supportedLocales) {
                if (locale != null) {
                  for (final supported in supportedLocales) {
                    if (supported.languageCode == locale.languageCode) {
                      return supported;
                    }
                  }
                }
                return const Locale('en');
              },
              themeMode: currentMode,
              theme: lightTheme,
              darkTheme: darkTheme,
              home: AuthGate(setupLinkStream: setupLinkStream),
            );
      },
    );
  }
}

class AuthGate extends StatefulWidget {
  final Stream<Uri>? setupLinkStream;

  const AuthGate({super.key, this.setupLinkStream});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  static const _backupIntentChannel = MethodChannel('com.aksgon.myabsorb/backup_intent');
  StreamSubscription<Uri>? _setupLinkSubscription;
  Uri? _pendingSetupLink;
  Uri? _activeSetupLink;
  String? _pendingBackupJson;
  String? _pendingMediaPath;
  bool _awaitingInitialMedia = false;
  bool _handlingBackupRestore = false;
  bool _handlingMediaImport = false;
  bool _servicesReady = false;
  bool _handlingSetupLink = false;

  @override
  void initState() {
    super.initState();
    _setupLinkSubscription = widget.setupLinkStream?.listen(
      _queueSetupLink,
      onError: (_) {},
    );
    if (!AppPlatform.lacksPhonePlugins) {
      _backupIntentChannel.setMethodCallHandler((call) async {
        if (call.method == 'onBackupContent' && call.arguments is String) {
          _queueBackupJson(call.arguments as String);
        } else if (call.method == 'onMediaFile' && call.arguments is String) {
          _queueMediaFile(call.arguments as String);
        }
      });
    }
    _initServices();
  }

  void _queueBackupJson(String jsonStr) {
    _pendingBackupJson = jsonStr;
    _tryHandlePendingBackup();
  }

  void _queueMediaFile(String path) {
    if (mounted) setState(() => _pendingMediaPath = path);
    _tryHandlePendingMedia();
  }

  void _tryHandlePendingMedia() {
    final path = _pendingMediaPath;
    if (!_servicesReady || _handlingMediaImport || path == null || !mounted) {
      return;
    }
    if (mounted) {
      setState(() {
        _pendingMediaPath = null;
        _handlingMediaImport = true;
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await _handleImportedMediaFile(path);
      } finally {
        if (mounted) setState(() => _handlingMediaImport = false);
        if (_pendingMediaPath != null) _tryHandlePendingMedia();
      }
    });
  }

  Future<void> _handleImportedMediaFile(String path) async {
    if (!mounted) return;
    final fileName = path.split(Platform.pathSeparator).last;
    final dialogCtx = rootNavigatorKey.currentContext ?? context;
    // Show non-dismissible loading dialog while the file is being added.
    var loadingOpen = true;
    void closeLoading() {
      if (loadingOpen && dialogCtx.mounted) {
        loadingOpen = false;
        Navigator.of(dialogCtx, rootNavigator: true).pop();
      }
    }
    unawaited(showDialog<void>(
      context: dialogCtx,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const AdaptiveSpinner(),
              const SizedBox(width: 16),
              Expanded(child: Text('Opening "$fileName"...')),
            ],
          ),
        ),
      ),
    ));
    try {
      final lib = await LocalLibraryService.instance.addLocalFiles(
        filePaths: [path],
        libraryName: 'Local Books',
      );
      final libId = lib['id']?.toString();
      final libName = lib['name']?.toString() ?? 'Local Books';
      String? itemId;
      if (libId != null && libId.isNotEmpty) {
        final books = await LocalLibraryService.instance.getLocalBooks(libId);
        final expectedId = 'local_${path.hashCode.abs()}';
        for (final b in books) {
          if (b['id'] == expectedId) {
            itemId = expectedId;
            break;
          }
          final media = b['media'] as Map<String, dynamic>?;
          final ebook = media?['ebookFile'] as Map<String, dynamic>?;
          final tracks = media?['tracks'] as List<dynamic>?;
          final matchesEbook = ebook?['ino'] == path;
          final matchesTrack = tracks != null &&
              tracks.any((t) => t is Map && t['localPath'] == path);
          if (matchesEbook || matchesTrack) {
            itemId = b['id']?.toString();
            break;
          }
        }
        // Fall back: match by (basename, fileSize) in case the file was
        // deduplicated and the imported path differs from the stored path
        // (e.g. the ACTION_VIEW copy in filesDir/local_imports vs the
        // original picked file).
        if (itemId == null) {
          try {
            final importedBasename = path.split(Platform.pathSeparator).last;
            final importedSize = await File(path).length();
            for (final b in books) {
              final media = b['media'] as Map<String, dynamic>?;
              final tracks = media?['tracks'] as List<dynamic>?;
              if (tracks != null) {
                for (final t in tracks) {
                  if (t is Map) {
                    final meta = t['metadata'] as Map?;
                    if (meta?['filename'] == importedBasename &&
                        meta?['size'] == importedSize) {
                      itemId = b['id']?.toString();
                      break;
                    }
                  }
                }
              }
              if (itemId != null) break;
              final ebookFile = media?['ebookFile'] as Map<String, dynamic>?;
              if (ebookFile != null) {
                final meta = ebookFile['metadata'] as Map?;
                if (meta?['filename'] == importedBasename &&
                    meta?['size'] == importedSize) {
                  itemId = b['id']?.toString();
                  break;
                }
              }
            }
          } catch (_) {}
        }
      }
      LocalLibraryService.onLocalLibrariesUpdated?.call();
      if (!mounted) return;
      final libProvider = context.read<LibraryProvider>();
      await libProvider.loadLibraries();
      if (libId != null && libId.isNotEmpty) {
        await libProvider.selectLibrary(libId);
      }
      closeLoading();
      if (!mounted) return;
      showOverlayToast(
        context,
        'Added "$fileName" to $libName',
        icon: Icons.library_add_check_rounded,
      );
      if (itemId != null && itemId.isNotEmpty) {
        final detailCtx = rootNavigatorKey.currentContext ?? context;
        if (detailCtx.mounted) {
          showBookDetailSheet(detailCtx, itemId);
        }
      }
    } catch (e) {
      debugPrint('[MediaImport] Failed to add opened file to local library: $e');
    } finally {
      closeLoading();
    }
  }

  void _tryHandlePendingBackup() {
    final jsonStr = _pendingBackupJson;
    if (!_servicesReady || _handlingBackupRestore || jsonStr == null || !mounted) {
      return;
    }
    _pendingBackupJson = null;
    _handlingBackupRestore = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await _handleBackupJson(jsonStr);
      } finally {
        _handlingBackupRestore = false;
        if (_pendingBackupJson != null) _tryHandlePendingBackup();
      }
    });
  }

  Future<void> _handleBackupJson(String jsonStr) async {
    if (!mounted) return;
    final l = AppLocalizations.of(context)!;
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(jsonStr);
      if (decoded is! Map<String, dynamic> || decoded['version'] == null) {
        showOverlayToast(context, l.invalidBackupFile,
            icon: Icons.error_outline_rounded);
        return;
      }
      data = decoded;
    } catch (_) {
      showOverlayToast(context, l.invalidBackupFile,
          icon: Icons.error_outline_rounded);
      return;
    }

    final dialogCtx = rootNavigatorKey.currentContext ?? context;
    if (!dialogCtx.mounted) return;

    final confirmed = await showRestoreBackupDialog(dialogCtx, data);
    if (confirmed != true || !mounted) return;

    try {
      await applyRestoredBackupData(context, data);
      if (!mounted) return;

      final accounts = UserAccountService().accounts;
      final auth = context.read<AuthProvider>();
      final hasRestoredAbsOrBo = BackupService.describeAccounts(
        data['accounts'] as List<dynamic>?,
      ).isNotEmpty;
      if (hasRestoredAbsOrBo && !auth.isAuthenticated && accounts.isNotEmpty) {
        final target = accounts.firstWhere(
          (a) => !BackupService.isDirectCloudAccount(a),
          orElse: () => accounts.first,
        );
        await auth.switchToAccount(target);
      }
      if (mounted) {
        showOverlayToast(context, l.settingsRestoredSuccessfully,
            icon: Icons.check_circle_outline_rounded);
      }
    } catch (e) {
      if (mounted) {
        showOverlayToast(context, l.restoreFailed(e.toString()),
            icon: Icons.error_outline_rounded);
      }
    }
  }

  @override
  void dispose() {
    _setupLinkSubscription?.cancel();
    super.dispose();
  }

  void _queueSetupLink(Uri uri) {
    final path = uri.path.toLowerCase();
    if (path.endsWith('.absorb')) {
      if (uri.scheme == 'file') {
        unawaited(File.fromUri(uri).readAsString().then((text) {
          _queueBackupJson(text);
        }).catchError((_) {}));
      }
      return;
    }
    if (path.endsWith('.m4b') ||
        path.endsWith('.mp3') ||
        path.endsWith('.m4a') ||
        uri.scheme == 'content' ||
        uri.scheme == 'file') {
      unawaited(GDriveApiService.playDirectAudioFile(uri).then((item) {
        if (item != null) {
          final media = item['media'] as Map<String, dynamic>?;
          final meta = media?['metadata'] as Map<String, dynamic>?;
          final api = GDriveApiService(baseUrl: 'gdrive://local', token: '');
          AudioPlayerService().playItem(
            api: api,
            itemId: item['id'] as String,
            title: meta?['title'] as String? ?? 'Audiobook',
            author: meta?['authorName'] as String? ?? 'Unknown Author',
            coverUrl: media?['coverPath'] as String?,
            totalDuration: (media?['duration'] as num?)?.toDouble() ?? 0.0,
            chapters: (media?['chapters'] as List<dynamic>?) ?? const [],
            fromUi: true,
          );
        }
      }));
      return;
    }
    if (TvPairLink.isTvLink(uri)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openTvLink(uri));
      return;
    }
    if (!SetupLinkService.isSetupLink(uri)) return;
    if (_pendingSetupLink == uri || _activeSetupLink == uri) return;
    _pendingSetupLink = uri;
    _tryHandleSetupLink();
  }

  void _tryHandleSetupLink() {
    final link = _pendingSetupLink;
    if (!_servicesReady ||
        _handlingSetupLink ||
        link == null ||
        !mounted ||
        context.read<AuthProvider>().isLoading) {
      return;
    }

    _pendingSetupLink = null;
    _activeSetupLink = link;
    _handlingSetupLink = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _handleSetupLink(link);
      _activeSetupLink = null;
      _handlingSetupLink = false;
      _tryHandleSetupLink();
    });
  }

  Future<void> _handleSetupLink(Uri link) async {
    await handleSetupLinkLogin(context, link);
  }

  /// A TV's QR code, passed on by its page: sign that TV in to this account.
  void _openTvLink(Uri uri) {
    if (!mounted) return;
    final link = TvPairLink.parse(uri);
    final l = AppLocalizations.of(context)!;
    if (link == null) {
      showOverlayToast(context, l.setupLinkInvalid, icon: Icons.error_outline_rounded);
      return;
    }
    if (!context.read<AuthProvider>().isAuthenticated) {
      showOverlayToast(context, l.signInTvNotSignedIn, icon: Icons.tv_off_rounded);
      return;
    }
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(builder: (_) => SignInTvScreen(link: link)),
    );
  }

  Future<void> _initServices() async {
    // Load device info before log service so the log header has the real
    // app version and device model instead of fallback values.
    await ApiService.initVersion();
    try {
      if (AppPlatform.isAndroid) {
        final info = await DeviceInfoPlugin().androidInfo;
        ApiService.deviceManufacturer = info.manufacturer;
        ApiService.deviceModel = info.model;
        ApiService.deviceSdkInt = info.version.sdkInt;
        AppPlatform.isTv = info.systemFeatures.contains('android.software.leanback');
      } else if (AppPlatform.isIOS) {
        final info = await DeviceInfoPlugin().iosInfo;
        ApiService.deviceManufacturer = 'Apple';
        ApiService.deviceModel = info.utsname.machine;
      }
    } catch (_) {}

    // Initialize log service early so all debugPrint calls are captured in the
    // log file. This is critical for diagnosing startup freezes in production.
    try {
      await BetaLoggingNotice.applyDefault(ApiService.appVersionFull);
    } catch (_) {}
    try {
      final loggingEnabled = await PlayerSettings.getLoggingEnabled();
      await LogService().init(loggingEnabled);
    } catch (_) {}

    final sw = Stopwatch()..start();
    debugPrint('[Init] _initServices started');

    // Initialize user account scope FIRST so all ScopedPrefs reads use the
    // correct scoped keys. Without this, settings read before init() would
    // fall back to un-scoped keys and appear as defaults.
    await UserAccountService().init();

    // One-time migration: copy any settings that were written under unscoped
    // keys (before scope was active) to the current user's scoped keys.
    await ScopedPrefs.migrateToScope();

    // Reload settings that were read in main() before scope was active
    var scopedTheme = await PlayerSettings.getThemeMode();
    if (scopedTheme == 'oled') {
      await PlayerSettings.setThemeMode('dark');
      await PlayerSettings.setFlatBackground(true);
      scopedTheme = 'dark';
    }
    applyThemeMode(scopedTheme);
    flatNotifier.value = await PlayerSettings.getFlatBackground();
    applyEinkModeTheme(await PlayerSettings.getEinkMode());
    // A TV has only the Expressive look.
    expressiveNotifier.value = AppPlatform.isTv ||
        (AppPlatform.isAndroid && await PlayerSettings.getMaterialExpressive());
    colorSourceNotifier.value = await PlayerSettings.getColorSource();
    manualSeedNotifier.value = Color(await PlayerSettings.getManualSeedColor());
    gradientIntensityNotifier.value = await PlayerSettings.getGradientIntensity();
    useColorEverywhereNotifier.value = await PlayerSettings.getUseColorEverywhere();
    trueCoverColorsNotifier.value = await PlayerSettings.getTrueCoverColors();
    snappyTransitionsNotifier.value = await PlayerSettings.getSnappyTransitions();
    classicWordingNotifier.value = await PlayerSettings.getClassicWording();
    PlayerSettings.showExplicitBadge = await PlayerSettings.getShowExplicitBadge();
    PlayerSettings.showEbookBadge = await PlayerSettings.getShowEbookBadge();
    PlayerSettings.mp3IndexSeeking = await PlayerSettings.getMp3IndexSeeking();
    PlayerSettings.coverSize = await PlayerSettings.getCoverSize();
    PlayerSettings.cardButtonFill = await PlayerSettings.getCardButtonFill();
    // Rotation lock: main() applied it before scope was active, so that pass
    // read the never-written unscoped key and always came up unlocked. The
    // timeout matters: on a headless boot (Android Auto bind) there is no
    // activity, the orientation channel never answers, and a bare await here
    // wedges the entire init - the browse tree never builds.
    try {
      await applyOrientationLock().timeout(const Duration(seconds: 2));
    } catch (_) {}
    // Background new-episode notifications: re-register the periodic job
    // (self-healing after OEM kills) and wire up notification taps.
    // A TV skips the phone-only extras below: episode alerts, the
    // notification prompt, casting, Android Auto, home screen widgets and
    // app icon shortcuts. Nothing on it would use them.
    if (!AppPlatform.lacksPhonePlugins && !AppPlatform.isTv) {
      EpisodeNotificationService.syncRegistration();
      EpisodeNotificationService.initTapHandling();
    }
    // Restore cover seed color
    {
      final seedInt = await PlayerSettings.getCoverSeedColor();
      if (seedInt != null) {
        coverSeedNotifier.value = Color(seedInt);
      }
    }

    // Start auth restoration immediately — it doesn't depend on audio/cast/
    // download services and must not be blocked by a hanging service init.
    if (mounted) {
      context.read<AuthProvider>().tryRestoreSession();
    }

    // Check for cold-start intent media/backup BEFORE heavy service init so
    // the local-book loading overlay renders from frame 1 without blocking on
    // large file copies on the Android UI thread.
    if (!AppPlatform.lacksPhonePlugins) {
      try {
        final hasMedia = await _backupIntentChannel
            .invokeMethod<bool>('hasInitialMediaIntent') ?? false;
        if (hasMedia && mounted) {
          setState(() => _awaitingInitialMedia = true);
        }
        final initialBackup = await _backupIntentChannel
            .invokeMethod<String>('getInitialBackupContent');
        if (initialBackup != null && initialBackup.isNotEmpty) {
          _pendingBackupJson = initialBackup;
        }
        unawaited(() async {
          try {
            final initialMedia = await _backupIntentChannel
                .invokeMethod<String>('getInitialMediaFile');
            if (!mounted) return;
            setState(() {
              _awaitingInitialMedia = false;
              if (initialMedia != null && initialMedia.isNotEmpty) {
                _pendingMediaPath = initialMedia;
              }
            });
            _tryHandlePendingMedia();
          } catch (_) {
            if (mounted) setState(() => _awaitingInitialMedia = false);
          }
        }());
      } catch (_) {}
    }

    // Migrate old auto-play booleans → unified queueMode (one-time, no-op after first run)
    debugPrint('[Init] migrateQueueMode... (${sw.elapsedMilliseconds}ms)');
    await PlayerSettings.migrateQueueMode();
    // Migrate unified queueMode → per-type book/podcast modes (one-time)
    await PlayerSettings.migrateBookPodcastQueueMode();

    // Generate persistent device ID for server identification
    debugPrint('[Init] device ID... (${sw.elapsedMilliseconds}ms)');
    await ApiService.initDeviceId();

    // Downloads must be loaded before the audio handler so getChildren()
    // can serve the Android Auto browse tree immediately.
    if (!AppPlatform.lacksPhonePlugins) {
      debugPrint('[Init] DownloadService... (${sw.elapsedMilliseconds}ms)');
      try {
        await DownloadService().init().timeout(const Duration(seconds: 8));
      } catch (e) {
        debugPrint('[Init] DownloadService.init timed out or failed: $e');
      }
      debugPrint('[Init] DownloadService done (${sw.elapsedMilliseconds}ms)');
    }

    // Timeout guards against AudioService.init() hanging when Android killed
    // the app process but kept the MediaBrowserService alive.
    debugPrint('[Init] AudioPlayerService... (${sw.elapsedMilliseconds}ms)');
    try {
      await AudioPlayerService.init().timeout(const Duration(seconds: 8));
    } catch (e) {
      debugPrint('[Init] AudioPlayerService.init timed out or failed: $e');
    }
    // Route cold-start play() calls (headphones / lock screen tap before
    // the UI has bootstrapped the current item) through the existing
    // home-widget restore path. Registered as a static callback to avoid a
    // circular import between AudioPlayerService and HomeWidgetService.
    if (!AppPlatform.lacksPhonePlugins) {
      AudioPlayerService.onColdStartPlayRequested =
          HomeWidgetService().resumeLastPlayedIfAvailable;
      // A headset press may have cold-launched this process into the background
      // with the native core already playing - adopt that audio now rather than
      // leaving the lock screen blank until the next press.
      unawaited(AudioPlayerService().adoptBackgroundEngineIfRunning());
    }
    debugPrint('[Init] AudioPlayerService done (${sw.elapsedMilliseconds}ms)');

    // Non-critical: notification permission prompt does not gate any UI.
    if (!AppPlatform.lacksPhonePlugins && !AppPlatform.isTv) {
      unawaited(Future(() async {
        try {
          await Permission.notification.request();
        } catch (e) {
          debugPrint('[Init] Permission request failed: $e');
        }
      }));
    }

    // Non-critical: Chromecast discovery runs in the background.
    if (AppPlatform.isAndroid && !AppPlatform.isTv) {
      unawaited(Future(() async {
        try {
          await ChromecastService().init();
        } catch (e) {
          debugPrint('[Init] Chromecast init failed: $e');
        }
      }));
    }

    // Initialize download tracker and progress sync
    debugPrint('[Init] remaining services... (${sw.elapsedMilliseconds}ms)');
    try {
      await ProgressSyncService().init();
      // A killed stream can leave unsynced listening in the streaming buffer;
      // fold it into the offline ledger so the normal flush ships it.
      await ProgressSyncService().migrateOrphanStreamingTime();
      await LocalSessionService().init();
      unawaited(NotificationCover.init());
      // Non-critical: equalizer setup does not block audio playback.
      if (!AppPlatform.lacksPhonePlugins) unawaited(Future(() async { try { await EqualizerService().init(); } catch (_) {} }));
      await SleepTimerService().loadAutoSleepSettings();
      // Non-critical: settings sync can proceed in the background.
      unawaited(Future(() async { try { await SettingsSyncService().startIfEnabled(); } catch (_) {} }));
      unawaited(SettingsSyncService().onAppForegrounded());
      if (AppPlatform.isAndroid && !AppPlatform.isTv) {
        // Pre-populate Android Auto browse tree in background.
        Future.microtask(() => AndroidAutoService().refresh());
      }
      if (AppPlatform.isIOS) {
        // Initialize CarPlay browse tree.
        CarPlayService().init();
      }
      if (AppPlatform.isMobile && !AppPlatform.isTv) {
        // Non-critical: homescreen widget setup does not block the UI.
        unawaited(Future(() async { try { await HomeWidgetService().init(); } catch (_) {} }));
      }
      if (AppPlatform.isIOS) {
        // Siri requests wait on this; a Siri launch reaches it headless.
        await SiriService().init();
      }
      // App-icon long-press shortcuts. On Android the service registers
      // dynamic shortcuts + handler; on iOS it only wires the handler since
      // shortcut items themselves are declared statically in Info.plist
      // (so we get real UIKit system icon types like `.play`, `.search`).
      // Depends on AudioPlayerService + HomeWidgetService so they're ready
      // when the shortcut handler fires.
      if (!AppPlatform.lacksPhonePlugins && !AppPlatform.isTv) await QuickActionsService().init();
    } catch (e) {
      debugPrint('[Init] Service init failed: $e');
    }
    debugPrint('[Init] _initServices complete (${sw.elapsedMilliseconds}ms)');
    _servicesReady = true;
    _tryHandleSetupLink();
    _tryHandlePendingBackup();
    _tryHandlePendingMedia();
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthProvider>();
    if (!auth.isLoading && _pendingSetupLink != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryHandleSetupLink());
    }

    if (auth.isLoading) {
      return const AuthLoadingScreen();
    }

    if (AppPlatform.isTv) {
      return auth.isAuthenticated
          ? TvShell(key: ValueKey(UserAccountService().activeScopeKey))
          : const TvPairScreen();
    }

    Widget child;
    if (auth.isAuthenticated || auth.isSignedOut) {
      child = AppShell(
        key: ValueKey(UserAccountService().activeScopeKey),
        startOnAbsorbing: auth.startOnAbsorbingAfterAccountChange,
        startOnLibrary: auth.startOnLibraryAfterLogin,
      );
    } else {
      child = const LoginScreen();
    }

    // Always wrap in a Stack so the _LocalBookLoadingOverlay can appear without
    // unmounting AppShell (which would reset it to the Absorbing tab).  The
    // overlay is simply hidden (not in the tree) when no import is in progress.
    return Stack(
      children: [
        child,
        if (_awaitingInitialMedia || _pendingMediaPath != null || _handlingMediaImport)
          const _LocalBookLoadingOverlay(),
      ],
    );
  }
}

/// Full-screen loading overlay shown immediately when a local-book file is
/// being imported. Rendered in [_AuthGateState.build] from frame 1 so the
/// user never sees the app first and then a sudden dialog pop-up.
class _LocalBookLoadingOverlay extends StatelessWidget {
  const _LocalBookLoadingOverlay();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final primary = cs.primary;
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor.withValues(alpha: 0.92),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(
              'assets/icon/brand_logo.png',
              width: 72,
              height: 72,
              fit: BoxFit.contain,
            ),
            const SizedBox(height: 16),
            Text(
              'A B S O R B +',
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                color: primary,
                letterSpacing: 6,
                fontWeight: FontWeight.w300,
              ),
            ),
            const SizedBox(height: 32),
            CircularProgressIndicator(color: primary.withValues(alpha: 0.6), strokeWidth: 2.5),
            const SizedBox(height: 20),
            Text(
              'Opening local book…',
              style: Theme.of(context)
                  .textTheme
                  .titleSmall
                  ?.copyWith(color: cs.onSurface),
            ),
          ],
        ),
      ),
    );
  }
}

/// Web ships without mouse in the default drag devices, which leaves every
/// horizontal list unscrollable with a mouse.
class _AppScrollBehavior extends MaterialScrollBehavior {
  const _AppScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}
