import 'dart:async';

import 'package:flutter/services.dart' show SystemChrome, SystemUiOverlayStyle;
import 'package:flutter/widgets.dart';

import '../design/controls/bistre_scrollbar.dart';
import '../design/overlays/bistre_modal_dialog.dart';
import '../design/theme/bistre_theme.dart';
import '../features/shell/controller/folio_controller.dart';
import '../l10n/bistre_localizations.dart';
import '../platform/host_bridge.dart';
import '../platform/host_memory.dart';
import '../platform/target_platform.dart';
import 'app_appearance.dart';

/// Paints the minimal Frame 1 canvas matching the active warm dark or sepia theme
/// without allocating controllers or mounting `WidgetsApp`.
Widget buildBootCanvas({required bool isDark}) => ColoredBox(
  color: isDark
      ? BistreThemeData.warmDark.bgCanvas
      : BistreThemeData.warmSepia.bgCanvas,
);

/// Pure-`WidgetsApp` root shell used by `BistreApp`
/// (ADR-0001: zero Material or Cupertino UI library dependencies).
///
/// Owns system brightness and OS High Contrast observation, `(AppAppearance, highContrast)`
/// theme caching, deduplicated desktop/Android chrome synchronization, and the shared
/// `WidgetsApp` tree with `look.reduceMotion` -> `MediaQuery.disableAnimations`.
class BistreRootAppShell extends StatefulWidget {
  const BistreRootAppShell({
    super.key,
    required this.l10nController,
    required this.folioController,
    required this.appTitle,
    required this.home,
    this.windowTitle,
    this.windowTitleListenable,
    this.tickersEnabled,
    this.syncAndroidSystemUi = false,
    @visibleForTesting this.debugUseTwoPhaseBootGate,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;
  final String Function() appTitle;
  final String Function()? windowTitle;
  final Listenable? windowTitleListenable;
  final bool? tickersEnabled;
  final bool syncAndroidSystemUi;
  final bool? debugUseTwoPhaseBootGate;
  final Widget home;

  @override
  State<BistreRootAppShell> createState() => _BistreRootAppShellState();
}

class _BistreRootAppShellState extends State<BistreRootAppShell>
    with WidgetsBindingObserver {
  static bool get _isDesktop => kTargetIsDesktop;

  bool get _useTwoPhaseBootGate =>
      widget.debugUseTwoPhaseBootGate ?? !_isDesktop;

  BistreThemeData? _lastSyncedDesktopTheme;
  bool? _lastSyncedAndroidDark;
  Color? _lastSyncedAndroidNavBg;
  String? _lastWindowTitle;
  (AppAppearance, bool)? _themeKey;
  BistreThemeData? _theme;
  bool _firstFrameDone = false;
  BistreThemeData? _pendingChromeTheme;
  bool _bootReady = false;
  bool _listeningBoot = false;

  void _syncBootListener(FolioController ctrl) {
    if (!_useTwoPhaseBootGate) {
      _bootReady = true;
      return;
    }
    _bootReady = ctrl.bootState != BootState.loading;
    if (!_bootReady && !_listeningBoot) {
      ctrl.session.addListener(_onBootStateChanged);
      _listeningBoot = true;
    }
  }

  void _detachBootListener(FolioController ctrl) {
    if (!_listeningBoot) return;
    ctrl.session.removeListener(_onBootStateChanged);
    _listeningBoot = false;
  }

  void _onBootStateChanged() {
    if (widget.folioController.bootState == BootState.loading) return;
    _detachBootListener(widget.folioController);
    if (mounted && !_bootReady) setState(() => _bootReady = true);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncSystemBrightness();
    _syncBootListener(widget.folioController);
    if (_isDesktop) {
      BistreHostBridge.desktop?.attachSystemThemeListener(
        _syncSystemBrightness,
      );
      if (widget.windowTitleListenable != null) {
        widget.windowTitleListenable!.addListener(_syncWindowTitle);
        _syncWindowTitle();
      }
    }
  }

  @override
  void didUpdateWidget(covariant BistreRootAppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folioController != widget.folioController) {
      _detachBootListener(oldWidget.folioController);
      _syncSystemBrightness();
      _syncBootListener(widget.folioController);
    }
    if (_isDesktop &&
        oldWidget.windowTitleListenable != widget.windowTitleListenable) {
      oldWidget.windowTitleListenable?.removeListener(_syncWindowTitle);
      widget.windowTitleListenable?.addListener(_syncWindowTitle);
      _syncWindowTitle();
    }
  }

  @override
  void dispose() {
    _detachBootListener(widget.folioController);
    WidgetsBinding.instance.removeObserver(this);
    if (_isDesktop) {
      BistreHostBridge.desktop?.detachSystemThemeListener(
        _syncSystemBrightness,
      );
      widget.windowTitleListenable?.removeListener(_syncWindowTitle);
    }
    super.dispose();
  }

  void _syncSystemBrightness() {
    final brightness =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    widget.folioController.setSystemBrightness(brightness == Brightness.dark);
  }

  @override
  void didChangePlatformBrightness() {
    _syncSystemBrightness();
    if (!_bootReady && mounted) setState(() {});
  }

  @override
  void didChangeAccessibilityFeatures() {
    if (mounted) setState(() {});
  }

  /// Theme resolution runs contrast adjustment; reuse it until the appearance or contrast changes.
  BistreThemeData _themeFor(AppAppearance look, {required bool highContrast}) {
    final cached = _theme;
    final key = (look, highContrast);
    if (cached != null && _themeKey == key) return cached;
    _themeKey = key;
    return _theme = BistreThemeData.resolve(
      isDark: look.isDark,
      themeId: look.themeId,
      accentPreset: look.accentPreset,
      customAccentHex: look.customAccentHex,
      typography: look.typography,
      reducedEffects: look.reducedEffects,
      syntaxThemeId: look.syntaxThemeId,
      customTheme: look.customTheme,
      highContrast: highContrast,
    );
  }

  void _syncWindowTitle() {
    if (!_isDesktop) return;
    final title = (widget.windowTitle ?? widget.appTitle)();
    if (_lastWindowTitle == title) return;
    _lastWindowTitle = title;
    final desktop = BistreHostBridge.desktop;
    if (desktop != null) unawaited(desktop.setWindowTitle(title));
  }

  void _scheduleChromeSync(BistreThemeData theme) {
    if (!_firstFrameDone) {
      final schedule = _pendingChromeTheme == null;
      _pendingChromeTheme = theme;
      if (schedule) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _firstFrameDone = true;
          final pending = _pendingChromeTheme;
          _pendingChromeTheme = null;
          if (mounted && pending != null) _applyChromeSync(pending);
        });
      }
      return;
    }
    _applyChromeSync(theme);
  }

  void _applyChromeSync(BistreThemeData theme) {
    if (widget.syncAndroidSystemUi && kTargetIsAndroid) {
      if (_lastSyncedAndroidDark == theme.isDark &&
          _lastSyncedAndroidNavBg == theme.bgCanvas) {
        return;
      }
      _lastSyncedAndroidDark = theme.isDark;
      _lastSyncedAndroidNavBg = theme.bgCanvas;
      final iconBrightness = theme.isDark ? Brightness.light : Brightness.dark;
      SystemChrome.setSystemUIOverlayStyle(
        SystemUiOverlayStyle(
          statusBarColor: theme.bgCanvas.withValues(alpha: 0),
          statusBarIconBrightness: iconBrightness,
          systemNavigationBarColor: theme.bgCanvas.withValues(alpha: 0),
          systemNavigationBarContrastEnforced: false,
          systemNavigationBarIconBrightness: iconBrightness,
        ),
      );
      return;
    }
    if (!_isDesktop || _lastSyncedDesktopTheme == theme) return;
    _lastSyncedDesktopTheme = theme;
    final desktop = BistreHostBridge.desktop;
    if (desktop != null) {
      unawaited(
        desktop.syncWindowTheme(
          isDark: theme.isDark,
          captionColor: theme.bgCanvas,
          textColor: theme.inkPrimary,
          borderColor: theme.windowBorder,
        ),
      );
    }
  }

  Widget _buildAppChild(
    BuildContext context,
    Widget? child, {
    required bool reduceMotion,
  }) {
    final app = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => IdleMemoryManager.instance.notifyUserInteraction(),
      onPointerSignal: (_) =>
          IdleMemoryManager.instance.notifyUserInteraction(),
      child: Directionality(
        textDirection: widget.l10nController.textDirection,
        child: ScrollConfiguration(
          behavior: const BistreScrollBehavior(),
          child: child ?? const SizedBox.shrink(),
        ),
      ),
    );
    // The in-app Reduce motion applies everywhere, like the OS setting.
    if (!reduceMotion) return app;
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(disableAnimations: true),
      child: app,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_useTwoPhaseBootGate && !_bootReady) {
      return buildBootCanvas(
        isDark: widget.folioController.appearance.value.isDark,
      );
    }
    return BistreLocalizations(
      controller: widget.l10nController,
      // Rebuild the app only for appearance or locale changes; screens listen to the
      // controller directly.
      child: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[
          widget.l10nController,
          widget.folioController.appearance,
        ]),
        builder: (context, _) {
          final look = widget.folioController.appearance.value;
          final highContrast =
              MediaQuery.maybeHighContrastOf(context) ??
              WidgetsBinding
                  .instance
                  .platformDispatcher
                  .accessibilityFeatures
                  .highContrast;
          final themeData = _themeFor(look, highContrast: highContrast);
          _scheduleChromeSync(themeData);
          _syncWindowTitle();

          final themedApp = BistreTheme(
            data: themeData,
            child: WidgetsApp(
              title: widget.appTitle(),
              color: themeData.accentWax,
              textStyle: BistreTypography.bodyProse(
                themeData.inkPrimary,
                config: look.typography,
                isRtl: widget.l10nController.textDirection == TextDirection.rtl,
              ),
              debugShowCheckedModeBanner: false,
              pageRouteBuilder:
                  <T>(RouteSettings settings, WidgetBuilder builder) =>
                      BistrePageRoute<T>(
                        settings: settings,
                        reduceMotion: BistreMotion.shouldReduceMotion(
                          context,
                          reduceMotionOverride: look.reduceMotion,
                        ),
                        pageBuilder: builder,
                      ),
              builder: (ctx, child) =>
                  _buildAppChild(ctx, child, reduceMotion: look.reduceMotion),
              home: widget.home,
            ),
          );
          final tickersEnabled = widget.tickersEnabled;
          if (tickersEnabled == null) return themedApp;
          return TickerMode(enabled: tickersEnabled, child: themedApp);
        },
      ),
    );
  }
}
