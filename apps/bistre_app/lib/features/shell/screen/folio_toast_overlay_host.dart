import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart';
import '../../../app/shell_notifiers.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/overlays/floating_voice_pill.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart' show resolveToastArgs;
import 'shell_layout_state.dart';

/// Leaf-scoped toast overlay listening only to `controller.toast` and modal/settings visibility.
Widget buildFolioToastOverlay(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) => _FolioToastOverlayHost(theme: theme, l10n: l10n, controller: controller);

class _FolioToastOverlayHost extends StatefulWidget {
  const _FolioToastOverlayHost({
    required this.theme,
    required this.l10n,
    required this.controller,
  });

  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final FolioController controller;

  @override
  State<_FolioToastOverlayHost> createState() => _FolioToastOverlayHostState();
}

class _RetainedToast {
  _RetainedToast({required this.message, required this.countdownDuration});

  ToastMessage message;
  Duration? countdownDuration;
  bool exiting = false;
}

class _FolioToastOverlayHostState extends State<_FolioToastOverlayHost> {
  final List<_RetainedToast> _retained = <_RetainedToast>[];

  @override
  void initState() {
    super.initState();
    _syncFromNotifier(notify: false);
    widget.controller.toast.addListener(_onToastChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_retained.any((slot) => slot.exiting) &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        )) {
      _retained.removeWhere((slot) => slot.exiting);
    }
  }

  @override
  void didUpdateWidget(covariant _FolioToastOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller.toast, widget.controller.toast)) {
      oldWidget.controller.toast.removeListener(_onToastChanged);
      widget.controller.toast.addListener(_onToastChanged);
      _retained.clear();
      _syncFromNotifier(notify: false);
      return;
    }
    if (widget.controller.reduceMotionOverride &&
        _retained.any((slot) => slot.exiting)) {
      _retained.removeWhere((slot) => slot.exiting);
    }
  }

  @override
  void dispose() {
    widget.controller.toast.removeListener(_onToastChanged);
    super.dispose();
  }

  void _onToastChanged() => _syncFromNotifier(notify: true);

  Duration? _countdownFor(ToastMessage toast) {
    if (!toast.extendable && toast.actionKey == null) return null;
    final dur = widget.controller.toast.totalDurationFor(toast.id);
    return dur > Duration.zero ? dur : null;
  }

  void _syncFromNotifier({required bool notify}) {
    final active = widget.controller.toast.stack;
    final activeById = <int, ToastMessage>{for (final t in active) t.id: t};
    final reduced =
        notify &&
        mounted &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        );
    void mutate() {
      for (final slot in _retained) {
        final next = activeById.remove(slot.message.id);
        if (next != null) {
          slot
            ..message = next
            ..countdownDuration = _countdownFor(next)
            ..exiting = false;
        } else {
          slot.exiting = true;
        }
      }
      if (reduced) _retained.removeWhere((slot) => slot.exiting);
      for (final toast in active) {
        if (!activeById.containsKey(toast.id)) continue;
        _retained.add(
          _RetainedToast(
            message: toast,
            countdownDuration: _countdownFor(toast),
          ),
        );
      }
    }

    notify ? setState(mutate) : mutate();
  }

  void _handleExitComplete(int toastId) {
    if (!mounted) return;
    setState(() {
      _retained.removeWhere((s) => s.exiting && s.message.id == toastId);
    });
  }

  String _formatMessage(ToastMessage msg, BistreLocalizationController l10n) {
    final base = l10n.t(msg.key, resolveToastArgs(msg.args, l10n));
    final detail = msg.detail?.trim();
    return detail != null && detail.isNotEmpty
        ? l10n.joinMeta([base, detail])
        : base;
  }

  (bool, double) _resolveToastLayout(FolioController ctrl) {
    final chatVisible = !ctrl.settingsOpen && !hasShellModalOverlayOpen(ctrl);
    if (!chatVisible) return (false, 0.0);
    final empty = ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming;
    if (!ctrl.hasConfiguredProvider && empty) return (false, 0.0);
    final extra =
        (ctrl.threadStore.activeTodos.isNotEmpty ? 48.0 : 0.0) +
        (FloatingVoicePill.shows(ctrl) ? 64.0 : 0.0);
    return (true, extra);
  }

  Widget _buildBanner(
    _RetainedToast slot, {
    required int topId,
    required bool clearComposer,
  }) {
    final ctrl = widget.controller, l10n = widget.l10n, theme = widget.theme;
    final msg = slot.message;
    String? opt(bool on, L10nKey k) => on ? l10n.t(k) : null;
    return FolioToastBanner(
      key: ValueKey<int>(msg.id),
      standalone: false,
      surfaceKey: msg.id == topId
          ? const Key('folio_toast_surface')
          : ValueKey<String>('folio_toast_surface_${msg.id}'),
      visible: !slot.exiting,
      onExitComplete: () => _handleExitComplete(msg.id),
      clearHeader: clearComposer,
      message: _formatMessage(msg, l10n),
      dotColor: switch (msg.tone) {
        ToastTone.ok => theme.statusOk,
        ToastTone.warn => theme.statusWarn,
        ToastTone.error => theme.statusErr,
        ToastTone.info => theme.accentBrass,
      },
      assertive: msg.tone == ToastTone.error,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      actionLabel: msg.actionKey == null ? null : l10n.t(msg.actionKey!),
      onAction: msg.onAction,
      extendLabel: opt(msg.canExtend, L10nKey.toastExtendTime),
      extendSemanticsLabel: opt(
        msg.canExtend,
        L10nKey.toastExtendTimeSemantics,
      ),
      onExtend: msg.canExtend ? () => ctrl.toast.extendById(msg.id) : null,
      dismissLabel: l10n.t(L10nKey.shellDismiss),
      onDismiss: () => ctrl.toast.dismissById(msg.id, triggerExpire: true),
      onPauseChanged: ctrl.toast.setPaused,
      pauseForAccessibleNavigation: msg.extendable,
      expiryWarning: msg.expiryWarning,
      expiryWarningLabel: opt(msg.extendable, L10nKey.toastExpiryWarning),
      countdownDuration: slot.countdownDuration,
      countdownPaused: ctrl.toast.isPaused,
      countdownVersion: msg.extensionsUsed,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_retained.isEmpty) return const SizedBox.shrink();
    final ctrl = widget.controller;
    return ListenableSelector<(bool, double)>(
      listenable: Listenable.merge([
        ctrl.stores.modal,
        ctrl.prefs,
        ctrl.stores.workspace,
        ctrl.stores.composer,
        ctrl.voiceControlsState,
      ]),
      selector: () => _resolveToastLayout(ctrl),
      builder: (context, layout, _) {
        final (clearComposer, extraBottomInset) = layout;
        final topId = _retained
            .lastWhere((s) => !s.exiting, orElse: () => _retained.last)
            .message
            .id;
        return FolioToastStack(
          clearHeader: clearComposer,
          extraBottomInset: extraBottomInset,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          children: [
            for (final slot in _retained)
              _buildBanner(slot, topId: topId, clearComposer: clearComposer),
          ],
        );
      },
    );
  }
}
