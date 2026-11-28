// Draws the app icon colors for iOS and Android from assets/icon/brand_logo.png
// and lib/utils/app_icon_palette.dart, plus the dark and tinted versions of
// the main iOS icon. Run from the repo root after changing the palette or logo:
//
//   dart run scripts/make_app_icons.dart
import 'dart:io';
import 'dart:math' as math;

import 'package:absorb/utils/app_icon_palette.dart';
import 'package:image/image.dart' as img;

const _ios = 'ios/Runner/Assets.xcassets';
const _res = 'android/app/src/main/res';
const _logoPath = 'assets/icon/brand_logo.png';

const _densities = {'mdpi': 1.0, 'hdpi': 1.5, 'xhdpi': 2.0, 'xxhdpi': 3.0, 'xxxhdpi': 4.0};

late final img.Image _baseLogo;

void main() {
  if (!File('pubspec.yaml').existsSync() || !Directory(_ios).existsSync()) {
    stderr.writeln('Run this from the Absorb+ repo root.');
    exit(1);
  }
  final logoBytes = File(_logoPath).readAsBytesSync();
  final decoded = img.decodePng(logoBytes);
  if (decoded == null) {
    stderr.writeln('Could not decode $_logoPath');
    exit(1);
  }
  _baseLogo = decoded;

  final classic = appIconOptions.first;
  _writeIosMain(classic);
  _writeAndroid(classic, isMain: true);
  final colors = StringBuffer('<?xml version="1.0" encoding="utf-8"?>\n<resources>\n');
  colors.writeln('    <color name="icon_bg_${classic.id}">${_hex(classic.background)}</color>');
  for (final o in appIconOptions.skip(1)) {
    _writeIosAlternate(o);
    _writeAndroid(o);
    colors.writeln('    <color name="icon_bg_${o.id}">${_hex(o.background)}</color>');
  }
  colors.writeln('</resources>');
  File('$_res/values/app_icon_colors.xml').writeAsStringSync(colors.toString());
  _writeAndroidDev();
  _writeIosDev();
  _writeWatch();
  stdout.writeln('Done: ${appIconOptions.length - 1} colors plus the main icon.');
}

