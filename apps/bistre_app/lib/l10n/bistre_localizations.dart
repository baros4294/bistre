import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';

import '../design/theme/lazy_font_gate.dart';
import 'l10n_catalog_codec.dart';
import 'l10n_catalogs.g.dart';
import 'l10n_icu_runtime.dart';
import 'l10n_keys.g.dart';

export 'l10n_catalog_codec.dart'
    show BistreLocaleCatalog, decodeLocaleCatalogBinGz;
export 'l10n_icu_runtime.dart'
    show
        PluralCategory,
        bidiIsolateAuto,
        bidiIsolateLtr,
        evaluateIcuMessage,
        isRtlLocaleCode,
        normalizeLocaleCode,
        resolveCldrPlural;

/// Live localization controller with synchronous embedded English (`en`) and
/// lazy compressed binary asset hydration (`assets/l10n/<locale>.bin.gz`) for `vi` and `ar`.
class BistreLocalizationController extends ChangeNotifier {
  BistreLocalizationController({
    Map<String, BistreLocaleCatalog>? catalogs,
    String? initialLocale,
    String initialClockFormat = '24h',
    Future<Uint8List> Function(String assetPath)? assetLoader,
  }) : _catalogs = catalogs == null
           ? <String, BistreLocaleCatalog>{'en': embeddedEnglishCatalog}
           : <String, BistreLocaleCatalog>{
               for (final e in catalogs.entries)
                 normalizeLocaleCode(e.key): e.value,
             },
       _assetLoader = assetLoader ?? _defaultAssetLoader,
       _desiredLocale = normalizeLocaleCode(initialLocale ?? 'en'),
       _activeLocale = 'en',
       _clockFormat = _normalizeClockFormat(initialClockFormat) {
    if (_catalogs.containsKey(_desiredLocale)) {
      _activeLocale = _desiredLocale;
    }
    _currentCatalog =
        _catalogs[_activeLocale] ?? _enCatalog ?? embeddedEnglishCatalog;
  }

