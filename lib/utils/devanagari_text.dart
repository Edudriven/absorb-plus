import 'package:flutter/material.dart';

final _devanagariRegex = RegExp(r'[\u0900-\u097F]');
final _brokenArialCidRegex = RegExp(r'[\u1B40-\u1CFF]');

// Stray spaces before Devanagari combining marks (e.g. from PDF text extraction)
// cause dotted-circle rendering (`◌ि`).
final _spaceBeforeCombiningRegex = RegExp(
  r'[ \t]+([\u0900-\u0903\u093A-\u094F\u0951-\u0957\u0962-\u0963])',
);

// Visual-order chhoti-i matra (`ि`, U+093F) extracted by PDFs sits BEFORE its
// consonant/conjunct instead of after it.
final _visualOrderIMatraRegex = RegExp(
  r'(^|[^\u0915-\u0939\u0958-\u095F\u093C])\u093F([\u0915-\u0939\u0958-\u095F]\u093C?(?:\u094D[\u0915-\u0939\u0958-\u095F]\u093C?)*)',
);

// Common Kruti Dev 010 / DevLys ASCII-mapped Hindi tokens.
final _krutiStrongTokens = RegExp(
  r'(?:^|\s)(?:dks|dksbZ|fdlh|vkSj|esa|gS|gSa|rFkk|ysfdu|ugha|;g|Hkh|O;fDr|iqLrd|dgkuh|D;ksa|gksrk|gksrh|gksrs|djuk|djrs|djus|tkuk|tkrs|vPNk|cgqr|le;|thou|dk|dh|ds|ls|ij|us|bl|ml|os|ge|rqe|vk)(?=\s|$|[,\.\?!])',
);
final _krutiMixedCaseOrSymbol = RegExp(
  r'(?:[a-z][A-Z;]|;[a-zA-Z]|\[[a-zA-Z]|[a-zA-Z]\])',
);

// Common Shusha / Shusha02 / Shusha05 ASCII-mapped Hindi tokens.
final _shushaStrongTokens = RegExp(
  r'(?:^|\s)(?:maoM|sao|ko|ka|kao|kI|hI|hO|hOM|qaa|qao|qaI|]sa|]sao|jaao|tuma|maOM|nahIM|jaIvana|icantna|krta|sakto|rhIM|Aa%ma|ijasaka|vaQa|hzyaaogaI|saMyama|ga`st|yauw|baat|haqa|AaOr|jaanata|ivaSva|p`bauw|iva$w)(?=\s|$|[,\.\?!¸ÂÆ])',
);
final _shushaMarker = RegExp(
  r'(?:maoM|sao\b|]sa|Aa%|aogaI|jaIva|rhIM|¸|Ð|Â|Æ|Ë|\$[a-zA-Z]|(?:^|\s)(?:hO|hOM|kI|hI|kao|jaao|maOM|qaa|qao|yauw)\b|[a-z]M(?:\s|$|[,\.¸ÂÆ]))',
);

// Sentinels used while decoding ArialUnicodeMS unmapped Devanagari CIDs so
// reph (`\u1B45`) and visual-order `ि`/`िं` (`0x1CEF..0x1CF6`) relocate cleanly
// even mid-word after another consonant (e.g. `पᳯरचय` -> `परिचय`).
const _rephSentinel = '\uE001';
const _visualISentinel = '\uE002';
const _visualImSentinel = '\uE003';

