import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Lazily registers a bundled font family on first use so unused faces never
/// cost cold-boot time or engine memory until a widget actually needs them.
class LazyFontFace {
  LazyFontFace({required this.family, required this.assets});

  final String family;
  final List<String> assets;

  /// Flips to `true` once the face is registered; listening widgets rebuild on it.
  final ValueNotifier<bool> ready = ValueNotifier<bool>(false);

  bool get isLoaded => ready.value;

  /// True while a font load triggered by [ensureLoaded] is currently in flight.
  bool get isLoading => _loading != null;

  /// Waits for an in-flight font load without starting a new load.
  Future<void> waitIfLoading() => _loading ?? Future<void>.value();

  @visibleForTesting
  bool get isLoadRequested => _loadRequested;

  bool _disposed = false;
  bool _loadRequested = false;
  bool _loadCompleted = false;
  Future<void>? _loading;

  /// Starts (or joins) the one-time registration; idempotent and never throws.
  /// `sources` overrides the bundled asset bytes (tests and the gallery read files from disk).
  Future<void> ensureLoaded({List<Future<ByteData>>? sources}) {
    if (ready.value || _loadCompleted) return Future<void>.value();
    final existing = _loading;
    if (existing != null) return existing;
    _loadRequested = true;
    final future = _load(
      sources ?? [for (final path in assets) rootBundle.load(path)],
    );
    _loading = future;
    return future;
  }

  Future<void> _load(List<Future<ByteData>> byteFutures) async {
    try {
      final loader = FontLoader(family);
      for (final bytes in byteFutures) {
        loader.addFont(bytes);
      }
      await loader.load();
      if (_disposed) return;
      ready.value = true;
    } on FlutterError {
      // Missing asset in a stripped test bundle: fall back to system glyphs.
    } on PlatformException {
      // Same fallback on hosts that refuse runtime font registration.
    } finally {
      _loadCompleted = true;
      _loading = null;
    }
  }

  /// Releases the underlying `ValueNotifier` if a face instance is ever retired.
  void dispose() {
    _disposed = true;
    ready.dispose();
  }

  /// Resets registration state for unit tests that verify lazy-load transitions.
  @visibleForTesting
  void resetForTest() {
    _loading = null;
    _loadRequested = false;
    _loadCompleted = false;
    ready.value = false;
  }
}

/// Unified lazy font registry for bundled secondary faces (`NotoSansMath`,
/// `JetBrainsMono`, and `BistreArabicFallback`). Only `Inter` is loaded eagerly
/// via `pubspec.yaml`.
class LazyFontGate {
  LazyFontGate._();

  static final LazyFontFace math = LazyFontFace(
    family: 'NotoSansMath',
    assets: const ['assets/fonts/noto-sans-math-regular.ttf'],
  );

  static final LazyFontFace mono = LazyFontFace(
    family: 'JetBrainsMono',
    assets: const [
      'assets/fonts/jetbrains-mono-regular.ttf',
      'assets/fonts/jetbrains-mono-medium.ttf',
    ],
  );

  static final LazyFontFace arabic = LazyFontFace(
    family: 'BistreArabicFallback',
    assets: const ['assets/fonts/noto-sans-arabic-regular.ttf'],
  );

  /// Merged listenable notified whenever any lazy face finishes registering.
  static final Listenable anyReady = Listenable.merge(<Listenable>[
    math.ready,
    mono.ready,
    arabic.ready,
  ]);

  /// Returns `true` when [text] contains any Arabic-script code unit
  /// (`U+0600..U+06FF`, `U+0750..U+077F`, `U+08A0..U+08FF`, `U+FB50..U+FDFF`,
  /// `U+FE70..U+FEFF`).
  static bool containsArabic(String text) {
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if ((unit >= 0x0600 && unit <= 0x06FF) ||
          (unit >= 0x0750 && unit <= 0x077F) ||
          (unit >= 0x08A0 && unit <= 0x08FF) ||
          (unit >= 0xFB50 && unit <= 0xFDFF) ||
          (unit >= 0xFE70 && unit <= 0xFEFF)) {
        return true;
      }
    }
    return false;
  }

  /// Triggers lazy registration of [arabic] when [text] contains Arabic script.
  static void ensureArabicForText(String text) {
    if (!arabic.isLoaded && containsArabic(text)) {
      unawaited(arabic.ensureLoaded());
    }
  }
}

/// Gates deferred code-card font loading (`LazyFontGate.mono`) and syntax
/// highlighting (`highlightCodeSpans`) until after the first ready chat frame
/// (`chat_ready`) has painted.
abstract final class CodeHighlightGate {
  static final ValueNotifier<bool> ready = ValueNotifier<bool>(true);

  static bool get isReady => ready.value;

  static void deferForBoot() {
    if (ready.value) ready.value = false;
  }

  static void releaseAfterBoot() {
    if (!ready.value) ready.value = true;
  }
}
