import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';

import '../design/theme/lazy_font_gate.dart';
import 'l10n_catalogs.g.dart';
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

/// Single-locale catalog backed either by an indexed UTF-8 byte-slice table
/// decoded on demand with a bounded LRU cache or by an explicit message list.
class BistreLocaleCatalog {
  const BistreLocaleCatalog({
    required this.locale,
    required this.direction,
    List<String> messages = const <String>[],
  }) : _messages = messages,
       _packedMessages = null,
       _bytes = null,
       _offsets = null,
       _lengths = null,
       _cache = null;

  const BistreLocaleCatalog.packed({
    required this.locale,
    required this.direction,
    required String packedMessages,
  }) : _messages = null,
       _packedMessages = packedMessages,
       _bytes = null,
       _offsets = null,
       _lengths = null,
       _cache = null;

  BistreLocaleCatalog._utf8Table({
    required this.locale,
    required this.direction,
    required Uint8List bytes,
    required Uint32List offsets,
    required Uint32List lengths,
  }) : _messages = null,
       _packedMessages = null,
       _bytes = bytes,
       _offsets = offsets,
       _lengths = lengths,
       _cache = <int, String>{};

  static const int kMaxDecodedCacheEntries = 256;
  static String? _lastPackedSource;
  static List<String>? _lastUnpacked;

  static List<String> _unpack(String packed) {
    if (identical(_lastPackedSource, packed) && _lastUnpacked != null) {
      return _lastUnpacked!;
    }
    final decoded = packed.isEmpty
        ? ''
        : utf8.decode(gzip.decode(packed.codeUnits));
    final list = decoded.isEmpty ? const <String>[] : decoded.split('\x00');
    _lastPackedSource = packed;
    _lastUnpacked = list;
    return list;
  }

  final String locale;
  final TextDirection direction;
  final List<String>? _messages;
  final String? _packedMessages;
  final Uint8List? _bytes;
  final Uint32List? _offsets;
  final Uint32List? _lengths;
  final Map<int, String>? _cache;

  List<String>? get _resolvedMessages =>
      _messages ?? (_packedMessages == null ? null : _unpack(_packedMessages));

  int get length => _offsets?.length ?? _resolvedMessages!.length;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length > 0;

  @visibleForTesting
  int get cachedEntryCount => _cache?.length ?? 0;

  /// Clears any on-demand decoded UTF-8 string cache entries.
  void clearCache() => _cache?.clear();

  /// Returns the non-empty message for [key], or `null` if absent or empty.
  String? lookup(L10nKey key) {
    final idx = key.index;
    final messages = _resolvedMessages;
    if (messages != null) {
      if (idx >= messages.length) return null;
      final msg = messages[idx];
      return msg.isEmpty ? null : msg;
    }
    final offsets = _offsets!;
    final lengths = _lengths!;
    if (idx >= offsets.length) return null;
    final byteLen = lengths[idx];
    if (byteLen == 0) return null;
    final cache = _cache!;
    final cached = cache[idx];
    if (cached != null) {
      if (cache.length >= kMaxDecodedCacheEntries) {
        cache.remove(idx);
        cache[idx] = cached;
      }
      return cached;
    }
    final start = offsets[idx];
    final decoded = utf8.decode(
      Uint8List.sublistView(_bytes!, start, start + byteLen),
    );
    if (cache.length >= kMaxDecodedCacheEntries) {
      cache.remove(cache.keys.first);
    }
    return cache[idx] = decoded;
  }
}