  static Future<Uint8List> _defaultAssetLoader(String assetPath) async {
    final data = await rootBundle.load(assetPath);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  /// Gzip-compressed `BL10` default English catalog embedded synchronously in Dart
  /// and decoded lazily on first lookup into the indexed UTF-8 byte-slice table.
  static final BistreLocaleCatalog embeddedEnglishCatalog =
      BistreLocaleCatalog.lazyBinGz(
        locale: 'en',
        direction: TextDirection.ltr,
        gzipLatin1: kEnglishMessagesGzipLatin1,
      );

  /// Creates a zero-I/O controller initialized from the platform locale.
  factory BistreLocalizationController.fromPlatformLocale({
    String? initialLocale,
  }) => BistreLocalizationController(
    initialLocale:
        initialLocale ?? PlatformDispatcher.instance.locale.toLanguageTag(),
  );

  final Map<String, BistreLocaleCatalog> _catalogs;
  final Future<Uint8List> Function(String assetPath) _assetLoader;
  final Map<String, Future<void>> _inFlightLoads = <String, Future<void>>{};
  BistreLocaleCatalog? get _enCatalog => _catalogs['en'];

  static String _normalizeClockFormat(String format) =>
      switch (format.trim().toLowerCase()) {
        '12h' => '12h',
        'system' => 'system',
        _ => '24h',
      };

  late BistreLocaleCatalog _currentCatalog;
  String _activeLocale, _desiredLocale, _clockFormat;
  bool _disposed = false;

  String get activeLocale => _activeLocale;
  String get desiredLocale => _desiredLocale;
  String get clockFormat => _clockFormat;
  BistreLocaleCatalog get currentCatalog => _currentCatalog;

  /// Resolves the active clock format preference to a 24-hour boolean.
  bool get use24HourClock => switch (_clockFormat) {
    '12h' => false,
    'system' =>
      WidgetsBinding.instance.platformDispatcher.alwaysUse24HourFormat,
    _ => true,
  };

  /// Updates the active clock format preference (`'24h'`, `'12h'`, or `'system'`).
  void setClockFormat(String format) {
    if (_disposed) return;
    final norm = _normalizeClockFormat(format);
    if (_clockFormat == norm) return;
    _clockFormat = norm;
    notifyListeners();
  }

  TextDirection get textDirection {
    if (_desiredLocale == _activeLocale) {
      final cat = _catalogs[_activeLocale];
      if (cat != null && cat.isNotEmpty) return cat.direction;
    }
    return isRtlLocaleCode(_desiredLocale)
        ? TextDirection.rtl
        : TextDirection.ltr;
  }

  String _isoLtr(String value) =>
      textDirection == TextDirection.rtl ? isolateLtr(value) : value;

  /// Clears bounded UTF-8 string decode caches across all hydrated catalogs.
  void clearDecodeCaches() {
    for (final cat in _catalogs.values) {
      cat.clearCache();
    }
  }

  /// Switches locale immediately when cached (including `'en'`), or triggers lazy
  /// compressed asset hydration while updating RTL directionality synchronously.
  void setLocale(String locale) {
    if (_disposed) return;
    final norm = normalizeLocaleCode(locale);
    if (norm == 'ar' && !LazyFontGate.arabic.isLoaded) {
      unawaited(LazyFontGate.arabic.ensureLoaded());
    }
    final prevDir = textDirection;
    _desiredLocale = norm;
    final next = _catalogs[norm];
    if (next != null) {
      if (_activeLocale != norm || _currentCatalog != next) {
        _activeLocale = norm;
        _currentCatalog = next;
        notifyListeners();
      }
      return;
    }
    if (textDirection != prevDir) notifyListeners();
    if (kLazyLocaleAssets.contains(norm)) {
      unawaited(_hydrateLocale(norm));
    }
  }

  /// Switches locale and awaits lazy decompression when a non-English asset is needed.
  Future<void> setLocaleAndLoad(String locale) {
    if (_disposed) return Future<void>.value();
    final norm = normalizeLocaleCode(locale);
    setLocale(norm);
    if (_catalogs.containsKey(norm) || !kLazyLocaleAssets.contains(norm)) {
      return Future<void>.value();
    }
    return _hydrateLocale(norm);
  }

  /// Hydrates [desiredLocale] (and English fallback) if not yet loaded in memory.
  Future<void> ensureDesiredLocaleLoaded() {
    final loads = <Future<void>>[
      if (!_catalogs.containsKey('en') && kLazyLocaleAssets.contains('en'))
        _hydrateLocale('en'),
      if (_desiredLocale != 'en' &&
          !_catalogs.containsKey(_desiredLocale) &&
          kLazyLocaleAssets.contains(_desiredLocale))
        _hydrateLocale(_desiredLocale),
    ];
    return loads.isEmpty ? Future<void>.value() : Future.wait(loads);
  }

  Future<void> _hydrateLocale(String norm) =>
      _inFlightLoads[norm] ??= _runHydrate(norm);

  Future<void> _runHydrate(String norm) async {
    try {
      final bytes = await _assetLoader('assets/l10n/$norm.bin.gz');
      if (_disposed) return;
      final decoded = decodeLocaleCatalogBinGz(norm, bytes);
      _catalogs[norm] = decoded;
      if (_desiredLocale == norm) {
        _activeLocale = norm;
        _currentCatalog = decoded;
        notifyListeners();
      } else if (norm == 'en' && _activeLocale == 'en') {
        _currentCatalog = decoded;
        notifyListeners();
      }
    } on Object catch (err) {
      debugPrint('[BistreL10n] Failed to hydrate locale `$norm`: $err');
    } finally {
      unawaited(_inFlightLoads.remove(norm));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Whether [key] exists in the active catalog or English fallback.
  bool hasL10nKey(L10nKey key) =>
      _currentCatalog.lookup(key) != null || _enCatalog?.lookup(key) != null;

  /// Whether dynamic wire [dotKey] exists in the active catalog or English fallback.
  bool hasKey(String dotKey) {
    final key = L10nKey.tryFromKey(dotKey);
    return key != null && hasL10nKey(key);
  }

  /// Resolves a compile-time checked `L10nKey` with optional ICU arguments in O(1).
  String t(L10nKey key, [Map<String, Object?> args = const {}]) {
    final pattern =
        _currentCatalog.lookup(key) ??
        _enCatalog?.lookup(key) ??
        '#${key.index}';
    return evaluateIcuMessage(pattern, _activeLocale, args);
  }

  /// Resolves a Rust-emitted `DiagnosticKey` dot-key (e.g. `diag.storage.disk_full`) safely.
  String tRawKey(String dotKey, [Map<String, Object?> args = const {}]) {
    final key = L10nKey.tryFromKey(dotKey);
    return key != null
        ? t(key, args)
        : evaluateIcuMessage(dotKey, _activeLocale, args);
  }

  /// Joins short meta fragments (`Inter · 15px`) with the locale's separator,
  /// isolating each fragment per UAX #9.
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

  static String _pad2(int n) => n < 10 ? '0$n' : '$n';

  String _tVal(L10nKey key, String value) =>
      t(key, <String, Object?>{'value': _isoLtr(value)});

  /// Formats [dt] as 24-hour (`HH:mm`) or localized 12-hour (`h:mm AM`/`PM`),
  /// defaulting to [use24HourClock] when [use24Hour] is omitted.
  String formatClockTime(DateTime dt, {bool? use24Hour}) {
    final mm = _pad2(dt.minute);
    if (use24Hour ?? use24HourClock) {
      return _isoLtr('${_pad2(dt.hour)}:$mm');
    }
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final period = t(dt.hour >= 12 ? L10nKey.appTimePm : L10nKey.appTimeAm);
    return '${_isoLtr('$h12:$mm')} $period';
  }

  /// Formats [dt] as ISO date (`YYYY-MM-DD`) with LTR isolation in RTL locales.
  String formatIsoDate(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    return _isoLtr('$y-${_pad2(dt.month)}-${_pad2(dt.day)}');
  }

  /// Formats [dt] as ISO date + clock time (`YYYY-MM-DD HH:mm` or
  /// `YYYY-MM-DD h:mm AM/PM`), defaulting to [use24HourClock] when [use24Hour] is omitted.
  String formatIsoDateTime(DateTime dt, {bool? use24Hour}) =>
      '${formatIsoDate(dt)} ${formatClockTime(dt, use24Hour: use24Hour)}';

  /// A file size in the locale's units: bytes, KB, MB, then GB (1 KB = 1024 bytes).
  String fileSize(int bytes) {
    const units = <(int, L10nKey, int)>[
      (1024 * 1024 * 1024, L10nKey.appSizeGb, 2),
      (1024 * 1024, L10nKey.appSizeMb, 2),
      (1024, L10nKey.appSizeKb, 1),
    ];
    for (final (scale, key, decimals) in units) {
      if (bytes >= scale) {
        return t(key, {
          'size': _isoLtr((bytes / scale).toStringAsFixed(decimals)),
        });
      }
    }
    return t(L10nKey.appSizeBytes, {'size': _isoLtr('$bytes')});
  }

  /// Formats an elapsed duration in localized compact units.
  String formatDuration(
    int ms, {
    bool subSecondDecimals = false,
    bool showSubSecond = false,
    bool showMilliseconds = false,
  }) {
    final safeMs = ms < 0 ? 0 : ms;
    if (showMilliseconds && safeMs < 1000) {
      return _tVal(L10nKey.usageUnitMilliseconds, '$safeMs');
    }
    if (showSubSecond && safeMs < 1000) {
      return _tVal(L10nKey.usageUnitSeconds, '<1');
    }
    if ((subSecondDecimals && safeMs < 10000) ||
        (showMilliseconds && safeMs < 60000)) {
      return _tVal(
        L10nKey.usageUnitSeconds,
        (safeMs / 1000.0).toStringAsFixed(1),
      );
    }
    final s = safeMs ~/ 1000;
    const units = <(int, int, L10nKey, L10nKey)>[
      (86400, 3600, L10nKey.usageUnitDays, L10nKey.usageUnitHours),
      (3600, 60, L10nKey.usageUnitHours, L10nKey.usageUnitMinutes),
      (60, 1, L10nKey.usageUnitMinutes, L10nKey.usageUnitSeconds),
    ];
    for (final (majDiv, minDiv, majK, minK) in units) {
      if (s >= majDiv) {
        final maj = _tVal(majK, '${s ~/ majDiv}');
        final minor = (s % majDiv) ~/ minDiv;
        return minor == 0
            ? maj
            : t(L10nKey.usageDurationCompound, {
                'major': maj,
                'minor': _tVal(minK, '$minor'),
              });
      }
    }
    return _tVal(L10nKey.usageUnitSeconds, '$s');
  }

  /// [text] as its own direction run (Unicode first-strong isolate).
  String isolate(String text) => bidiIsolateAuto(text);

  /// Inherently left-to-right [text] (currency, URLs, code, technical tokens) wrapped in LRI.
  String isolateLtr(String text) => bidiIsolateLtr(text);

  static final RegExp _kStructuredDiagCodeRe = RegExp(
    r'^(?:diag\.[a-z0-9_.]+|[a-zA-Z0-9]+(?:[_.:/-][a-zA-Z0-9]+)+)$',
  );

  /// Resolves a diagnostic code to its localized message, or falls back to the
  /// unknown-code message with LTR-isolated code text.
  String resolveDiagnosticText(String code) {
    final key = L10nKey.tryFromKey(code);
    if (key != null && hasL10nKey(key)) return t(key);
    return t(L10nKey.chatDiagUnknownCode, {'detail': isolateLtr(code)});
  }

  /// Formats an optional diagnostic reason, localizing structured codes and
  /// isolating freeform text per UAX #9.
  String formatDiagnosticReason(String raw) {
    final reason = raw.trim();
    final key = L10nKey.tryFromKey(reason);
    if (key != null && hasL10nKey(key)) return t(key);
    if (_kStructuredDiagCodeRe.hasMatch(reason)) {
      return t(L10nKey.chatDiagUnknownCode, {'detail': isolateLtr(reason)});
    }
    return t(L10nKey.chatDiagProviderReason, {'reason': isolate(reason)});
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
