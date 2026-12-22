import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../app/bistre_root_app_shell.dart';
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

class _BistreQuickAskAppState extends State<BistreQuickAskApp> {
  static final bool _isDesktop = Platform.isWindows || Platform.isLinux;
  VoidCallback? _detachBounds;
  bool _boundsRestored = false;

  @override
  void initState() {
    super.initState();
    widget.folioController.addListener(_onControllerChanged);
    if (_isDesktop) {
      BistreDesktopHost.ensureChannelHandler();
      _detachBounds = BistreQuickAskHost.attachQuickAskBoundsListener(
        _onBoundsChanged,
      );
    }
    BistreDesktopHost.attachFilesDroppedListener(_onFilesDropped);
  }

  @override
  void dispose() {
    widget.folioController.removeListener(_onControllerChanged);
    if (_isDesktop) {
      _detachBounds?.call();
    }
    BistreDesktopHost.detachFilesDroppedListener(_onFilesDropped);
    super.dispose();
  }

  void _onFilesDropped(List<String> paths) =>
      paths.forEach(widget.folioController.attachLocalFile);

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

  void _onBoundsChanged(QuickAskWindowBounds bounds) => unawaited(
    widget.folioController.gateway.setKvMeta(
      kQuickAskBoundsKvKey,
      bounds.toJsonString(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return BistreRootAppShell(
      l10nController: widget.l10nController,
      folioController: widget.folioController,
      appTitle: () => widget.l10nController.t(L10nKey.quickAskTitle),
      home: QuickAskScreen(controller: widget.folioController),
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
        return (const EdgeInsetsDirectional.only(top: 6)).pad(
          Semantics(
            liveRegion: true,
            child: InkText.caption(l10n.t(key), color: theme.statusWarn),
          ),
        );
      },
    );
  }
}
