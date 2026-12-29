/// Normalizes locale tags (`ar_EG`, `ar-SA`, `vi_VN`, `en_US`) to lowercase base language code.
String normalizeLocaleCode(String raw) {
  final clean = raw.trim().toLowerCase().replaceAll('_', '-');
  if (clean.isEmpty) return 'en';
  final base = clean.split('-').first.trim();
  return base.isEmpty ? 'en' : base;
}

/// Whether [locale] is a right-to-left language (used before async catalog hydration finishes).
bool isRtlLocaleCode(String locale) => switch (normalizeLocaleCode(locale)) {
  'ar' || 'he' || 'fa' || 'ur' || 'ps' || 'sd' || 'yi' => true,
  _ => false,
};

/// Wraps arbitrary-language [text] in a Unicode First-Strong Isolate (FSI ... PDI, UAX #9).
String bidiIsolateAuto(String text) => '\u2068$text\u2069';

/// Wraps inherently left-to-right [text] in a Unicode LTR Isolate (LRI ... PDI, UAX #9).
String bidiIsolateLtr(String text) => '\u2066$text\u2069';

/// Pure-Dart CLDR cardinal plural category resolver (en, vi, ar + standard CLDR formulas).
enum PluralCategory { zero, one, two, few, many, other }

PluralCategory resolveCldrPlural(String languageCode, num value) {
  if (!value.isFinite) return PluralCategory.other;
  final n = value.abs();
  final i = n.truncate();
  final isInt = n == i;

  return switch (normalizeLocaleCode(languageCode)) {
    'vi' || 'ja' || 'ko' || 'zh' || 'th' => PluralCategory.other,
    'ar' => _resolveArabicPlural(n, i, isInt),
    'fr' ||
    'pt' => (i == 0 || i == 1) ? PluralCategory.one : PluralCategory.other,
    _ => (isInt && i == 1) ? PluralCategory.one : PluralCategory.other,
  };
}

PluralCategory _resolveArabicPlural(num n, int i, bool isInt) {
  if (n == 0) return PluralCategory.zero;
  if (n == 1) return PluralCategory.one;
  if (n == 2) return PluralCategory.two;
  if (!isInt) return PluralCategory.other;
  final mod100 = i % 100;
  if (mod100 >= 3 && mod100 <= 10) return PluralCategory.few;
  if (mod100 >= 11 && mod100 <= 99) return PluralCategory.many;
  return PluralCategory.other;
}

/// Pure-Dart runtime ICU MessageFormat evaluator supporting `{var}`, `{n, plural, ...}`,
/// and `{v, select, ...}` with nested braces for zero-restart OTA locale packs (ADR-0007).
String evaluateIcuMessage(
  String pattern,
  String locale,
  Map<String, Object?> args,
) {
  if (args.isEmpty && !pattern.contains('{')) return pattern;
  return _evalSegment(pattern, locale, args, null);
}

String _evalSegment(
  String input,
  String locale,
  Map<String, Object?> args,
  num? pluralValue,
) {
  final out = StringBuffer();
  var idx = 0;
  while (idx < input.length) {
    final ch = input[idx];
    if (ch == '#' && pluralValue != null) {
      out.write(pluralValue);
      idx++;
      continue;
    }
    if (ch != '{') {
      out.write(ch);
      idx++;
      continue;
    }
    final closeIdx = _findMatchingBrace(input, idx);
    if (closeIdx == -1) {
      out.write(input.substring(idx));
      break;
    }
    out.write(
      _evalPlaceholder(input.substring(idx + 1, closeIdx), locale, args),
    );
    idx = closeIdx + 1;
  }
  return out.toString();
}

String _evalPlaceholder(String expr, String locale, Map<String, Object?> args) {
  final firstComma = expr.indexOf(',');
  final name = (firstComma == -1 ? expr : expr.substring(0, firstComma)).trim();
  final rest = firstComma == -1 ? '' : expr.substring(firstComma + 1);
  final secondComma = rest.indexOf(',');
  if (firstComma == -1 || secondComma == -1) {
    return '${args[name] ?? '{$name}'}';
  }
  final kind = rest.substring(0, secondComma).trim();
  final body = rest.substring(secondComma + 1).trim();
  final rawValue = args[name];

  if (kind == 'plural') {
    final parsed = rawValue is num ? rawValue : num.tryParse('$rawValue') ?? 0;
    final finite = parsed.isFinite;
    final numValue = finite ? parsed : 0;
    final options = _parseBranches(body);
    final exactKey = finite
        ? '=${numValue is int || numValue == numValue.truncate() ? numValue.truncate() : numValue}'
        : '';
    final category = finite
        ? resolveCldrPlural(locale, numValue).name
        : PluralCategory.other.name;
    final chosen =
        options[exactKey] ?? options[category] ?? options['other'] ?? '';
    return _evalSegment(chosen, locale, args, numValue);
  }
  if (kind == 'select') {
    final options = _parseBranches(body);
    final chosen = options['${rawValue ?? 'other'}'] ?? options['other'] ?? '';
    return _evalSegment(chosen, locale, args, null);
  }
  return '${rawValue ?? '{$name}'}';
}

const int _kMaxBranchCacheEntries = 128;
final Map<String, Map<String, String>> _kBranchCache =
    <String, Map<String, String>>{};

Map<String, String> _parseBranches(String body) {
  final cached = _kBranchCache[body];
  if (cached != null) return cached;
  final branches = <String, String>{};
  var i = 0;
  while (i < body.length) {
    while (i < body.length && body[i].trim().isEmpty) {
      i++;
    }
    if (i >= body.length) break;
    final braceStart = body.indexOf('{', i);
    if (braceStart == -1) break;
    final key = body.substring(i, braceStart).trim();
    final braceEnd = _findMatchingBrace(body, braceStart);
    if (braceEnd == -1) break;
    branches[key] = body.substring(braceStart + 1, braceEnd);
    i = braceEnd + 1;
  }
  if (_kBranchCache.length >= _kMaxBranchCacheEntries) {
    _kBranchCache.remove(_kBranchCache.keys.first);
  }
  return _kBranchCache[body] = branches;
}

int _findMatchingBrace(String text, int openIndex) {
  var depth = 0;
  for (var i = openIndex; i < text.length; i++) {
    if (text[i] == '{') {
      depth++;
    } else if (text[i] == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}