// Unmapped Devanagari presentation-form CIDs emitted by PDFium when a PDF uses
// ArialUnicodeMS without full ToUnicode coverage (e.g. `᭒` -> `च्`, `ᳰ` -> `ि`).
const Map<int, String> _arialCidToDevanagari = {
  0x1B43: 'क्ष्',
  0x1B44: 'ज्ञ',
  0x1B45: _rephSentinel,
  0x1B4D: 'क्',
  0x1B4E: 'ख्',
  0x1B4F: 'ग्',
  0x1B52: 'च्',
  0x1B53: 'छ्',
  0x1B54: 'ज्',
  0x1B57: 'ट्',
  0x1B59: 'ड्',
  0x1B5B: 'ण्',
  0x1B5C: 'त्',
  0x1B5D: 'थ्',
  0x1B5E: 'द्',
  0x1B5F: 'ध्',
  0x1B60: 'न्',
  0x1B61: 'प्',
  0x1B62: 'फ्',
  0x1B63: 'ब्',
  0x1B64: 'भ्',
  0x1B65: 'म्',
  0x1B66: 'य्',
  0x1B68: 'ल्',
  0x1B6A: 'व्',
  0x1B6B: 'श्',
  0x1B6C: 'ष्',
  0x1B6D: 'स्',
  0x1B6E: 'ल्',
  0x1B6F: 'क्ष्',
  0x1B93: 'क्र',
  0x1B95: 'ग्र',
  0x1B96: 'घ्र',
  0x1B9A: 'ज्र',
  0x1B9D: 'ट्र',
  0x1BA2: 'त्र',
  0x1BA4: 'द्र',
  0x1BA5: 'ध्र',
  0x1BA7: 'प्र',
  0x1BA8: 'फ्र',
  0x1BA9: 'ब्र',
  0x1BAA: 'भ्र',
  0x1BAB: 'म्र',
  0x1BAF: 'व्र',
  0x1BB0: 'श्र',
  0x1BB2: 'स्र',
  0x1BE6: 'त्र्',
  0x1C37: 'ज्',
  0x1C5F: 'हु',
  0x1C60: 'हू',
  0x1C61: 'हृ',
  0x1C67: 'रु',
  0x1C68: 'रू',
  0x1C6B: 'त्ति',
  0x1C6C: 'त्त',
  0x1C6D: 'ीं',
  0x1C6E: 'र्थी',
  0x1C76: 'ें',
  0x1C77: 'र्जे',
  0x1C78: 'र्जें',
  0x1C79: 'ैं',
  0x1C82: 'ों',
  0x1C83: 'र्वो',
  0x1C84: 'र्मों',
  0x1C85: 'र्ड',
  0x1C88: 'र्वां',
  0x1C8A: 'हुं',
  0x1C90: 'ओं',
  0x1CA4: 'क्क',
  0x1CA5: 'क्क',
  0x1CA6: 'क्त',
  0x1CA8: 'ग्ग',
  0x1CA9: 'घ्न',
  0x1CAC: 'च्च',
  0x1CAF: 'ज्ज',
  0x1CB5: 'ट्ट',
  0x1CB6: 'ट्ठ',
  0x1CB7: 'ट्यू',
  0x1CB9: 'ठ्य',
  0x1CBA: 'ड्ड',
  0x1CBB: 'ल्ल',
  0x1CBD: 'ड्य',
  0x1CC0: 'त्न',
  0x1CC3: 'त्थ',
  0x1CC4: 'ल्ल',
  0x1CC6: 'द्ध',
  0x1CC7: 'द्व',
  0x1CCA: 'द्भ',
  0x1CCD: 'द्ध',
  0x1CCE: 'द्द',
  0x1CD2: 'द्य',
  0x1CD6: 'न्न',
  0x1CD8: 'स्व',
  0x1CD9: 'प्त',
  0x1CDE: 'व्य',
  0x1CDF: 'श्च',
  0x1CE3: 'श्ल',
  0x1CE4: 'श्न',
  0x1CE5: 'ष्ट',
  0x1CE6: 'ष्ट्र',
  0x1CE7: 'ष्ठ',
  0x1CE9: 'स्न',
  0x1CEB: 'स्त्र',
  0x1CEC: 'ह्म',
  0x1CED: 'ह्य',
  0x1CEF: _visualISentinel,
  0x1CF0: _visualISentinel,
  0x1CF1: '\u0940',
  0x1CF2: _visualImSentinel,
  0x1CF3: _visualImSentinel,
  0x1CF4: _visualImSentinel,
  0x1CF5: 'ती',
  0x1CF6: _visualISentinel,
  0x1CF7: 'र्र',
  0x1CF8: 'र्दि',
  0x1CFA: 'र्मी',
};