String _hex(int argb) => '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// Renders [_baseLogo] at [size]x[size] (padded by [insetFraction] on each
/// side) over [background] (null for transparent adaptive foreground).
/// Uses Set C full-color smart per-background contrast/saturation/brightness
/// polish and subtle radial highlight so the logo stays vibrant on every color.
img.Image _draw(
  int size,
  AppIconOption o, {
  int? background,
  double insetFraction = 0.08,
  bool preserveOriginalColors = false,
  bool monochromeTint = false,
}) {
  final pic = img.Image(width: size, height: size, numChannels: 4);
  final bg = background;
  final isLightBg = o.id == 'light' || o.id == 'sky' || o.id == 'pink' || o.id == 'yellow';
  final isCoolBg = o.id == 'teal' || o.id == 'blue' || o.id == 'sky' || o.id == 'green';
  final isWarmDarkBg = o.id == 'red' || o.id == 'orange';

  if (bg != null) {
    if (o.id == 'classic') {
      img.fill(pic, color: img.ColorRgba8(0, 0, 0, 255));
    } else {
      final startColor = mixArgb(0xFF1A1D24, 0xFFFFFFFF, isLightBg ? 0.267 : 0.133);
      final cx = size * 0.30;
      final cy = size * 0.25;
      final maxR = size * (isLightBg ? 0.72 : 0.75);
      for (var y = 0; y < size; y++) {
        for (var x = 0; x < size; x++) {
          final dx = x - cx;
          final dy = y - cy;
          final dist = math.sqrt(dx * dx + dy * dy);
          final t = (dist / maxR).clamp(0.0, 1.0);
          final c = mixArgb(startColor, bg, t);
          pic.setPixelRgba(x, y, (c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF, (c >> 24) & 0xFF);
        }
      }
    }
  }

  final innerSize = math.max(1, (size * (1 - insetFraction * 2)).round());
  final resized = img.copyResize(
    _baseLogo,
    width: innerSize,
    height: innerSize,
    interpolation: img.Interpolation.cubic,
  );
  final offset = ((size - innerSize) / 2).round();

  final shadow = mixArgb(o.ink, o.background, 0.28);
  final highlight = o.ink;

  // Set C per-background tuning
  double bright = 1.0;
  double sat = 1.0;
  double contrast = 1.0;
  if (!preserveOriginalColors && !monochromeTint) {
    if (o.id == 'classic' || o.id == 'purple') {
      bright = 1.06;
      sat = 1.12;
      contrast = 1.05;
    } else if (isCoolBg && !isLightBg) {
      bright = 1.08;
      sat = 1.15;
      contrast = 1.08;
    } else if (isWarmDarkBg) {
      bright = 1.06;
      sat = 1.08;
      contrast = 1.10;
    } else if (isLightBg) {
      bright = 1.0;
      sat = 1.10;
      contrast = 1.08;
    }
  }

  // Soft Gaussian drop-shadow / halo layer matching HTML Set C (blurred at <=128px for speed)
  img.Image? shadowLayer;
  if (!monochromeTint && !preserveOriginalColors) {
    final isGlow = o.id == 'classic' || o.id == 'purple';
    final shadowAlpha = isGlow ? 0.24 : (isLightBg ? 0.28 : 0.44);
    final shadowRgb = isGlow ? 255 : 0;
    final workSize = math.min(size, 128);
    final scale = workSize / size;
    final smallInner = math.max(1, (innerSize * scale).round());
    final smallOffset = ((workSize - smallInner) / 2).round();
    final smallDy = isGlow ? 0 : (workSize * 0.022).round().clamp(1, 4);
    final smallLogo = img.copyResize(_baseLogo, width: smallInner, height: smallInner, interpolation: img.Interpolation.average);
    final rawShadow = img.Image(width: workSize, height: workSize, numChannels: 4);
    for (var y = 0; y < smallInner; y++) {
      for (var x = 0; x < smallInner; x++) {
        final src = smallLogo.getPixel(x, y);
        final a = (src.a / 255.0) * shadowAlpha;
        if (a <= 0.002) continue;
        final dstX = smallOffset + x;
        final dstY = smallOffset + y + smallDy;
        if (dstX >= 0 && dstX < workSize && dstY >= 0 && dstY < workSize) {
          rawShadow.setPixelRgba(dstX, dstY, shadowRgb, shadowRgb, shadowRgb, (a * 255).round().clamp(0, 255));
        }
      }
    }
    final blurredSmall = img.gaussianBlur(rawShadow, radius: isGlow ? 4 : 3);
    shadowLayer = workSize == size
        ? blurredSmall
        : img.copyResize(blurredSmall, width: size, height: size, interpolation: img.Interpolation.linear);
  }

  if (shadowLayer != null) {
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        final sh = shadowLayer.getPixel(x, y);
        final sa = sh.a / 255.0;
        if (sa <= 0.002) continue;
        final shColor = ((sh.a.round() & 0xFF) << 24) |
            ((sh.r.round() & 0xFF) << 16) |
            ((sh.g.round() & 0xFF) << 8) |
            (sh.b.round() & 0xFF);
        if (bg == null) {
          pic.setPixelRgba(x, y, sh.r.round(), sh.g.round(), sh.b.round(), sh.a.round());
        } else {
          final existing = pic.getPixel(x, y);
          final dstBg = (existing.a.round() << 24) |
              (existing.r.round() << 16) |
              (existing.g.round() << 8) |
              existing.b.round();
          final blended = mixArgb(dstBg, shColor, sa);
          pic.setPixelRgba(x, y, (blended >> 16) & 0xFF, (blended >> 8) & 0xFF, blended & 0xFF, 255);
        }
      }
    }
  }

  for (var y = 0; y < innerSize; y++) {
    for (var x = 0; x < innerSize; x++) {
      final src = resized.getPixel(x, y);
      final alpha = src.a.toDouble() / 255.0;
      if (alpha <= 0.002) continue;

      final int fgColor;
      if (monochromeTint) {
        final lum = (0.299 * src.r + 0.587 * src.g + 0.114 * src.b) / 255.0;
        fgColor = mixArgb(shadow, highlight, lum.clamp(0.0, 1.0));
      } else {
        double r = src.r.toDouble() * bright;
        double g = src.g.toDouble() * bright;
        double b = src.b.toDouble() * bright;
        if (contrast != 1.0) {
          r = (r - 128.0) * contrast + 128.0;
          g = (g - 128.0) * contrast + 128.0;
          b = (b - 128.0) * contrast + 128.0;
        }
        if (sat != 1.0) {
          final luma = 0.299 * r + 0.587 * g + 0.114 * b;
          r = luma + (r - luma) * sat;
          g = luma + (g - luma) * sat;
          b = luma + (b - luma) * sat;
        }
        fgColor = ((src.a.round().clamp(0, 255)) << 24) |
            ((r.round().clamp(0, 255)) << 16) |
            ((g.round().clamp(0, 255)) << 8) |
            (b.round().clamp(0, 255));
      }

      final dstX = offset + x;
      final dstY = offset + y;
      if (dstX < 0 || dstX >= size || dstY < 0 || dstY >= size) continue;

      if (bg == null) {
        final existing = pic.getPixel(dstX, dstY);
        final outAlpha = alpha + (existing.a / 255.0) * (1.0 - alpha);
        if (outAlpha > 0.002) {
          final fgR = (fgColor >> 16) & 0xFF;
          final fgG = (fgColor >> 8) & 0xFF;
          final fgB = fgColor & 0xFF;
          final bgA = existing.a / 255.0 * (1.0 - alpha);
          final outR = ((fgR * alpha + existing.r * bgA) / outAlpha).round().clamp(0, 255);
          final outG = ((fgG * alpha + existing.g * bgA) / outAlpha).round().clamp(0, 255);
          final outB = ((fgB * alpha + existing.b * bgA) / outAlpha).round().clamp(0, 255);
          pic.setPixelRgba(dstX, dstY, outR, outG, outB, (outAlpha * 255).round().clamp(0, 255));
        }
      } else {
        final existing = pic.getPixel(dstX, dstY);
        final dstBg = (existing.a.round() << 24) |
            (existing.r.round() << 16) |
            (existing.g.round() << 8) |
            existing.b.round();
        final blended = mixArgb(dstBg, fgColor, alpha);
        pic.setPixelRgba(
          dstX,
          dstY,
          (blended >> 16) & 0xFF,
          (blended >> 8) & 0xFF,
          blended & 0xFF,
          255,
        );
      }
    }
  }
  return pic;
}

