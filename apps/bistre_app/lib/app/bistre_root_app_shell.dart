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
import 'listenable_selector.dart';

/// Everything the root `WidgetsApp` and theme depend on. The root listens only to this value
/// (plus locale), so ordinary controller notifications never rebuild the whole app.
@immutable
class AppAppearance {
  const AppAppearance({
    required this.isDark,
    this.themeId = '',
    required this.accentPreset,
    required this.customAccentHex,
    required this.typography,
    required this.reducedEffects,
    this.reduceMotion = false,
    this.syntaxThemeId = '',
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  final bool isDark, reducedEffects, reduceMotion;
  final String themeId, accentPreset, customAccentHex, syntaxThemeId;
  final BistreTypographyConfig typography;
  final BistreCustomThemeOverrides customTheme;

  @override
  bool operator ==(Object other) =>
      other is AppAppearance &&
      other.isDark == isDark &&
      other.themeId == themeId &&
      other.accentPreset == accentPreset &&
      other.customAccentHex == customAccentHex &&
      other.typography == typography &&
      other.reducedEffects == reducedEffects &&
      other.reduceMotion == reduceMotion &&
      other.syntaxThemeId == syntaxThemeId &&
      other.customTheme == customTheme;

  @override
  int get hashCode => Object.hash(
    isDark,
    themeId,
    accentPreset,
    customAccentHex,
    typography,
    reducedEffects,
    reduceMotion,
    syntaxThemeId,
    customTheme,
  );
}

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
  late Listenable _rootListenable;

  Listenable _buildRootListenable() => Listenable.merge(<Listenable>[
    widget.l10nController,
    widget.folioController.appearance,
  ]);

  void _syncBootListener(FolioController ctrl) {
    if (!_useTwoPhaseBootGate) {
      _bootReady = true;
      return;
    }
    _bootReady = ctrl.session.bootState != BootState.loading;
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
    if (widget.folioController.session.bootState == BootState.loading) return;
    _detachBootListener(widget.folioController);
    if (mounted && !_bootReady) setState(() => _bootReady = true);
  }

  @override
  void initState() {
    super.initState();
    _rootListenable = _buildRootListenable();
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
    if (oldWidget.l10nController != widget.l10nController ||
        oldWidget.folioController != widget.folioController) {
      _rootListenable = _buildRootListenable();
    }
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
    widget.folioController.settingsController.setSystemBrightness(
      brightness == Brightness.dark,
    );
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
    if (!_isDesktop ||
        !_firstFrameDone ||
        widget.folioController.session.bootState == BootState.loading) {
      return;
    }
    final title = (widget.windowTitle ?? widget.appTitle)();
    if (_lastWindowTitle == title) return;
    _lastWindowTitle = title;
    final desktop = BistreHostBridge.desktop;
    if (desktop != null) unawaited(desktop.setWindowTitle(title));
  }

  void _scheduleChromeSync(BistreThemeData theme) {
    if (_isDesktop &&
        widget.folioController.session.bootState == BootState.loading) {
      return;
    }
    if (!_firstFrameDone) {
      final schedule = _pendingChromeTheme == null;
      _pendingChromeTheme = theme;
      if (schedule) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _firstFrameDone = true;
          final pending = _pendingChromeTheme;
          _pendingChromeTheme = null;
          if (!mounted) return;
          if (pending != null) _applyChromeSync(pending);
          _syncWindowTitle();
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
    required Color canvasColor,
    required bool reduceMotion,
  }) {
    final app = ColoredBox(
      color: canvasColor,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) =>
            IdleMemoryManager.instance.notifyUserInteraction(),
        onPointerSignal: (_) =>
            IdleMemoryManager.instance.notifyUserInteraction(),
        child: Directionality(
          textDirection: widget.l10nController.textDirection,
          child: ScrollConfiguration(
            behavior: const BistreScrollBehavior(),
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
    );
    // In-app reduceMotion and reducedEffects/High Contrast apply everywhere.
    if (!reduceMotion) return app;
    final media = MediaQuery.of(context);
    if (media.disableAnimations) return app;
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
    final shell = BistreLocalizations(
      controller: widget.l10nController,
      // Rebuild the root WidgetsApp only for appearance, locale, direction, or catalog changes;
      // clock-format updates flow directly through BistreLocalizations InheritedNotifier.
      child:
          ListenableSelector<
            (AppAppearance, String, TextDirection, BistreLocaleCatalog)
          >(
            listenable: _rootListenable,
            selector: () => (
              widget.folioController.appearance.value,
              widget.l10nController.activeLocale,
              widget.l10nController.textDirection,
              widget.l10nController.currentCatalog,
            ),
            builder: (context, state, _) {
              final (look, _, direction, _) = state;
              final a11y = WidgetsBinding
                  .instance
                  .platformDispatcher
                  .accessibilityFeatures;
              final highContrast =
                  MediaQuery.maybeHighContrastOf(context) ?? a11y.highContrast;
              final effectiveReduceMotion =
                  look.reduceMotion ||
                  look.reducedEffects ||
                  (MediaQuery.maybeDisableAnimationsOf(context) ??
                      a11y.disableAnimations) ||
                  (MediaQuery.maybeReduceMotionOf(context) ??
                      a11y.reduceMotion) ||
                  (MediaQuery.maybeAccessibleNavigationOf(context) ??
                      a11y.accessibleNavigation);
              final themeData = _themeFor(look, highContrast: highContrast);
              _scheduleChromeSync(themeData);
              _syncWindowTitle();

              return AnimatedBistreTheme(
                data: themeData,
                reduceMotion: effectiveReduceMotion,
                builder: (_, animatedTheme) => WidgetsApp(
                  title: widget.appTitle(),
                  color: animatedTheme.accentWax,
                  textStyle: BistreTypography.bodyProse(
                    animatedTheme.inkPrimary,
                    config: look.typography,
                    isRtl: direction == TextDirection.rtl,
                  ),
                  debugShowCheckedModeBanner: false,
                  pageRouteBuilder:
                      <T>(RouteSettings settings, WidgetBuilder builder) =>
                          BistrePageRoute<T>(
                            settings: settings,
                            reduceMotion: effectiveReduceMotion,
                            pageBuilder: builder,
                          ),
                  builder: (ctx, child) => _buildAppChild(
                    ctx,
                    child,
                    canvasColor: animatedTheme.bgCanvas,
                    reduceMotion: effectiveReduceMotion,
                  ),
                  home: widget.home,
                ),
              );
            },
          ),
    );
    final tickersEnabled = widget.tickersEnabled;
    if (tickersEnabled == null) return shell;
    return TickerMode(enabled: tickersEnabled, child: shell);
  }
}