/// Indexes a gzip-compressed binary locale table (`assets/l10n/<locale>.bin.gz`)
/// into a single contiguous UTF-8 byte buffer with per-key slice offsets.
BistreLocaleCatalog decodeLocaleCatalogBinGz(String locale, Uint8List gzBytes) {
  final raw = Uint8List.fromList(gzip.decode(gzBytes));
  if (raw.length < 10 ||
      raw[0] != 0x42 ||
      raw[1] != 0x4C ||
      raw[2] != 0x31 ||
      raw[3] != 0x30 ||
      raw[4] != 1) {
    throw const FormatException('invalid_l10n_bin_header');
  }
  final dir = (raw[5] & 1) != 0 ? TextDirection.rtl : TextDirection.ltr;
  final data = ByteData.sublistView(raw);
  final count = data.getUint32(6, Endian.little);
  var offset = 10;
  final offsets = Uint32List(count);
  final lengths = Uint32List(count);
  for (var i = 0; i < count; i++) {
    if (offset + 4 > raw.length) {
      throw const FormatException('truncated_l10n_bin_len');
    }
    final byteLen = data.getUint32(offset, Endian.little);
    offset += 4;
    if (offset + byteLen > raw.length) {
      throw const FormatException('truncated_l10n_bin_str');
    }
    offsets[i] = offset;
    lengths[i] = byteLen;
    offset += byteLen;
  }
  return BistreLocaleCatalog._utf8Table(
    locale: normalizeLocaleCode(locale),
    direction: dir,
    bytes: raw,
    offsets: offsets,
    lengths: lengths,
  );
}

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

  /// Gzip-compressed default English catalog embedded synchronously in Dart.
  static const BistreLocaleCatalog embeddedEnglishCatalog =
      BistreLocaleCatalog.packed(
        locale: 'en',
        direction: TextDirection.ltr,
        packedMessages: kEnglishMessagesGzipLatin1,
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

  BistreLocaleCatalog get currentCatalog => _currentCatalog;

  TextDirection get textDirection {
    if (_desiredLocale == _activeLocale) {
      final cat = _catalogs[_activeLocale];
      if (cat != null && cat.isNotEmpty) return cat.direction;
    }
    return isRtlLocaleCode(_desiredLocale)
        ? TextDirection.rtl
        : TextDirection.ltr;
  }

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
    final loads = <Future<void>>[];
    if (!_catalogs.containsKey('en') && kLazyLocaleAssets.contains('en')) {
      loads.add(_hydrateLocale('en'));
    }
    if (_desiredLocale != 'en' &&
        !_catalogs.containsKey(_desiredLocale) &&
        kLazyLocaleAssets.contains(_desiredLocale)) {
      loads.add(_hydrateLocale(_desiredLocale));
    }
    return loads.isEmpty ? Future<void>.value() : Future.wait(loads);
  }

  Future<void> _hydrateLocale(String norm) {
    final existing = _inFlightLoads[norm];
    if (existing != null) return existing;
    final load = _runHydrate(norm);
    _inFlightLoads[norm] = load;
    return load;
  }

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
    if (key != null) return t(key, args);
    return evaluateIcuMessage(dotKey, _activeLocale, args);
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

  /// Formats [dt] as 24-hour (`HH:mm`) or localized 12-hour (`h:mm AM`/`PM`),
  /// defaulting to [use24HourClock] when [use24Hour] is omitted.
  String formatClockTime(DateTime dt, {bool? use24Hour}) {
    final resolved24h = use24Hour ?? use24HourClock;
    final rtl = textDirection == TextDirection.rtl;
    final mm = dt.minute.toString().padLeft(2, '0');
    if (resolved24h) {
      final hh = dt.hour.toString().padLeft(2, '0');
      return rtl ? isolateLtr('$hh:$mm') : '$hh:$mm';
    }
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final digits = rtl ? isolateLtr('$h12:$mm') : '$h12:$mm';
    final period = t(dt.hour >= 12 ? L10nKey.appTimePm : L10nKey.appTimeAm);
    return '$digits $period';
  }

  /// Formats [dt] as ISO date (`YYYY-MM-DD`) with LTR isolation in RTL locales.
  String formatIsoDate(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final iso = '$y-$m-$d';
    return textDirection == TextDirection.rtl ? isolateLtr(iso) : iso;
  }

  /// Formats [dt] as ISO date + clock time (`YYYY-MM-DD HH:mm` or
  /// `YYYY-MM-DD h:mm AM/PM`), defaulting to [use24HourClock] when [use24Hour] is omitted.
  String formatIsoDateTime(DateTime dt, {bool? use24Hour}) {
    final date = formatIsoDate(dt);
    final clock = formatClockTime(dt, use24Hour: use24Hour);
    return '$date $clock';
  }

  /// A file size in the locale's units: bytes, KB, MB, then GB (1 KB = 1024 bytes).
  String fileSize(int bytes) {
    final rtl = textDirection == TextDirection.rtl;
    String fmt(L10nKey key, String value) =>
        t(key, {'size': rtl ? isolateLtr(value) : value});
    const units = <(int, L10nKey, int)>[
      (1024 * 1024 * 1024, L10nKey.appSizeGb, 2),
      (1024 * 1024, L10nKey.appSizeMb, 2),
      (1024, L10nKey.appSizeKb, 1),
    ];
    for (final (scale, key, decimals) in units) {
      if (bytes >= scale) {
        return fmt(key, (bytes / scale).toStringAsFixed(decimals));
      }
    }
    return fmt(L10nKey.appSizeBytes, '$bytes');
  }

  /// Formats an elapsed duration in localized compact units:
  /// optional `<1000ms` as `N ms` ([showMilliseconds]) or `<1s` ([showSubSecond]),
  /// `<60s` as `Ns` (or `N.Ns` when [subSecondDecimals] and `<10s`, or `<60s` with [showMilliseconds]),
  /// `>=60s` as `Xm Ys` (omitting `0s`), `>=60m` as `Xh Ym`, `>=24h` as `Xd Yh`.
  String formatDuration(
    int ms, {
    bool subSecondDecimals = false,
    bool showSubSecond = false,
    bool showMilliseconds = false,
  }) {
    final safeMs = ms < 0 ? 0 : ms;
    final rtl = textDirection == TextDirection.rtl;
    String iso(String value) => rtl ? isolateLtr(value) : value;
    if (showMilliseconds && safeMs < 1000) {
      return t(L10nKey.usageUnitMilliseconds, {'value': iso('$safeMs')});
    }
    if (showSubSecond && safeMs < 1000) {
      return t(L10nKey.usageUnitSeconds, {'value': iso('<1')});
    }
    if ((subSecondDecimals && safeMs < 10000) ||
        (showMilliseconds && safeMs < 60000)) {
      return t(L10nKey.usageUnitSeconds, {
        'value': iso((safeMs / 1000.0).toStringAsFixed(1)),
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
        final maj = t(majK, {'value': iso('${s ~/ majDiv}')});
        final minor = (s % majDiv) ~/ minDiv;
        return minor == 0
            ? maj
            : t(L10nKey.usageDurationCompound, {
                'major': maj,
                'minor': t(minK, {'value': iso('$minor')}),
              });
      }
    }
    return t(L10nKey.usageUnitSeconds, {'value': iso('$s')});
  }

  /// [text] as its own direction run (Unicode first-strong isolate), so a Latin name next
  /// to Arabic text keeps its place in either direction.
  String isolate(String text) => bidiIsolateAuto(text);

  /// Inherently left-to-right [text] (currency, URLs, code, technical tokens) wrapped in LRI.
  String isolateLtr(String text) => bidiIsolateLtr(text);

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
