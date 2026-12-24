import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'l10n_keys.g.dart';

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

  switch (normalizeLocaleCode(languageCode)) {
    case 'vi' || 'ja' || 'ko' || 'zh' || 'th':
      return PluralCategory.other;
    case 'ar':
      if (n == 0) return PluralCategory.zero;
      if (n == 1) return PluralCategory.one;
      if (n == 2) return PluralCategory.two;
      if (isInt) {
        final mod100 = i % 100;
        if (mod100 >= 3 && mod100 <= 10) return PluralCategory.few;
        if (mod100 >= 11 && mod100 <= 99) return PluralCategory.many;
      }
      return PluralCategory.other;
    case 'fr' || 'pt':
      return (i == 0 || i == 1) ? PluralCategory.one : PluralCategory.other;
    default:
      // English, German, Spanish, Italian, Dutch, etc.
      return (isInt && i == 1) ? PluralCategory.one : PluralCategory.other;
  }
}

/// Pure-Dart runtime ICU MessageFormat evaluator supporting `{var}`, `{n, plural, ...}`,
/// and `{v, select, ...}` with nested braces for zero-restart OTA locale packs (ADR-0007).
String evaluateIcuMessage(
  String pattern,
  String locale,
  Map<String, Object?> args,
) {
  // Zero-allocation fast path for the ~95% of UI labels with no ICU placeholders.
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

    final expr = input.substring(idx + 1, closeIdx);
    out.write(_evalPlaceholder(expr, locale, args));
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
    final key = '${rawValue ?? 'other'}';
    final options = _parseBranches(body);
    final chosen = options[key] ?? options['other'] ?? '';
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

/// Parsed single-locale catalog loaded from bundled assets or signed Track-A OTA packs.
class BistreLocaleCatalog {
  const BistreLocaleCatalog({
    required this.locale,
    required this.direction,
    required this.messages,
  });

  final String locale;
  final TextDirection direction;
  final Map<String, String> messages;

  factory BistreLocaleCatalog.fromJsonString(String rawJson) {
    final decoded = jsonDecode(rawJson) as Map<String, dynamic>;
    final locale = decoded['locale'] as String;
    final dirStr = decoded['direction'] as String;
    final entries = decoded['entries'] as Map<String, dynamic>;
    final msgs = <String, String>{};
    for (final entry in entries.entries) {
      final value = entry.value;
      final msg = value is Map<String, dynamic> ? value['message'] : value;
      if (msg is String) msgs[entry.key] = msg;
    }
    return BistreLocaleCatalog(
      locale: normalizeLocaleCode(locale),
      direction: dirStr == 'rtl' ? TextDirection.rtl : TextDirection.ltr,
      messages: Map<String, String>.unmodifiable(msgs),
    );
  }
}

/// Live localization controller supporting instant locale switching and zero-restart OTA locale packs.
class BistreLocalizationController extends ChangeNotifier {
  BistreLocalizationController({
    required Map<String, BistreLocaleCatalog> catalogs,
    String initialLocale = 'en',
    List<String>? bundledLocales,
    AssetBundle? assetBundle,
  }) : _catalogs = <String, BistreLocaleCatalog>{
         for (final e in catalogs.entries) normalizeLocaleCode(e.key): e.value,
       },
       _bundledLocales = List<String>.unmodifiable(
         (bundledLocales ?? catalogs.keys.toList()).map(normalizeLocaleCode),
       ),
       _assetBundle = assetBundle,
       _desiredLocale = normalizeLocaleCode(initialLocale),
       _activeLocale = 'en' {
    if (_catalogs.containsKey(_desiredLocale)) {
      _activeLocale = _desiredLocale;
    }
  }

  static const BistreLocaleCatalog _emptyFallback = BistreLocaleCatalog(
    locale: 'en',
    direction: TextDirection.ltr,
    messages: <String, String>{},
  );

  /// Creates a zero-I/O controller ready for immediate `runApp` mount; infers initial
  /// locale and RTL directionality from the platform locale before async hydration.
  factory BistreLocalizationController.deferred({
    AssetBundle? bundle,
    String? initialLocale,
  }) => BistreLocalizationController(
    catalogs: const <String, BistreLocaleCatalog>{'en': _emptyFallback},
    initialLocale:
        initialLocale ?? PlatformDispatcher.instance.locale.toLanguageTag(),
    bundledLocales: const <String>['en'],
    assetBundle: bundle ?? rootBundle,
  );

  final Map<String, BistreLocaleCatalog> _catalogs;
  List<String> _bundledLocales;
  final AssetBundle? _assetBundle;
  final Set<String> _loadingLocales = <String>{};
  String _activeLocale, _desiredLocale;
  bool _disposed = false, _hydrated = false;

  String get activeLocale => _activeLocale;

  BistreLocaleCatalog get currentCatalog =>
      _catalogs[_activeLocale] ?? _catalogs['en'] ?? _emptyFallback;

  TextDirection get textDirection {
    final cat = _catalogs[_activeLocale];
    if (cat != null && cat.messages.isNotEmpty) return cat.direction;
    return isRtlLocaleCode(_desiredLocale)
        ? TextDirection.rtl
        : (cat?.direction ?? TextDirection.ltr);
  }

  /// Switches active locale instantaneously when already cached, or lazy-loads the bundled
  /// locale catalog from Flutter assets on first switch (saving ~65% startup l10n RAM/I/O).
  void setLocale(String locale) => unawaited(setLocaleAndLoad(locale));

  /// Switches active locale and awaits lazy catalog loading when not yet cached.
  Future<void> setLocaleAndLoad(String locale) async {
    if (_disposed) return;
    final norm = normalizeLocaleCode(locale);
    _desiredLocale = norm;
    if (_activeLocale == norm &&
        (_catalogs[norm]?.messages.isNotEmpty ?? false)) {
      return;
    }
    if (_catalogs.containsKey(norm)) {
      _activeLocale = norm;
      notifyListeners();
      return;
    }
    if (_bundledLocales.contains(norm) && _assetBundle != null) {
      await _loadBundledLocaleAndActivate(norm);
    }
  }

  Future<void> _loadBundledLocaleAndActivate(String locale) async {
    if (!_loadingLocales.add(locale)) return;
    try {
      final raw = await _assetBundle!.loadString(
        'assets/l10n/$locale.bistre-l10n.json',
        cache: false,
      );
      if (_disposed) return;
      _catalogs[locale] = BistreLocaleCatalog.fromJsonString(raw);
      if (_desiredLocale == locale && _activeLocale != locale) {
        _activeLocale = locale;
        notifyListeners();
      }
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal l10n load ($locale): $e');
    } finally {
      _loadingLocales.remove(locale);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Whether [dotKey] exists in the active catalog or English fallback.
  bool hasKey(String dotKey) =>
      currentCatalog.messages.containsKey(dotKey) ||
      (_catalogs['en']?.messages.containsKey(dotKey) ?? false);

  /// Resolves a compile-time checked `L10nKey` with optional ICU arguments.
  String t(L10nKey key, [Map<String, Object?> args = const {}]) =>
      tRawKey(key.key, args);

  /// Resolves a Rust-emitted `DiagnosticKey` dot-key (e.g. `diag.storage.disk_full`) safely.
  String tRawKey(String dotKey, [Map<String, Object?> args = const {}]) {
    final pattern =
        currentCatalog.messages[dotKey] ??
        _catalogs['en']?.messages[dotKey] ??
        dotKey;
    return evaluateIcuMessage(pattern, _activeLocale, args);
  }

  /// Joins short meta fragments (`Inter · 15px`) with the locale's separator. Each fragment is
  /// wrapped in a Unicode first-strong isolate so LTR names inside RTL text (and the reverse)
  /// keep their order.
  String joinMeta(Iterable<String> parts) => parts
      .where((p) => p.isNotEmpty)
      .map(isolate)
      .join(t(L10nKey.appMetaSeparator));

  /// Formats a large integer compactly using localized thousand/million units.
  String compactCount(int n) {
    final sign = n < 0 ? '-' : '';
    final abs = n.abs();
    if (abs < 1000) return '$n';
    final millions = abs >= 1000000;
    final scaled = (abs / (millions ? 1000000 : 1000)).toStringAsFixed(
      millions || abs < 10000 ? 1 : 0,
    );
    return t(
      millions ? L10nKey.appCompactMillions : L10nKey.appCompactThousands,
      <String, Object?>{'value': '$sign$scaled'},
    );
  }

  /// Formats [dt] as 24-hour (`HH:mm`) or localized 12-hour (`h:mm AM`/`PM`).
  String formatClockTime(DateTime dt, {required bool use24Hour}) {
    final rtl = textDirection == TextDirection.rtl;
    final mm = dt.minute.toString().padLeft(2, '0');
    if (use24Hour) {
      final hh = dt.hour.toString().padLeft(2, '0');
      return rtl ? isolateLtr('$hh:$mm') : '$hh:$mm';
    }
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final digits = rtl ? isolateLtr('$h12:$mm') : '$h12:$mm';
    final period = t(dt.hour >= 12 ? L10nKey.appTimePm : L10nKey.appTimeAm);
    return '$digits $period';
  }

  /// A file size in the locale's units: bytes, KB, MB, then GB (1 KB = 1024 bytes).
  String fileSize(int bytes) {
    const units = <(int, L10nKey, int)>[
      (1024 * 1024 * 1024, L10nKey.appSizeGb, 2),
      (1024 * 1024, L10nKey.appSizeMb, 2),
      (1024, L10nKey.appSizeKb, 1),
    ];
    for (final (scale, key, decimals) in units) {
      if (bytes >= scale) {
        return t(key, {'size': (bytes / scale).toStringAsFixed(decimals)});
      }
    }
    return t(L10nKey.appSizeBytes, {'size': '$bytes'});
  }

  /// Formats an elapsed duration in localized compact units:
  /// `<60s` -> `Ns` (or `N.Ns` when [subSecondDecimals] and `<10s`),
  /// `>=60s` -> `Xm Ys` (omitting `0s`), `>=60m` -> `Xh Ym`, `>=24h` -> `Xd Yh`.
  String formatDuration(int ms, {bool subSecondDecimals = false}) {
    final safeMs = ms < 0 ? 0 : ms;
    if (subSecondDecimals && safeMs < 10000) {
      return t(L10nKey.usageUnitSeconds, {
        'value': (safeMs / 1000.0).toStringAsFixed(1),
      });
    }
    final s = safeMs ~/ 1000;
    const units = <(int, int, L10nKey, L10nKey)>[
      (86400, 3600, L10nKey.usageUnitDays, L10nKey.usageUnitHours),
      (3600, 60, L10nKey.usageUnitHours, L10nKey.usageUnitMinutes),
      (60, 1, L10nKey.usageUnitMinutes, L10nKey.usageUnitSeconds),
    ];
    for (final (majDiv, minDiv, majK, minK) in units) {
      if (s >= majDiv) {
        final maj = t(majK, {'value': '${s ~/ majDiv}'});
        final minor = (s % majDiv) ~/ minDiv;
        return minor == 0
            ? maj
            : t(L10nKey.usageDurationCompound, {
                'major': maj,
                'minor': t(minK, {'value': '$minor'}),
              });
      }
    }
    return t(L10nKey.usageUnitSeconds, {'value': '$s'});
  }

  /// [text] as its own direction run (Unicode first-strong isolate), so a Latin name next
  /// to Arabic text keeps its place in either direction.
  String isolate(String text) => bidiIsolateAuto(text);

  /// Inherently left-to-right [text] (currency, URLs, code, technical tokens) wrapped in LRI.
  String isolateLtr(String text) => bidiIsolateLtr(text);

  static Future<(List<String>, Map<String, BistreLocaleCatalog>)>
  _readBundledCatalogs(AssetBundle bundle, String desiredLocale) async {
    final (manifestRaw, enRaw) = await (
      bundle.loadString('assets/l10n/manifest.json', cache: false),
      bundle
          .loadString('assets/l10n/en.bistre-l10n.json', cache: false)
          .then<String?>((raw) => raw, onError: (Object _) => null),
    ).wait;
    final locales =
        ((jsonDecode(manifestRaw) as Map<String, dynamic>)['locales']
                as List<dynamic>)
            .cast<String>();
    final eager = <String>{
      if (locales.contains('en')) 'en',
      if (locales.contains(desiredLocale)) desiredLocale,
    };
    if (eager.isEmpty && locales.isNotEmpty) eager.add(locales.first);
    final hasEn = enRaw != null && eager.remove('en');
    final rest = await Future.wait([
      for (final c in eager)
        bundle
            .loadString('assets/l10n/$c.bistre-l10n.json', cache: false)
            .then((r) => MapEntry(c, BistreLocaleCatalog.fromJsonString(r))),
    ]);
    return (
      locales,
      <String, BistreLocaleCatalog>{
        if (hasEn) 'en': BistreLocaleCatalog.fromJsonString(enRaw),
        for (final e in rest) e.key: e.value,
      },
    );
  }

  /// Asynchronously loads bundled `en` (and [_desiredLocale] when different)
  /// after `runApp` so startup never blocks Frame 1 on asset I/O.
  Future<void> hydrateBundled() async {
    if (_hydrated || _disposed) return;
    _hydrated = true;
    try {
      final (locales, loaded) = await _readBundledCatalogs(
        _assetBundle ?? rootBundle,
        _desiredLocale,
      );
      if (_disposed) return;
      _bundledLocales = List<String>.unmodifiable(locales);
      _catalogs.addAll(loaded);
      _activeLocale = _catalogs.containsKey(_desiredLocale)
          ? _desiredLocale
          : (_catalogs.containsKey('en') ? 'en' : _activeLocale);
      notifyListeners();
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal deferred l10n hydration: $e');
    }
  }

  static final RegExp _kStructuredDiagCodeRe = RegExp(
    r'^(?:diag\.[a-z0-9_.]+|[a-zA-Z0-9]+(?:[_.:/-][a-zA-Z0-9]+)+)$',
  );

  /// Resolves a diagnostic code to its localized message, or falls back to the
  /// unknown-code message with LTR-isolated code text.
  String resolveDiagnosticText(String code) => hasKey(code)
      ? tRawKey(code)
      : t(L10nKey.chatDiagUnknownCode, {'detail': isolateLtr(code)});

  /// Formats an optional diagnostic reason, localizing structured codes and
  /// isolating freeform text per UAX #9.
  String formatDiagnosticReason(String raw) {
    final reason = raw.trim();
    if (hasKey(reason) || _kStructuredDiagCodeRe.hasMatch(reason)) {
      return resolveDiagnosticText(reason);
    }
    return t(L10nKey.chatDiagProviderReason, {'reason': isolate(reason)});
  }

  /// Loads `en` (plus `initialLocale` when different) at startup and defers other bundled
  /// catalogs (`vi`, `ar`) until selected via [setLocale].
  static Future<BistreLocalizationController> loadBundled({
    AssetBundle? bundle,
    String initialLocale = 'en',
  }) async {
    final norm = normalizeLocaleCode(initialLocale);
    final effectiveBundle = bundle ?? rootBundle;
    final (locales, catalogs) = await _readBundledCatalogs(
      effectiveBundle,
      norm,
    );
    return BistreLocalizationController(
      catalogs: catalogs,
      initialLocale: norm,
      bundledLocales: locales,
      assetBundle: effectiveBundle,
    );
  }
}

/// Inherited scope exposing live localization strings and RTL directionality.
class BistreLocalizations
    extends InheritedNotifier<BistreLocalizationController> {
  const BistreLocalizations({
    super.key,
    required BistreLocalizationController controller,
    required super.child,
  }) : super(notifier: controller);

  static BistreLocalizationController of(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<BistreLocalizations>();
    assert(scope != null, 'BistreLocalizations scope missing above context.');
    return scope!.notifier!;
  }

  static BistreLocalizationController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
      ?.notifier;
}