/// Normalizes highlight text extracted from EPUBs or PDFs so Hindi renders
/// cleanly instead of broken matras, visual-order `ि`, unmapped ArialUnicodeMS
/// CIDs, or legacy Kruti Dev / Shusha Roman/symbol text.
String normalizeHighlightText(String text) {
  if (text.isEmpty) return text;

  if (_devanagariRegex.hasMatch(text) || _brokenArialCidRegex.hasMatch(text)) {
    var out = text
        .replaceAll('\uFFFD', '')
        .replaceAll('\x02', '-')
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
    if (_brokenArialCidRegex.hasMatch(out)) {
      out = _repairBrokenArialCids(out);
    }
    out = out.replaceAllMapped(_spaceBeforeCombiningRegex, (m) => m.group(1)!);
    // Repeat twice in case consecutive visual-order `ि` occur.
    for (var pass = 0; pass < 2; pass++) {
      out = out.replaceAllMapped(
        _visualOrderIMatraRegex,
        (m) => '${m.group(1)}${m.group(2)}\u093F',
      );
    }
    // A halant immediately before a vowel matra (e.g. `क्ष्` + `ा`) is invalid;
    // drop the halant so `रक्ष्ा` becomes `रक्षा`.
    out = out.replaceAllMapped(
      RegExp(r'\u094D([\u093E-\u094C])'),
      (m) => m.group(1)!,
    );
    // PDFs sometimes emit punctuation/hyphen before a trailing matra/nasal
    // (`हू,ँ`, `ह।ै`, `खान-े`); move the combining mark back onto the word.
    out = out.replaceAllMapped(
      RegExp(r'([,\.\?!;:\-\u0964\u0965])([\u0901-\u0903\u093E-\u094C]+)'),
      (m) => '${m.group(2)}${m.group(1)}',
    );
    // In ArialUnicodeMS PDFs, `दे` before `खो`/`गा`/`ना` can emit `दखेो`/`दगेा`/`दनेा`
    // (two vowel matras on the second consonant); move `े`/`ें` back onto `द`.
    out = out.replaceAllMapped(
      RegExp(r'द([खगन])(\u0947[\u0901\u0902]?)([\u093E\u094B])'),
      (m) => 'द${m.group(2)}${m.group(1)}${m.group(3)}',
    );
    return out;
  }

  if (_looksLikeShusha(text)) {
    return _shushaToUnicode(text);
  }

  if (_looksLikeKrutiDev(text)) {
    return _krutiDevToUnicode(text);
  }

  return text;
}

String _repairBrokenArialCids(String input) {
  final buf = StringBuffer();
  for (final rune in input.runes) {
    final mapped = _arialCidToDevanagari[rune];
    if (mapped != null) {
      buf.write(mapped);
    } else {
      buf.writeCharCode(rune);
    }
  }
  var out = buf.toString();
  // Relocate explicit visual-order `ि`/`िं` sentinels past the following
  // consonant/conjunct (even mid-word, e.g. `पᳯरचय` -> `परिचय`).
  out = out.replaceAllMapped(
    RegExp(
      r'([\uE002\uE003])([\u0915-\u0939\u0958-\u095F]\u093C?(?:\u094D[\u0915-\u0939\u0958-\u095F]\u093C?)*)',
    ),
    (m) =>
        '${m.group(2)}${m.group(1) == _visualImSentinel ? '\u093F\u0902' : '\u093F'}',
  );
  out = out
      .replaceAll(_visualISentinel, '\u093F')
      .replaceAll(_visualImSentinel, '\u093F\u0902');
  // Relocate remaining visual-order `ि` before relocating reph so `धामिर्` -> `धार्मि`.
  for (var pass = 0; pass < 2; pass++) {
    out = out.replaceAllMapped(
      _visualOrderIMatraRegex,
      (m) => '${m.group(1)}${m.group(2)}\u093F',
    );
  }
  // Relocate reph (`\uE001`) before the preceding Devanagari syllable.
  out = out.replaceAllMapped(
    RegExp(
      r'((?:[\u0915-\u0939\u0958-\u095F]\u093C?\u094D)*[\u0915-\u0939\u0958-\u095F]\u093C?[\u093E-\u094C\u0901-\u0903]*)(\uE001)',
    ),
    (m) => 'र्${m.group(1)}',
  );
  return out.replaceAll(_rephSentinel, 'र्');
}