img.Image _opaque(img.Image pic) => pic.convert(numChannels: 3);

void _png(String path, img.Image pic) {
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(img.encodePng(pic));
}

String _iosContents(List<({String file, String? look})> images) {
  final entries = images.map((i) {
    final look = i.look == null
        ? ''
        : ',\n      "appearances": [\n        {\n          "appearance": "luminosity",\n          "value": "${i.look}"\n        }\n      ]';
    return '    {\n      "filename": "${i.file}",\n      "idiom": "universal",\n      "platform": "ios",\n      "size": "1024x1024"$look\n    }';
  }).join(',\n');
  return '{\n  "images": [\n$entries\n  ],\n  "info": {\n    "author": "xcode",\n    "version": 1\n  }\n}\n';
}

void _writeIosMain(AppIconOption classic) {
  final dir = Directory('$_ios/AppIcon.appiconset');
  for (final f in dir.listSync().whereType<File>()) {
    if (f.path.endsWith('.png')) f.deleteSync();
  }
  _png('${dir.path}/AppIcon.png',
      _opaque(_draw(1024, classic, background: 0xFF000000, preserveOriginalColors: true)));
  _png('${dir.path}/AppIcon-Dark.png',
      _opaque(_draw(1024, classic, background: 0xFF000000, preserveOriginalColors: true)));
  const tinted = AppIconOption('tinted', 0xFF000000, 0xFFFFFFFF, 0xFF000000);
  _png('${dir.path}/AppIcon-Tinted.png',
      _opaque(_draw(1024, tinted, background: 0xFF000000, monochromeTint: true)));
  File('${dir.path}/Contents.json').writeAsStringSync(_iosContents([
    (file: 'AppIcon.png', look: null),
    (file: 'AppIcon-Dark.png', look: 'dark'),
    (file: 'AppIcon-Tinted.png', look: 'tinted'),
  ]));
}

void _writeIosDev() {
  final dir = Directory('ios/DevIcon')..createSync(recursive: true);
  for (final f in dir.listSync().whereType<File>()) {
    if (f.path.endsWith('.png')) f.deleteSync();
  }
  _png('${dir.path}/AppIcon.png',
      _opaque(_draw(1024, appIconAurora, background: appIconAurora.background)));
  _png('${dir.path}/AppIcon-Dark.png',
      _opaque(_draw(1024, appIconAurora, background: 0xFF000000)));
}

void _writeIosAlternate(AppIconOption o) {
  final dir = '$_ios/AppIcon-${o.id}.appiconset';
  _png('$dir/AppIcon-${o.id}.png', _opaque(_draw(1024, o, background: o.background)));
  File('$dir/Contents.json').writeAsStringSync(_iosContents([(file: 'AppIcon-${o.id}.png', look: null)]));
}

