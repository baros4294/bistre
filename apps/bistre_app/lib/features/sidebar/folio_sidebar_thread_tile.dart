import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_rows.dart';

const double _kActiveThreadRailWidth = 2.5;
const Map<ShortcutActivator, Intent> _kThreadEnterShortcut = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
};

/// Editorial thread history row with a crisp `2.5 px` start-edge `accentBrass`
/// active rail (RTL-mirrored), flat tonal active/hover hierarchy, subtle tabular
/// timestamp at rest, VSYNC live streaming indicator, and quiet hover/focus-reveal
/// row actions.
class ThreadListTile extends StatefulWidget {
  const ThreadListTile({
    super.key,
    required this.thread,
    required this.runState,
    required this.isSelected,
    required this.isConfirmingDelete,
    required this.isGeneratingTitle,
    required this.subtitle,
    required this.onTap,
    required this.onTogglePin,
    required this.onRename,
    required this.onRegenerateTitle,
    required this.onRequestDelete,
    this.timestampLabel,
    this.inPinnedGroup = false,
    this.confirmBeforeDelete = false,
    this.onCancelDelete,
    this.reduceMotionOverride = false,
    this.focusNode,
  });

  final EngineThread thread;
  final ThreadRunState runState;
  final bool isSelected, isConfirmingDelete, isGeneratingTitle, inPinnedGroup;
  final String? subtitle, timestampLabel;
  final VoidCallback onTap, onTogglePin, onRename, onRegenerateTitle;
  final VoidCallback onRequestDelete;
  final VoidCallback? onCancelDelete;
  final bool confirmBeforeDelete, reduceMotionOverride;
  final FocusNode? focusNode;

  @override
  State<ThreadListTile> createState() => _ThreadListTileState();
}

class _ThreadListTileState extends State<ThreadListTile> {
  final FocusNode _menuFocus = FocusNode(debugLabel: 'thread_tile_actions');
  FolioOverlayController? _menuCtrl;
  bool _menuOpen = false;

  @override
  void dispose() {
    _menuFocus.dispose();
    super.dispose();
  }