/// Returns a [TextStyle] that forces `NotoSansDevanagari` as the primary font
/// (with `Roboto` fallback for Latin) whenever [text] contains Devanagari,
/// avoiding baseline/vertical misalignment and oblique distortion.
TextStyle? devanagariTextStyle(TextStyle? base, String text) {
  if (!_devanagariRegex.hasMatch(text)) return base;
  final effective = base ?? const TextStyle();
  final existingFallback = effective.fontFamilyFallback ?? const <String>[];
  return effective.copyWith(
    fontFamily: 'NotoSansDevanagari',
    fontFamilyFallback: <String>[
      'Roboto',
      ...existingFallback.where((f) => f != 'Roboto'),
    ],
    letterSpacing: 0.0,
    fontStyle: effective.fontStyle == FontStyle.italic
        ? FontStyle.normal
        : effective.fontStyle,
  );
}

bool _looksLikeKrutiDev(String text) {
  final tokenMatches = _krutiStrongTokens.allMatches(text).length;
  if (tokenMatches >= 2) return true;
  final symbolMatches = _krutiMixedCaseOrSymbol.allMatches(text).length;
  return (tokenMatches >= 1 && symbolMatches >= 1) || symbolMatches >= 3;
}

bool _looksLikeShusha(String text) {
  final tokenMatches = _shushaStrongTokens.allMatches(text).length;
  if (tokenMatches >= 2) return true;
  final markerMatches = _shushaMarker.allMatches(text).length;
  return (tokenMatches >= 1 && markerMatches >= 1) || markerMatches >= 3;
}