void _writeAndroid(AppIconOption o, {bool isMain = false}) {
  final isLightBg = o.id == 'light' || o.id == 'sky' || o.id == 'pink' || o.id == 'yellow';
  final startColor = o.id == 'classic'
      ? 0xFF000000
      : mixArgb(0xFF1A1D24, 0xFFFFFFFF, isLightBg ? 0.267 : 0.133);
  File('$_res/drawable/ic_launcher_bg_${o.id}.xml').writeAsStringSync(
    o.id == 'classic'
        ? '''<?xml version="1.0" encoding="utf-8"?>
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
  <solid android:color="#000000" />
</shape>
'''
        : '''<?xml version="1.0" encoding="utf-8"?>
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
  <gradient
      android:type="radial"
      android:gradientRadius="50%p"
      android:centerX="0.37"
      android:centerY="0.33"
      android:startColor="${_hex(startColor)}"
      android:endColor="${_hex(o.background)}" />
</shape>
''',
  );

  final fgName = isMain ? 'ic_launcher_foreground' : 'ic_launcher_${o.id}_foreground';
  final mipmapName = isMain ? 'ic_launcher' : 'ic_launcher_${o.id}';

  for (final e in _densities.entries) {
    final canvas = (108 * e.value).round();
    _png(
      '$_res/drawable-${e.key}/$fgName.png',
      _draw(canvas, o, insetFraction: 0.22),
    );
    final legacy = (48 * e.value).round();
    _png('$_res/mipmap-${e.key}/$mipmapName.png',
        _rounded(_draw(legacy, o, background: o.background, insetFraction: 0.09)));
  }
  File('$_res/mipmap-anydpi-v26/$mipmapName.xml').writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
  <background android:drawable="@drawable/ic_launcher_bg_${o.id}"/>
  <foreground android:drawable="@drawable/$fgName"/>
</adaptive-icon>
''');
}

void _writeAndroidDev() {
  const dev = 'android/app/src/dev/res';
  for (final e in _densities.entries) {
    final canvas = (108 * e.value).round();
    _png(
      '$dev/drawable-${e.key}/ic_launcher_foreground.png',
      _draw(canvas, appIconAurora, insetFraction: 0.12),
    );
  }
  File('$dev/values/colors.xml').writeAsStringSync('''
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">${_hex(appIconAurora.background)}</color>
</resources>
''');
}

void _writeWatch() {
  const wear = '../AbsorbWear/app/src';
  if (!Directory(wear).existsSync()) {
    stdout.writeln('AbsorbWear not found beside this repo; skipped the watch icons.');
    return;
  }
  img.Image foreground(AppIconOption o) => _draw(1024, o, insetFraction: 0.12);
  final colors = StringBuffer('<?xml version="1.0" encoding="utf-8"?>\n<resources>\n');
  for (final o in appIconOptions.skip(1)) {
    _png('$wear/main/res/drawable/ic_launcher_${o.id}_foreground.png', foreground(o));
    colors.writeln('    <color name="icon_bg_${o.id}">${_hex(o.background)}</color>');
    File('$wear/main/res/mipmap-anydpi-v26/ic_launcher_${o.id}.xml').writeAsStringSync('''
<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/icon_bg_${o.id}" />
    <foreground android:drawable="@drawable/ic_launcher_${o.id}_foreground" />
</adaptive-icon>
''');
  }
  colors.writeln('</resources>');
  File('$wear/main/res/values/app_icon_colors.xml').writeAsStringSync(colors.toString());
  _png('$wear/dev/res/drawable/ic_launcher_foreground.png', foreground(appIconAurora));
  File('$wear/dev/res/values/colors.xml').writeAsStringSync('''
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">${_hex(appIconAurora.background)}</color>
</resources>
''');
  stdout.writeln('Watch icons written.');
}

img.Image _rounded(img.Image pic) {
  final size = pic.width;
  final r = size * 0.2;
  final out = img.Image(width: size, height: size, numChannels: 4);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      final px = x + 0.5, py = y + 0.5;
      final dx = math.max(0.0, math.max(r - px, px - (size - r)));
      final dy = math.max(0.0, math.max(r - py, py - (size - r)));
      final cover = (r - math.sqrt(dx * dx + dy * dy) + 0.5).clamp(0.0, 1.0);
      final p = pic.getPixel(x, y);
      out.setPixelRgba(x, y, p.r, p.g, p.b, (p.a * cover).round());
    }
  }
  return out;
}
