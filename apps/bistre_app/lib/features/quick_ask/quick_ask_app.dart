import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../app/app_appearance.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/smooth_scroll.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../shell/controller/folio_controller.dart';
import 'quick_ask_screen.dart';

const String kQuickAskBoundsKvKey = 'ui.quick_ask_window_bounds';

/// Dedicated pure-`WidgetsApp` root shell for the always-on-top Quick Ask mini-window.
class BistreQuickAskApp extends StatefulWidget {
  const BistreQuickAskApp({
    super.key,
    required this.l10nController,
    required this.folioController,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;

  @override
  State<BistreQuickAskApp> createState() => _BistreQuickAskAppState();
}

class _BistreQuickAskAppState extends State<BistreQuickAskApp>
    with WidgetsBindingObserver {
  static final bool _isDesktop = Platform.isWindows || Platform.isLinux;
  BistreThemeData? _lastSyncedTheme;
  String? _lastTitle;
  VoidCallback? _detachBounds;
  bool _boundsRestored = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncSystemBrightness();
    widget.folioController.addListener(_onControllerChanged);
    if (_isDesktop) {
      BistreDesktopHost.ensureChannelHandler();
      BistreDesktopHost.attachSystemThemeListener(_syncSystemBrightness);
      _detachBounds = BistreQuickAskHost.attachQuickAskBoundsListener(
        _onBoundsChanged,
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.folioController.removeListener(_onControllerChanged);
    if (_isDesktop) {
      BistreDesktopHost.detachSystemThemeListener(_syncSystemBrightness);
      _detachBounds?.call();
    }
    super.dispose();
  }

  void _onControllerChanged() {
    if (_boundsRestored ||
        widget.folioController.bootState != BootState.ready) {
      return;
    }
    _boundsRestored = true;
    unawaited(_restoreSavedBounds());
  }

  Future<void> _restoreSavedBounds() async {
    if (!_isDesktop) return;
    try {
      final raw = await widget.folioController.gateway.getKvMeta(
        kQuickAskBoundsKvKey,
      );
      final bounds = raw == null
          ? null
          : QuickAskWindowBounds.tryParseJson(raw);
      if (bounds != null) {
        await BistreQuickAskHost.restoreQuickAskBounds(bounds);
      }
    } on Object catch (e) {
      debugPrint('[bistre] quick_ask bounds restore skipped: $e');
    }
  }

  void _onBoundsChanged(QuickAskWindowBounds bounds) {
    unawaited(
      widget.folioController.gateway.setKvMeta(
        kQuickAskBoundsKvKey,
        bounds.toJsonString(),
      ),
    );
  }

  void _syncSystemBrightness() {
    final brightness =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    widget.folioController.setSystemBrightness(brightness == Brightness.dark);
  }

  @override
  void didChangePlatformBrightness() => _syncSystemBrightness();

  void _syncDesktopChrome(BistreThemeData theme, String title) {
    if (!_isDesktop) return;
    if (_lastTitle != title) {
      _lastTitle = title;
      unawaited(BistreDesktopHost.setWindowTitle(title));
    }
    if (_lastSyncedTheme != theme) {
      _lastSyncedTheme = theme;
      unawaited(
        BistreDesktopHost.syncWindowTheme(
          isDark: theme.isDark,
          captionColor: theme.bgCanvas,
          textColor: theme.inkPrimary,
          borderColor: theme.windowBorder,
        ),
      );
    }
  }

  BistreThemeData _resolveTheme(AppAppearance look, bool highContrast) =>
      BistreThemeData.resolve(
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

  @override
  Widget build(BuildContext context) {
    return BistreLocalizations(
      controller: widget.l10nController,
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
          final themeData = _resolveTheme(look, highContrast);
          final title = widget.l10nController.t(L10nKey.quickAskTitle);
          _syncDesktopChrome(themeData, title);

          return BistreTheme(
            data: themeData,
            child: WidgetsApp(
              title: title,
              color: themeData.accentWax,
              textStyle: BistreTypography.bodyProse(
                themeData.inkPrimary,
                config: look.typography,
              ),
              debugShowCheckedModeBanner: false,
              pageRouteBuilder:
                  <T>(RouteSettings settings, WidgetBuilder builder) =>
                      PageRouteBuilder<T>(
                        settings: settings,
                        transitionDuration: BistreMotion.instant,
                        reverseTransitionDuration: BistreMotion.instant,
                        pageBuilder: (ctx, _, _) => builder(ctx),
                      ),
              builder: (context, child) => Directionality(
                textDirection: widget.l10nController.textDirection,
                child: ScrollConfiguration(
                  behavior: const BistreScrollBehavior(),
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
              home: QuickAskScreen(controller: widget.folioController),
            ),
          );
        },
      ),
    );
  }
}

class QuickAskAttachmentChip extends StatelessWidget {
  const QuickAskAttachmentChip({
    super.key,
    required this.name,
    required this.onRemove,
  });

  final String name;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(BistreRadius.r6),
        border: Border.all(color: theme.borderHairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BistreTypography.captionMeta(theme.inkSecondary),
            ),
          ),
          const SizedBox(width: 4),
          BistreInteractive(
            onTap: onRemove,
            semanticsLabel: name,
            builder: (context, _, _) =>
                BistreIcon(BistreUiIcon.close, size: 12, color: theme.inkMuted),
          ),
        ],
      ),
    );
  }
}

/// Live-region status notice for global Quick Entry shortcut conflicts or
/// unsupported Linux desktop sessions in Settings > Shortcuts.
class QuickEntryNoticeText extends StatelessWidget {
  const QuickEntryNoticeText({super.key, required this.combo});

  final String combo;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final refused = BistreDesktopHost.quickEntryRefused;
    return ListenableBuilder(
      listenable: BistreQuickAskHost.quickEntryNoticeListenable(refused),
      builder: (_, _) {
        final key = BistreQuickAskHost.quickEntryNoticeKey(
          combo,
          refused.value,
        );
        if (key == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsetsDirectional.only(top: 6),
          child: Semantics(
            liveRegion: true,
            child: InkText(
              l10n.t(key),
              role: InkTextRole.captionMeta,
              color: theme.statusWarn,
            ),
          ),
        );
      },
    );
  }
}