// Ordered longest-first Shusha -> Unicode Devanagari substitution pairs.
const List<MapEntry<String, String>> _shushaPairs = [
  MapEntry('AaO', 'औ'),
  MapEntry('AaaO', 'औ'),
  MapEntry('Aao', 'ओ'),
  MapEntry('Aa', 'आ'),
  MapEntry('A', 'अ'),
  MapEntry('[-', 'ई'),
  MapEntry('[', 'इ'),
  MapEntry('}', 'ऊ'),
  MapEntry(']', 'उ'),
  MapEntry('eO', 'ऐ'),
  MapEntry('e', 'ए'),
  MapEntry('D,', 'ड़'),
  MapEntry('Z,', 'ढ़'),
  MapEntry('k`', 'कृ'),
  MapEntry('ga`', 'ग्र'),
  MapEntry('p`', 'प्र'),
  MapEntry('Ë', 'क्र'),
  MapEntry('W', 'द्व'),
  MapEntry('V', 'द्य'),
  MapEntry('w', 'द्ध'),
  MapEntry('&', 'ज्ञ'),
  MapEntry('~', 'त्र'),
  MapEntry('+', 'ट्ट'),
  MapEntry('@', 'क्'),
  MapEntry('xaa', 'क्षा'),
  MapEntry('xa', 'क्ष'),
  MapEntry('x', 'क्ष्'),
  MapEntry('K', 'ख'),
  MapEntry('Gaa', 'घा'),
  MapEntry('Ga', 'घ'),
  MapEntry('G', 'घ्'),
  MapEntry('gaa', 'गा'),
  MapEntry('ga', 'ग'),
  MapEntry('g', 'ग्'),
  MapEntry('caa', 'चा'),
  MapEntry('ca', 'च'),
  MapEntry('c', 'च्'),
  MapEntry('C', 'छ'),
  MapEntry('jaa', 'जा'),
  MapEntry('ja', 'ज'),
  MapEntry('j', 'ज्'),
  MapEntry('Jaa', 'झा'),
  MapEntry('Ja', 'झ'),
  MapEntry('J', 'झ्'),
  MapEntry('Ta', 'टा'),
  MapEntry('T', 'ट'),
  MapEntry('za', 'ठा'),
  MapEntry('z', 'ठ'),
  MapEntry('Da', 'डा'),
  MapEntry('D', 'ड'),
  MapEntry('Za', 'ढा'),
  MapEntry('Z', 'ढ'),
  MapEntry('Naa', 'णा'),
  MapEntry('Na', 'ण'),
  MapEntry('N', 'ण्'),
  MapEntry('ta', 'ता'),
  MapEntry('t', 'त'),
  MapEntry('qaa', 'था'),
  MapEntry('qa', 'थ'),
  MapEntry('q', 'थ्'),
  MapEntry('da', 'दा'),
  MapEntry('d', 'द'),
  MapEntry('Qaa', 'धा'),
  MapEntry('Qa', 'ध'),
  MapEntry('Q', 'ध्'),
  MapEntry('naa', 'ना'),
  MapEntry('na', 'न'),
  MapEntry('n', 'न्'),
  MapEntry('pa', 'पा'),
  MapEntry('P', 'प्'),
  MapEntry('p', 'प'),
  MapEntry('fa', 'फा'),
  MapEntry('f', 'फ'),
  MapEntry('baa', 'बा'),
  MapEntry('ba', 'ब'),
  MapEntry('b', 'ब्'),
  MapEntry('Baa', 'भा'),
  MapEntry('Ba', 'भ'),
  MapEntry('B', 'भ्'),
  MapEntry('maa', 'मा'),
  MapEntry('ma', 'म'),
  MapEntry('m', 'म्'),
  MapEntry('yaa', 'या'),
  MapEntry('ya', 'य'),
  MapEntry('y', 'य्'),
  MapEntry('ra', 'रा'),
  MapEntry('r', 'र'),
  MapEntry('laa', 'ला'),
  MapEntry('la', 'ल'),
  MapEntry('l', 'ल्'),
  MapEntry('vaa', 'वा'),
  MapEntry('va', 'व'),
  MapEntry('v', 'व्'),
  MapEntry('Saa', 'शा'),
  MapEntry('Sa', 'श'),
  MapEntry('S', 'श्'),
  MapEntry('Ea', 'श्र'),
  MapEntry('E', 'श्'),
  MapEntry('Yaa', 'षा'),
  MapEntry('Ya', 'ष'),
  MapEntry('Y', 'ष्'),
  MapEntry('saa', 'सा'),
  MapEntry('sa', 'स'),
  MapEntry('s', 'स्'),
  MapEntry('ha', 'हा'),
  MapEntry('h', 'ह'),
  MapEntry('ka', 'का'),
  MapEntry('k', 'क'),
  MapEntry('\$', 'रु'),
  MapEntry('%', 'त्'),
  MapEntry('ÐU', 'ूँ'),
  MapEntry('Ðu', 'ुँ'),
  MapEntry('Ð', 'ँ'),
  MapEntry('ao', 'ो'),
  MapEntry('aO', 'ौ'),
  MapEntry('a', 'ा'),
  MapEntry('I', 'ी'),
  MapEntry('u', 'ु'),
  MapEntry('U', 'ू'),
  MapEntry('R', 'ृ'),
  MapEntry('o', 'े'),
  MapEntry('O', 'ै'),
  MapEntry('M', 'ं'),
  MapEntry(':', 'ः'),
  MapEntry('\\', '्'),
  MapEntry('`', '्र'),
  MapEntry('¸', ','),
  MapEntry('Â', '।'),
  MapEntry('Æ', '?'),
];

