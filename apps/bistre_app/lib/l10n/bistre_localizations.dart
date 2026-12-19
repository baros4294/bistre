import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'l10n_keys.g.dart';

/// Pure-Dart CLDR cardinal plural category resolver (en, vi, ar + standard CLDR formulas).
enum PluralCategory { zero, one, two, few, many, other }

PluralCategory resolveCldrPlural(String languageCode, num value) {
  final n = value.abs();
  final i = n.truncate();
  final isInt = n == i;

  switch (languageCode.toLowerCase()) {
    case 'vi':
    case 'ja':
    case 'ko':
    case 'zh':
    case 'th':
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
    case 'fr':
    case 'pt':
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
  if (firstComma == -1) {
    final name = expr.trim();
    return '${args[name] ?? '{$name}'}';
  }

  final name = expr.substring(0, firstComma).trim();
  final rest = expr.substring(firstComma + 1);
  final secondComma = rest.indexOf(',');
  if (secondComma == -1) {
    return '${args[name] ?? '{$name}'}';
  }

  final kind = rest.substring(0, secondComma).trim();
  final body = rest.substring(secondComma + 1).trim();
  final rawValue = args[name];

  if (kind == 'plural') {
    final numValue = rawValue is num
        ? rawValue
        : num.tryParse('$rawValue') ?? 0;
    final options = _parseBranches(body);
    final exactKey =
        '=${numValue is int || numValue == numValue.truncate() ? numValue.truncate() : numValue}';
    final category = resolveCldrPlural(locale.split('-').first, numValue).name;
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
      if (value is Map<String, dynamic>) {
        final msg = value['message'];
        if (msg is String) {
          msgs[entry.key] = msg;
        }
      } else if (value is String) {
        msgs[entry.key] = value;
      }
    }
    return BistreLocaleCatalog(
      locale: locale,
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
  }) : _catalogs = Map<String, BistreLocaleCatalog>.from(catalogs),
       _bundledLocales = List<String>.unmodifiable(
         bundledLocales ?? catalogs.keys.toList(),
       ),
       _assetBundle = assetBundle,
       _activeLocale = catalogs.containsKey(initialLocale)
           ? initialLocale
           : 'en',
       _desiredLocale = catalogs.containsKey(initialLocale)
           ? initialLocale
           : 'en';

  static const BistreLocaleCatalog _emptyFallback = BistreLocaleCatalog(
    locale: 'en',
    direction: TextDirection.ltr,
    messages: <String, String>{},
  );

  /// Creates a zero-I/O controller ready for immediate `runApp` mount; call
  /// [hydrateBundled] asynchronously after Frame 1 to load bundled catalogs.
  factory BistreLocalizationController.deferred({
    AssetBundle? bundle,
    String initialLocale = 'en',
  }) => BistreLocalizationController(
    catalogs: const <String, BistreLocaleCatalog>{'en': _emptyFallback},
    initialLocale: initialLocale,
    bundledLocales: const <String>['en'],
    assetBundle: bundle ?? rootBundle,
  );

  final Map<String, BistreLocaleCatalog> _catalogs;
  List<String> _bundledLocales;
  final AssetBundle? _assetBundle;
  final Set<String> _loadingLocales = <String>{};
  String _activeLocale;
  String _desiredLocale;
  bool _disposed = false;
  bool _hydrated = false;

  String get activeLocale => _activeLocale;

  BistreLocaleCatalog get currentCatalog =>
      _catalogs[_activeLocale] ?? _catalogs['en'] ?? _emptyFallback;

  TextDirection get textDirection => currentCatalog.direction;

  /// Switches active locale instantaneously when already cached, or lazy-loads the bundled
  /// locale catalog from Flutter assets on first switch (saving ~65% startup l10n RAM/I/O).
  void setLocale(String locale) {
    if (_disposed) return;
    _desiredLocale = locale;
    if (_activeLocale == locale) return;
    if (_catalogs.containsKey(locale)) {
      _activeLocale = locale;
      notifyListeners();
      return;
    }
    if (_bundledLocales.contains(locale) && _assetBundle != null) {
      unawaited(_loadBundledLocaleAndActivate(locale));
    }
  }

  Future<void> _loadBundledLocaleAndActivate(String locale) async {
    if (!_loadingLocales.add(locale)) return;
    try {
      final raw = await _assetBundle!.loadString(
        'assets/l10n/$locale.bistre-l10n.json',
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

  /// Resolves a compile-time checked `L10nKey` with optional ICU arguments.
  String t(L10nKey key, [Map<String, Object?> args = const {}]) {
    return tRawKey(key.key, args);
  }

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

  /// Formats a large integer compactly (`1.2M`, `12k`, `1.5k`, `420`).
  String compactCount(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(n >= 10000 ? 0 : 1)}k';
    return '$n';
  }

  /// A file size in the locale's units: bytes, KB, MB, then GB (1 KB = 1024 bytes).
  String fileSize(int bytes) {
    const kb = 1024;
    const mb = kb * kb;
    const gb = mb * kb;
    if (bytes < kb) return t(L10nKey.appSizeBytes, {'size': '$bytes'});
    if (bytes < mb) {
      return t(L10nKey.appSizeKb, {'size': (bytes / kb).toStringAsFixed(1)});
    }
    if (bytes < gb) {
      return t(L10nKey.appSizeMb, {'size': (bytes / mb).toStringAsFixed(2)});
    }
    return t(L10nKey.appSizeGb, {'size': (bytes / gb).toStringAsFixed(2)});
  }

  /// Formats an elapsed duration in localized compact units:
  /// `<60s` -> `Ns` (or `N.Ns` when [subSecondDecimals] and `<10s`),
  /// `>=60s` -> `Xm Ys` (omitting `0s`),
  /// `>=60m` -> `Xh Ym` (omitting `0m`),
  /// `>=24h` -> `Xd Yh` (omitting `0h`).
  String formatDuration(int ms, {bool subSecondDecimals = false}) {
    final safeMs = ms < 0 ? 0 : ms;
    if (subSecondDecimals && safeMs < 10000) {
      final secs = (safeMs / 1000.0).toStringAsFixed(1);
      return t(L10nKey.usageUnitSeconds, <String, Object?>{'value': secs});
    }
    final totalSeconds = safeMs ~/ 1000;
    if (totalSeconds < 60) {
      return t(L10nKey.usageUnitSeconds, <String, Object?>{
        'value': '$totalSeconds',
      });
    }
    const secondsPerMinute = 60;
    const secondsPerHour = 3600;
    const secondsPerDay = 86400;
    if (totalSeconds < secondsPerHour) {
      final minutes = totalSeconds ~/ secondsPerMinute;
      final remSeconds = totalSeconds % secondsPerMinute;
      final major = t(L10nKey.usageUnitMinutes, <String, Object?>{
        'value': '$minutes',
      });
      if (remSeconds == 0) return major;
      final minor = t(L10nKey.usageUnitSeconds, <String, Object?>{
        'value': '$remSeconds',
      });
      return t(L10nKey.usageDurationCompound, <String, Object?>{
        'major': major,
        'minor': minor,
      });
    }
    if (totalSeconds < secondsPerDay) {
      final hours = totalSeconds ~/ secondsPerHour;
      final remMinutes = (totalSeconds % secondsPerHour) ~/ secondsPerMinute;
      final major = t(L10nKey.usageUnitHours, <String, Object?>{
        'value': '$hours',
      });
      if (remMinutes == 0) return major;
      final minor = t(L10nKey.usageUnitMinutes, <String, Object?>{
        'value': '$remMinutes',
      });
      return t(L10nKey.usageDurationCompound, <String, Object?>{
        'major': major,
        'minor': minor,
      });
    }
    final days = totalSeconds ~/ secondsPerDay;
    final remHours = (totalSeconds % secondsPerDay) ~/ secondsPerHour;
    final major = t(L10nKey.usageUnitDays, <String, Object?>{'value': '$days'});
    if (remHours == 0) return major;
    final minor = t(L10nKey.usageUnitHours, <String, Object?>{
      'value': '$remHours',
    });
    return t(L10nKey.usageDurationCompound, <String, Object?>{
      'major': major,
      'minor': minor,
    });
  }

  /// [text] as its own direction run (Unicode first-strong isolate), so a Latin name next
  /// to Arabic text keeps its place in either direction.
  String isolate(String text) => '\u2068$text\u2069';

  /// Asynchronously loads bundled `en` (and [_desiredLocale] when different)
  /// after `runApp` so startup never blocks Frame 1 on asset I/O.
  Future<void> hydrateBundled() async {
    if (_hydrated || _disposed) return;
    _hydrated = true;
    final bundle = _assetBundle ?? rootBundle;
    try {
      final manifestRaw = await bundle.loadString('assets/l10n/manifest.json');
      if (_disposed) return;
      final manifest = jsonDecode(manifestRaw) as Map<String, dynamic>;
      final locales = (manifest['locales'] as List<dynamic>).cast<String>();
      _bundledLocales = List<String>.unmodifiable(locales);
      final eager = <String>{
        if (locales.contains('en')) 'en',
        if (locales.contains(_desiredLocale)) _desiredLocale,
      };
      if (eager.isEmpty && locales.isNotEmpty) eager.add(locales.first);
      final loaded = await Future.wait<MapEntry<String, BistreLocaleCatalog>>(
        eager.map((code) async {
          final raw = await bundle.loadString(
            'assets/l10n/$code.bistre-l10n.json',
          );
          return MapEntry<String, BistreLocaleCatalog>(
            code,
            BistreLocaleCatalog.fromJsonString(raw),
          );
        }),
      );
      if (_disposed) return;
      for (final entry in loaded) {
        _catalogs[entry.key] = entry.value;
      }
      if (_catalogs.containsKey(_desiredLocale)) {
        _activeLocale = _desiredLocale;
      } else if (_catalogs.containsKey('en')) {
        _activeLocale = 'en';
      }
      notifyListeners();
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal deferred l10n hydration: $e');
    }
  }

  /// Loads `en` (plus `initialLocale` when different) at startup and defers other bundled
  /// catalogs (`vi`, `ar`) until selected via [setLocale].
  static Future<BistreLocalizationController> loadBundled({
    AssetBundle? bundle,
    String initialLocale = 'en',
  }) async {
    final effectiveBundle = bundle ?? rootBundle;
    final manifestRaw = await effectiveBundle.loadString(
      'assets/l10n/manifest.json',
    );
    final manifest = jsonDecode(manifestRaw) as Map<String, dynamic>;
    final locales = (manifest['locales'] as List<dynamic>).cast<String>();
    final eager = <String>{
      if (locales.contains('en')) 'en',
      if (locales.contains(initialLocale)) initialLocale,
    };
    if (eager.isEmpty && locales.isNotEmpty) eager.add(locales.first);
    final catalogs = <String, BistreLocaleCatalog>{};
    for (final code in eager) {
      final raw = await effectiveBundle.loadString(
        'assets/l10n/$code.bistre-l10n.json',
      );
      catalogs[code] = BistreLocaleCatalog.fromJsonString(raw);
    }
    return BistreLocalizationController(
      catalogs: catalogs,
      initialLocale: initialLocale,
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
}
