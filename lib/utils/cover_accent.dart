import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:palette_generator/palette_generator.dart';

import '../main.dart' show trueCoverColorsNotifier;
import '../services/scoped_prefs.dart';

/// A book's colors from its cover color: softened, or kept close to the
/// cover when True cover colors is on.
ColorScheme schemeFromCover(Color seed, Brightness brightness) {
  final soft = ColorScheme.fromSeed(seedColor: seed, brightness: brightness);
  return trueCoverColorsNotifier.value ? trueCoverScheme(seed, soft) : soft;
}

/// [soft] with its main color kept close to the cover. The second and third
/// colors stay the soft ones: the faithful style pairs a color with its
/// opposite, so a red cover got blue next to it.
ColorScheme trueCoverScheme(Color seed, ColorScheme soft) {
  final faithful = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: soft.brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  return vividInDark(
    soft.copyWith(
      primary: faithful.primary,
      onPrimary: faithful.onPrimary,
      primaryContainer: faithful.primaryContainer,
      onPrimaryContainer: faithful.onPrimaryContainer,
      surfaceTint: faithful.surfaceTint,
    ),
    seed,
  );
}

/// A cover color as the glow and card backgrounds show it: the cover's own
/// color with True cover colors on, a calmer version of the same hue otherwise.
Color shownCoverColor(Color raw) {
  final hsl = HSLColor.fromColor(raw);
  return hsl.withSaturation(hsl.saturation * (trueCoverColorsNotifier.value ? 0.8 : 0.55)).toColor();
}

/// In dark mode Material makes the main accent a pale version of the color so
/// it reads on black, which turns any red pink. With True cover colors on,
/// the accent is the cover's color, lightened enough to read and a little
/// calmer than the cover itself. A cover with no real color is left alone.
ColorScheme vividInDark(ColorScheme scheme, Color seed) {
  if (scheme.brightness != Brightness.dark) return scheme;
  final hsl = HSLColor.fromColor(seed);
  if (hsl.saturation < 0.15) return scheme;
  final primary = hsl
      .withLightness(hsl.lightness.clamp(0.6, 0.72))
      .withSaturation(hsl.saturation.clamp(0.45, 0.7))
      .toColor();
  return scheme.copyWith(
    primary: primary,
    onPrimary: primary.computeLuminance() > 0.35 ? Colors.black : Colors.white,
    surfaceTint: primary,
  );
}

/// The accent color of a cover, found once and remembered: in memory for
/// this run and in the preferences across runs, so a sheet opening on a
/// cover seen before paints in its color straight away. The palette is read
/// from a small copy of the image, a few milliseconds rather than the
/// second a full-size cover took.
class CoverAccents {
  CoverAccents._();

  // v3: browns and tans are no longer thrown out before the pick, so v2's
  // picks are redone.
  static const _prefsKey = 'cover_accent_seeds_v3';
  static const _keep = 400;
  static const _maxConcurrent = 2;
  static final Map<String, Color?> _known = {};
  static final Map<String, Future<Color?>> _inFlight = {};
  static final Queue<Completer<void>> _waiters = Queue();
  static int _active = 0;
  static Map<String, int>? _saved;

  static Future<void> _acquireSlot() async {
    if (_active < _maxConcurrent) {
      _active++;
      return;
    }
    final c = Completer<void>();
    _waiters.add(c);
    await c.future;
  }

  static void _releaseSlot() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  /// The accent of the cover at [url] when it is already known, else null.
  static Color? known(String url) => _known[_keyOf(url)];

  /// The accent of the cover at [url], read through [provider] when it is
  /// not known yet. Null when the cover has no usable color.
  static Future<Color?> seed(String url, ImageProvider provider) {
    final key = _keyOf(url);
    if (_known.containsKey(key)) return Future.value(_known[key]);
    final running = _inFlight[key];
    if (running != null) return running;
    // A block, not an arrow: whenComplete waits on a future its callback
    // returns, and remove would hand back this very future.
    final found = _find(key, provider).whenComplete(() {
      _inFlight.remove(key);
    });
    _inFlight[key] = found;
    return found;
  }

  /// The same cover asked for at another size, or through another proxy
  /// prefix, is the same cover.
  static String _keyOf(String url) {
    var key = url;
    final api = key.indexOf('/api/');
    if (api > 0) key = key.substring(api);
    return key.replaceAll(RegExp(r'[?&]width=\d+'), '');
  }