String _shushaToUnicode(String input) {
  final buf = StringBuffer();
  var i = 0;
  while (i < input.length) {
    final ch = input[i];
    if (ch == ' ' || ch == '\n' || ch == '\t' || ch == '\r') {
      buf.write(ch);
      i++;
      continue;
    }
    if (ch == '-') {
      // In Shusha, ASCII `-` after a Devanagari character is reph (`र्`),
      // whereas `–` (U+2013) is a real dash.
      final cur = buf.toString();
      final m = RegExp(
        r'((?:[\u0915-\u0939\u0958-\u095F]\u093C?\u094D)*[\u0915-\u0939\u0958-\u095F]\u093C?[\u093E-\u094C\u0901-\u0903]*)$',
      ).firstMatch(cur);
      if (m != null) {
        final prefix = cur.substring(0, m.start);
        final syllable = m.group(1)!;
        buf.clear();
        buf.write(prefix);
        buf.write('र्');
        buf.write(syllable);
      } else {
        buf.write('-');
      }
      i++;
      continue;
    }
    if (ch == 'i') {
      // Visual-order `i` (`ि`) before consonant/conjunct.
      i++;
      final start = buf.length;
      if (i < input.length) {
        var matched = false;
        for (final entry in _shushaPairs) {
          if (input.startsWith(entry.key, i)) {
            buf.write(entry.value);
            i += entry.key.length;
            matched = true;
            break;
          }
        }
        if (!matched) {
          buf.write(input[i]);
          i++;
        }
        while (buf.toString().endsWith('्') && i < input.length) {
          var sub = false;
          for (final entry in _shushaPairs) {
            if (input.startsWith(entry.key, i)) {
              buf.write(entry.value);
              i += entry.key.length;
              sub = true;
              break;
            }
          }
          if (!sub) break;
        }
      }
      if (buf.length > start) {
        buf.write('ि');
      } else {
        buf.write('i');
      }
      continue;
    }

    var matched = false;
    for (final entry in _shushaPairs) {
      if (input.startsWith(entry.key, i)) {
        buf.write(entry.value);
        i += entry.key.length;
        matched = true;
        break;
      }
    }
    if (!matched) {
      buf.write(ch);
      i++;
    }
  }
  return buf
      .toString()
      // Remove redundant halants before vowel matras.
      .replaceAllMapped(
        RegExp(r'([\u0915-\u0939])\u094D([\u093E-\u094C\u0901-\u0903])'),
        (m) => '${m.group(1)}${m.group(2)}',
      )
      // Relocate nasal `ँ` (`\u0901`) if emitted before `ु`/`ू` (`hÐU` -> `हूँ`).
      .replaceAllMapped(
        RegExp(r'\u0901([\u0941\u0942])'),
        (m) => '${m.group(1)}\u0901',
      );
}

// Ordered longest-first Kruti Dev 010 -> Unicode Devanagari substitution pairs.
const List<MapEntry<String, String>> _krutiPairs = [
  MapEntry('ks', 'ो'),
  MapEntry('kS', 'ौ'),
  MapEntry('vkS', 'औ'),
  MapEntry('vks', 'ओ'),
  MapEntry('vk', 'आ'),
  MapEntry('v', 'अ'),
  MapEntry('bZ', 'ई'),
  MapEntry('b', 'इ'),
  MapEntry('mQ', 'ऊ'),
  MapEntry('Å', 'ऊ'),
  MapEntry('m', 'उ'),
  MapEntry(',s', 'ऐ'),
  MapEntry(',', 'ए'),
  MapEntry('½', 'ऋ'),
  MapEntry('d`', 'कृ'),
  MapEntry('D;', 'क्य'),
  MapEntry('D', 'क्'),
  MapEntry('d', 'क'),
  MapEntry('[k', 'ख'),
  MapEntry('[', 'ख्'),
  MapEntry('xk', 'ग'),
  MapEntry('x', 'ग्'),
  MapEntry('?k', 'घ'),
  MapEntry('?', 'घ्'),
  MapEntry('³', 'ङ'),
  MapEntry('pk', 'चा'),
  MapEntry('P', 'च्'),
  MapEntry('p', 'च'),
  MapEntry('N', 'छ'),
  MapEntry('tk', 'जा'),
  MapEntry('T', 'ज्'),
  MapEntry('t', 'ज'),
  MapEntry('>k', 'झ'),
  MapEntry('>', 'झ्'),
  MapEntry('¥', 'ञ'),
  MapEntry('V', 'ट'),
  MapEntry('B', 'ठ'),
  MapEntry('M+', 'ड़'),
  MapEntry('M', 'ड'),
  MapEntry('<+', 'ढ़'),
  MapEntry('<', 'ढ'),
  MapEntry('.k', 'ण'),
  MapEntry('.', 'ण्'),
  MapEntry('rk', 'ता'),
  MapEntry('R', 'त्'),
  MapEntry('r', 'त'),
  MapEntry('Fk', 'थ'),
  MapEntry('F', 'थ्'),
  MapEntry('nk', 'दा'),
  MapEntry('n', 'द'),
  MapEntry('/k', 'ध'),
  MapEntry('/', 'ध्'),
  MapEntry('uk', 'ना'),
  MapEntry('U', 'न्'),
  MapEntry('u', 'न'),
  MapEntry('ik', 'पा'),
  MapEntry('I', 'प्'),
  MapEntry('i', 'प'),
  MapEntry('Qk', 'फा'),
  MapEntry('Q', 'फ'),
  MapEntry('ck', 'बा'),
  MapEntry('C', 'ब्'),
  MapEntry('c', 'ब'),
  MapEntry('Hk', 'भ'),
  MapEntry('H', 'भ्'),
  MapEntry('ek', 'मा'),
  MapEntry('E', 'म्'),
  MapEntry('e', 'म'),
  MapEntry(';k', 'या'),
  MapEntry(';', 'य'),
  MapEntry('j', 'र'),
  MapEntry('yk', 'ला'),
  MapEntry('Y', 'ल्'),
  MapEntry('y', 'ल'),
  MapEntry('ok', 'वा'),
  MapEntry('O', 'व्'),
  MapEntry('o', 'व'),
  MapEntry('\'k', 'श'),
  MapEntry('\'', 'श्'),
  MapEntry('"k', 'ष'),
  MapEntry('"', 'ष्'),
  MapEntry('lk', 'सा'),
  MapEntry('L', 'स्'),
  MapEntry('l', 'स'),
  MapEntry('g', 'ह'),
  MapEntry('{k', 'क्ष'),
  MapEntry('{', 'क्ष्'),
  MapEntry('=k', 'त्र'),
  MapEntry('=', 'त्र्'),
  MapEntry('K', 'ज्ञ'),
  MapEntry('J', 'श्र'),
  MapEntry('Ø', 'क्र'),
  MapEntry('iz', 'प्र'),
  MapEntry('nz', 'द्र'),
  MapEntry('k', 'ा'),
  MapEntry('h', 'ी'),
  MapEntry('q', 'ु'),
  MapEntry('w', 'ू'),
  MapEntry('`', 'ृ'),
  MapEntry('s', 'े'),
  MapEntry('S', 'ै'),
  MapEntry('a', 'ं'),
  MapEntry('¡', 'ँ'),
  MapEntry('%', 'ः'),
  MapEntry('~', '्'),
  MapEntry('A', '।'),
  MapEntry('+', '़'),
];

