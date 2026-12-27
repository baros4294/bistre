import 'dart:io' show Platform;

/// Optional compile-time target OS passed via
/// `--dart-define=BISTRE_TARGET_PLATFORM=linux|windows|android`.
///
/// When set on release builds, Dart AOT constant-folds the `kTargetIs*`
/// getters below and tree-shakes unreachable OS host branches, channels, and
/// helper libraries. When unset (tests and local dev), falls back to runtime
/// `dart:io` `Platform.is*`.
const String kBistreTargetPlatform = String.fromEnvironment(
  'BISTRE_TARGET_PLATFORM',
);

const bool _kHasExplicitTarget = kBistreTargetPlatform != '';
const bool _kExplicitLinux = kBistreTargetPlatform == 'linux';
const bool _kExplicitWindows = kBistreTargetPlatform == 'windows';
const bool _kExplicitAndroid = kBistreTargetPlatform == 'android';
const bool _kExplicitMacOS = kBistreTargetPlatform == 'macos';

/// True when targeting Linux (compile-time constant in release builds).
@pragma('vm:prefer-inline')
bool get kTargetIsLinux =>
    _kHasExplicitTarget ? _kExplicitLinux : Platform.isLinux;

/// True when targeting Windows (compile-time constant in release builds).
@pragma('vm:prefer-inline')
bool get kTargetIsWindows =>
    _kHasExplicitTarget ? _kExplicitWindows : Platform.isWindows;

/// True when targeting Android (compile-time constant in release builds).
@pragma('vm:prefer-inline')
bool get kTargetIsAndroid =>
    _kHasExplicitTarget ? _kExplicitAndroid : Platform.isAndroid;

/// True when targeting macOS (compile-time constant in release builds).
@pragma('vm:prefer-inline')
bool get kTargetIsMacOS =>
    _kHasExplicitTarget ? _kExplicitMacOS : Platform.isMacOS;

/// True when targeting desktop Linux or Windows.
@pragma('vm:prefer-inline')
bool get kTargetIsDesktop => _kHasExplicitTarget
    ? (_kExplicitLinux || _kExplicitWindows)
    : (Platform.isLinux || Platform.isWindows);

/// True in explicit non-Android release builds so Dart AOT tree-shakes Android-only host code.
const bool kExcludeAndroidHost = _kHasExplicitTarget && !_kExplicitAndroid;

/// True in explicit non-desktop release builds so Dart AOT tree-shakes desktop-only host code.
const bool kExcludeDesktopHost =
    _kHasExplicitTarget && !(_kExplicitLinux || _kExplicitWindows);