  static Future<Map<String, int>> _loadSaved() async {
    final have = _saved;
    if (have != null) return have;
    final out = <String, int>{};
    try {
      final raw = await ScopedPrefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        (jsonDecode(raw) as Map<String, dynamic>).forEach((k, v) {
          if (v is int) out[k] = v;
        });
      }
    } catch (_) {}
    return _saved ??= out;
  }

  static Future<Color?> _find(String key, ImageProvider provider) async {
    final saved = await _loadSaved();
    final argb = saved[key];
    if (argb != null) {
      final color = Color(argb);
      _known[key] = color;
      return color;
    }
    final t0 = DateTime.now();
    Color? color;
    await _acquireSlot();
    try {
      final sample = await _decodeSmallRgba(ResizeImage(provider, width: 48))
          .timeout(const Duration(seconds: 3), onTimeout: () => null);
      if (sample != null) {
        final picked = await compute(_pickAccentArgbFromRgba, sample);
        if (picked != null) color = Color(picked);
      }
    } catch (_) {
      color = null;
    } finally {
      _releaseSlot();
    }
    debugPrint('[CoverAccent] ${color == null ? 'no accent' : 'accent found'} '
        'in ${DateTime.now().difference(t0).inMilliseconds}ms for $key');
    _known[key] = color;
    if (color != null) {
      saved[key] = color.toARGB32();
      while (saved.length > _keep) {
        saved.remove(saved.keys.first);
      }
      unawaited(ScopedPrefs.setString(_prefsKey, jsonEncode(saved)));
    }
    return color;
  }
}

Future<({Uint8List bytes, int width, int height})?> _decodeSmallRgba(
    ImageProvider provider) {
  final completer =
      Completer<({Uint8List bytes, int width, int height})?>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (ImageInfo info, bool _) async {
      stream.removeListener(listener);
      try {
        final data =
            await info.image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (!completer.isCompleted) {
          completer.complete(data == null
              ? null
              : (
                  bytes: data.buffer.asUint8List(),
                  width: info.image.width,
                  height: info.image.height,
                ));
        }
      } catch (_) {
        if (!completer.isCompleted) completer.complete(null);
      } finally {
        info.dispose();
      }
    },
    onError: (_, __) {
      stream.removeListener(listener);
      if (!completer.isCompleted) completer.complete(null);
    },
  );
  stream.addListener(listener);
  return completer.future;
}

/// Top-level isolate entrypoint that picks a vivid cover accent ARGB32 from
/// raw RGBA bytes (top 72% of the cover, matching the previous palette region).
int? _pickAccentArgbFromRgba(({Uint8List bytes, int width, int height}) sample) {
  final bytes = sample.bytes;
  final w = sample.width;
  final h = sample.height;
  if (w <= 0 || h <= 0 || bytes.isEmpty) return null;
  final rows = (h * 0.72).round().clamp(1, h);
  final totalPixels = rows * w;

  final score = List<double>.filled(12, 0);
  final count = List<int>.filled(12, 0);
  final bestArgb = List<int>.filled(12, 0);
  final bestVivid = List<double>.filled(12, -1.0);
  final fallbackBuckets = <int, int>{};

  for (var y = 0; y < rows; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      if (i + 3 >= bytes.length) break;
      final a = bytes[i + 3];
      if (a < 128) continue;
      final r = bytes[i];
      final g = bytes[i + 1];
      final b = bytes[i + 2];
      final argb = (0xFF << 24) | (r << 16) | (g << 8) | b;
      final hsv = HSVColor.fromColor(Color(argb));
      final hsl = HSLColor.fromColor(Color(argb));
      if (hsl.lightness <= 0.05 || hsl.lightness >= 0.95) continue;

      // Coarse 4-bit per channel key for dominant fallback.
      final qKey = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
      fallbackBuckets[qKey] = (fallbackBuckets[qKey] ?? 0) + 1;

      final vivid = hsv.saturation * hsv.value;
      if (vivid < 0.12) continue;
      final family = ((hsv.hue + 15) % 360) ~/ 30;
      score[family] +=
          (1.0 / totalPixels) * hsv.saturation * hsv.saturation * hsv.value;
      count[family]++;
      if (vivid > bestVivid[family]) {
        bestVivid[family] = vivid;
        bestArgb[family] = argb;
      }
    }
  }

  var bestFamily = -1;
  var bestScore = -1.0;
  for (var f = 0; f < 12; f++) {
    if (count[f] / totalPixels < 0.03) continue;
    if (score[f] > bestScore) {
      bestScore = score[f];
      bestFamily = f;
    }
  }
  if (bestFamily != -1 && bestArgb[bestFamily] != 0) {
    return bestArgb[bestFamily];
  }
  if (fallbackBuckets.isEmpty) return null;
  var domKey = 0;
  var domCount = -1;
  fallbackBuckets.forEach((k, c) {
    if (c > domCount) {
      domCount = c;
      domKey = k;
    }
  });
  final dr = (((domKey >> 8) & 0xF) << 4) | 0x8;
  final dg = (((domKey >> 4) & 0xF) << 4) | 0x8;
  final db = ((domKey & 0xF) << 4) | 0x8;
  return (0xFF << 24) | (dr << 16) | (dg << 8) | db;
}