  void _openMenuFromRest() {
    final ctrl = _menuCtrl ??= FolioOverlayController();
    setState(() => _menuOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ctrl.show();
    });
  }

  List<ContextMenuEntry> _buildEntries(BistreLocalizationController l10n) =>
      buildThreadContextMenuEntries(
        l10n: l10n,
        isPinned: widget.thread.isPinned,
        onTogglePin: widget.onTogglePin,
        onRename: widget.onRename,
        onRegenerateTitle: widget.onRegenerateTitle,
        onRequestDelete: widget.onRequestDelete,
        isGeneratingTitle: widget.isGeneratingTitle,
        isConfirmingDelete: widget.isConfirmingDelete,
      );

  Widget _buildLeading(BistreThemeData theme) => bistreColumn([
    OwnDirection(
      text: widget.thread.title,
      child: InkText(
        widget.thread.title,
        role: widget.isSelected
            ? InkTextRole.labelStrong
            : InkTextRole.bodyCompact,
        color: theme.inkPrimary,
        singleLine: true,
      ),
    ),
    if (widget.subtitle case final sub? when sub.isNotEmpty)
      InkText.caption(sub, color: theme.inkMuted, singleLine: true),
  ], start: true);

  Widget? _buildRestingMeta(BistreThemeData theme) {
    final showPin = widget.thread.isPinned && !widget.inPinnedGroup;
    final ts = widget.timestampLabel;
    if (!showPin && (ts == null || ts.isEmpty)) return null;
    return BistreSpacing.only(s: 6, e: 2).pad(
      bistreRow([
        if (showPin)
          BistreUiIcon.pinFilled.glyph(
            10,
            theme.accentBrass.withValues(alpha: 0.85),
          ),
        if (ts != null && ts.isNotEmpty)
          InkText.caption(
            ts,
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
          ),
      ], spacing: 4),
    );
  }

  Widget _buildActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool visible,
  ) {
    final actionsLabel = l10n.t(L10nKey.shellHeaderChatActions);
    if (!visible) {
      return Semantics(
        button: true,
        enabled: true,
        label: actionsLabel,
        onTap: _openMenuFromRest,
        child: FocusableActionDetector(
          focusNode: _menuFocus,
          child: GestureDetector(
            onTap: _openMenuFromRest,
            child: const SizedBox(width: 1, height: 1),
          ),
        ),
      );
    }
    final overflowBtn = BistreOverflowMenuButton(
      controller: _menuCtrl,
      focusNode: _menuFocus,
      semanticsLabel: actionsLabel,
      idleColor: theme.inkMuted,
      reduceMotionOverride: widget.reduceMotionOverride,
      onDismiss: widget.onCancelDelete,
      onOpenChanged: (open) {
        if (_menuOpen != open) setState(() => _menuOpen = open);
      },
      menuBuilder: (_, close) => contextMenuEntryList(_buildEntries(l10n), (e) {
        if (e.destructive) BistreHaptics.destructive();
        if (!e.destructive ||
            !widget.confirmBeforeDelete ||
            widget.isConfirmingDelete) {
          close(immediate: true);
        }
        e.onSelected!();
      }, autofocusFirst: true),
    );
    if (isTouchPlatform) return overflowBtn;
    final isPinned = widget.thread.isPinned;
    return bistreRow([
      BistreIconButton(
        icon: isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        size: 12,
        dimension: 24,
        color: isPinned ? theme.accentBrass : theme.inkMuted,
        semanticsLabel: l10n.t(
          isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
        ),
        deferChrome: true,
        onPressed: widget.onTogglePin,
      ),
      overflowBtn,
    ], spacing: 2);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = widget.thread.title;
    final restingMeta = _buildRestingMeta(theme);

    return BistreSpacing.only(b: 2).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPress: isTouchPlatform ? _openMenuFromRest : null,
          child: BistreActionRow(
            selected: widget.isSelected,
            builder: (_, hovered, hasFocusWithin) {
              final showActions =
                  hovered ||
                  hasFocusWithin ||
                  widget.isConfirmingDelete ||
                  _menuOpen ||
                  (isTouchPlatform && widget.isSelected);
              final activeFill = theme.reducedEffects
                  ? theme.bgElevated
                  : BistreHsv.blendOver(
                      theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.14 : 0.09,
                      ),
                      theme.bgSurface,
                    );
              return EaseDecoration(
                decoration: bistreBox(
                  color: widget.isSelected
                      ? activeFill
                      : (hovered ? theme.hoverTint : null),
                  radius: BistreRadius.control,
                  borderColor: hasFocusWithin
                      ? theme.accentBrass
                      : (widget.isSelected && theme.reducedEffects
                            ? theme.borderControl
                            : null),
                  borderWidth: hasFocusWithin ? 2 : 1,
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    PositionedDirectional(
                      start: 0,
                      top: 6,
                      bottom: 6,
                      width: _kActiveThreadRailWidth,
                      child: _ActiveThreadRail(
                        active: widget.isSelected,
                        color: theme.accentBrass,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                    ),
                    BistreSpacing.steb(11, 7, 6, 7).pad(
                      bistreRow([
                        BistreInteractive(
                          focusNode: widget.focusNode,
                          selected: widget.isSelected,
                          showDefaultFocusRing: false,
                          semanticsLabel: joinSemanticsLabel(
                            title,
                            widget.subtitle,
                          ),
                          shortcuts: _kThreadEnterShortcut,
                          onTap: widget.onTap,
                          builder: (_, _, _) => _buildLeading(theme),
                        ).exp,
                        if (widget.runState != ThreadRunState.idle)
                          _ThreadRunMark(
                            state: widget.runState,
                            reduceMotionOverride: widget.reduceMotionOverride,
                          ),
                        RestAccessibleActions(
                          visible: showActions,
                          child: _QuietActionReveal(
                            visible: showActions,
                            reduceMotionOverride: widget.reduceMotionOverride,
                            child: _buildActions(theme, l10n, showActions),
                          ),
                        ),
                        if (!showActions && restingMeta != null) restingMeta,
                      ], max: true),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// GPU-composited `2.5 px` start-edge `accentBrass` rail with VSYNC scale+fade
/// activation and zero idle tickers (instant under reduced motion).
class _ActiveThreadRail extends StatefulWidget {
  const _ActiveThreadRail({
    required this.active,
    required this.color,
    required this.reduceMotionOverride,
  });

  final bool active, reduceMotionOverride;
  final Color color;

  @override
  State<_ActiveThreadRail> createState() => _ActiveThreadRailState();
}

class _ActiveThreadRailState extends State<_ActiveThreadRail>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;

  void _sync({required bool animate}) {
    final target = widget.active ? 1.0 : 0.0;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!animate || reduced) {
      if (_ctrl != null) {
        _ctrl!.stop();
        _ctrl!.value = target;
      }
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        value: widget.active ? 0.0 : 1.0,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
    }
    ctrl
      ..duration = BistreMotion.micro
      ..reverseDuration = BistreMotion.leaving;
    unawaited(widget.active ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!.value = widget.active ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant _ActiveThreadRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _sync(animate: true);
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    final bar = DecoratedBox(
      key: widget.active ? const ValueKey<String>('active_thread_rail') : null,
      decoration: BoxDecoration(
        color: widget.color,
        borderRadius: const BorderRadius.all(Radius.circular(2)),
      ),
    );
    if (ctrl == null) {
      return widget.active ? bar : const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: ctrl,
      child: bar,
      builder: (_, child) {
        if (!widget.active && ctrl.value == 0.0) {
          return const SizedBox.shrink();
        }
        if (widget.active && ctrl.value == 1.0) return child!;
        final anim = _curved!;
        return RepaintBoundary(
          child: FadeTransition(
            opacity: anim,
            child: Transform.scale(
              scaleY: 0.4 + 0.6 * anim.value,
              child: child,
            ),
          ),
        );
      },
    );
  }
}

/// GPU-composited quiet hover/focus reveal for row actions (zero idle tickers,
/// instant snap under reduced motion).
class _QuietActionReveal extends StatefulWidget {
  const _QuietActionReveal({
    required this.visible,
    required this.reduceMotionOverride,
    required this.child,
  });

  final bool visible, reduceMotionOverride;
  final Widget child;

  @override
  State<_QuietActionReveal> createState() => _QuietActionRevealState();
}

class _QuietActionRevealState extends State<_QuietActionReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;

  @override
  void didUpdateWidget(covariant _QuietActionReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible == widget.visible) return;
    if (!widget.visible ||
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl?.stop();
      _ctrl?.value = widget.visible ? 1.0 : 0.0;
      return;
    }
    final ctrl = _ctrl ??= AnimationController(
      vsync: this,
      duration: BistreMotion.micro,
    );
    _curved ??= CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut);
    unawaited(ctrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    if (!widget.visible || ctrl == null || !ctrl.isAnimating) {
      return widget.child;
    }
    return RepaintBoundary(
      child: FadeTransition(opacity: _curved!, child: widget.child),
    );
  }
}

/// Sidebar run-state mark pairing geometric [BistreStatusMark] with a bounded
/// GPU-composited VSYNC activation pulse when a thread begins streaming.
class _ThreadRunMark extends StatefulWidget {
  const _ThreadRunMark({
    required this.state,
    required this.reduceMotionOverride,
  });

  final ThreadRunState state;
  final bool reduceMotionOverride;

  @override
  State<_ThreadRunMark> createState() => _ThreadRunMarkState();
}

class _ThreadRunMarkState extends State<_ThreadRunMark>
    with SingleTickerProviderStateMixin {
  AnimationController? _pulse;
  Animation<double>? _scale;

  void _triggerEntrance() {
    if (widget.state != ThreadRunState.running ||
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _pulse?.stop();
      _pulse?.value = 1.0;
      return;
    }
    final ctrl = _pulse ??= AnimationController(
      vsync: this,
      duration: BistreMotion.arriving,
    );
    _scale ??= Tween<double>(
      begin: 0.72,
      end: 1.0,
    ).animate(CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut));
    unawaited(ctrl.forward(from: 0.0));
  }

  @override
  void didUpdateWidget(covariant _ThreadRunMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) _triggerEntrance();
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final (shape, color, key) = switch (widget.state) {
      ThreadRunState.running => (
        BistreStatusShape.ring,
        theme.accentBrass,
        L10nKey.sidebarRunRunning,
      ),
      ThreadRunState.awaitingApproval => (
        BistreStatusShape.triangle,
        theme.statusWarn,
        L10nKey.sidebarRunAwaiting,
      ),
      ThreadRunState.doneUnread => (
        BistreStatusShape.dot,
        theme.accentWax,
        L10nKey.sidebarRunDoneUnread,
      ),
      ThreadRunState.failed => (
        BistreStatusShape.cross,
        theme.statusErr,
        L10nKey.sidebarRunFailed,
      ),
      ThreadRunState.idle => (BistreStatusShape.dot, theme.inkMuted, null),
    };
    final mark = BistreStatusMark(
      shape: shape,
      color: color,
      size: 9,
      semanticsLabel: key == null ? '' : l10n.t(key),
    );
    final animating =
        widget.state == ThreadRunState.running &&
        (_pulse?.isAnimating ?? false);
    return BistreSpacing.sym(6).pad(
      animating
          ? RepaintBoundary(
              child: ScaleTransition(scale: _scale!, child: mark),
            )
          : mark,
    );
  }
}