String _krutiDevToUnicode(String input) {
  final buf = StringBuffer();
  var i = 0;
  while (i < input.length) {
    final ch = input[i];
    if (ch == ' ' || ch == '\n' || ch == '\t' || ch == '\r') {
      buf.write(ch);
      i++;
      continue;
    }
    if (ch == 'f') {
      i++;
      final nextStart = buf.length;
      if (i < input.length) {
        var unitMatched = false;
        for (final entry in _krutiPairs) {
          if (input.startsWith(entry.key, i)) {
            buf.write(entry.value);
            i += entry.key.length;
            unitMatched = true;
            break;
          }
        }
        if (!unitMatched) {
          buf.write(input[i]);
          i++;
        }
        while (buf.toString().endsWith('्') && i < input.length) {
          var subMatched = false;
          for (final entry in _krutiPairs) {
            if (input.startsWith(entry.key, i)) {
              buf.write(entry.value);
              i += entry.key.length;
              subMatched = true;
              break;
            }
          }
          if (!subMatched) break;
        }
      }
      if (buf.length > nextStart) {
        buf.write('ि');
      } else {
        buf.write('f');
      }
      continue;
    }

    if (ch == 'Z') {
      final cur = buf.toString();
      final m = RegExp(
        r'([\u0915-\u0939\u0958-\u095F][\u093C\u093E-\u094C\u0902\u0901]*)$',
      ).firstMatch(cur);
      if (m != null) {
        final prefix = cur.substring(0, m.start);
        final syllable = m.group(1)!;
        buf.clear();
        buf.write(prefix);
        buf.write('र्');
        buf.write(syllable);
      } else {
        buf.write('र्');
      }
      i++;
      continue;
    }

    var matched = false;
    for (final entry in _krutiPairs) {
      if (input.startsWith(entry.key, i)) {
        buf.write(entry.value);
        i += entry.key.length;
        matched = true;
        break;
      }
    }
    if (!matched) {
      buf.write(ch);
      i++;
    }
  }
  return buf.toString();
}