/// Picks an accent color from a cover's [palette].
///
/// A strong color on a cover comes back split into several shades, so shades
/// of one hue are counted together, each by how vivid it is and how much of
/// the cover it fills. Murky near-blacks and greys don't count. The winning
/// hue is shown by its most vivid shade that isn't a speck: the red title on
/// a black cover wins over the cover's near-black, and a mostly blue cover
/// stays blue. With no real color at all, the most common one is used.
Color? accentFromCoverPalette(PaletteGenerator palette) {
  final swatches = palette.paletteColors;
  final total = swatches.fold<int>(0, (n, c) => n + c.population);
  if (total == 0) return palette.dominantColor?.color;
  final score = <int, double>{};
  final share = <int, double>{};
  final members = <int, List<PaletteColor>>{};
  for (final pc in swatches) {
    final hsv = HSVColor.fromColor(pc.color);
    if (hsv.saturation * hsv.value < 0.12) continue;
    final family = ((hsv.hue + 15) % 360 ~/ 30);
    final part = pc.population / total;
    score[family] = (score[family] ?? 0) + part * hsv.saturation * hsv.saturation * hsv.value;
    share[family] = (share[family] ?? 0) + part;
    (members[family] ??= []).add(pc);
  }
  int? best;
  for (final f in score.keys) {
    if (share[f]! < 0.03) continue;
    if (best == null || score[f]! > score[best]!) best = f;
  }
  if (best == null) return palette.dominantColor?.color;
  PaletteColor? pick;
  var pickVivid = -1.0;
  for (final pc in members[best]!) {
    if (pc.population / total < 0.005) continue;
    final hsv = HSVColor.fromColor(pc.color);
    final vivid = hsv.saturation * hsv.value;
    if (vivid > pickVivid) {
      pick = pc;
      pickVivid = vivid;
    }
  }
  return (pick ?? members[best]!.first).color;
}

/// Mean brightness of the top strip of a blurred cover - the strip the
/// player's progress row sits on. Read from the small blurred image the cards
/// already keep, and only every fourth pixel, so this is a few thousand
/// samples once per cover.
///
/// Deliberately averages the gamma-encoded bytes rather than linearising them:
/// the threshold this feeds is about what the eye reads as light or dark, and
/// mid-grey should land near the middle.
Future<double?> topStripLuminance(ui.Image image) async {
  try {
    final rows = (image.height * 0.28).round().clamp(1, image.height);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    final bytes = data.buffer.asUint8List();
    var total = 0.0;
    var count = 0;
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < image.width; x += 4) {
        final i = (y * image.width + x) * 4;
        if (i + 2 >= bytes.length) break;
        total +=
            (0.2126 * bytes[i] + 0.7152 * bytes[i + 1] + 0.0722 * bytes[i + 2]) /
            255.0;
        count++;
      }
    }
    return count == 0 ? null : total / count;
  } catch (_) {
    return null;
  }
}

/// What the eye actually sees when a [scrim] at [scrimAlpha] is laid over
/// artwork of [artworkLuminance].
double scrimmedLuminance(
  double artworkLuminance,
  Color scrim,
  double scrimAlpha,
) =>
    artworkLuminance * (1 - scrimAlpha) +
    scrim.computeLuminance() * scrimAlpha;

/// Ink and its shadow for text drawn on a backdrop of [luminance].
///
/// The player's elapsed/percent/remaining row used to take its color from the
/// app theme, which says nothing about the cover behind it: a pale cover in
/// dark mode left white text on a near-white backdrop, which is what a user
/// reported as unreadable. Choosing by what is actually behind the text fixes
/// it in both directions, and needs no setting.
({Color ink, Color shadow}) inkForLuminance(double luminance) {
  final useLightInk = luminance < 0.45;
  return (
    ink: useLightInk
        ? Colors.white.withValues(alpha: 0.82)
        : Colors.black.withValues(alpha: 0.72),
    shadow: useLightInk
        ? Colors.black.withValues(alpha: 0.6)
        : Colors.white.withValues(alpha: 0.6),
  );
}
