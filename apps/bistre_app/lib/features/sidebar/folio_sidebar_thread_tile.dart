import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_focus_ring.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/ink_text_style.dart';
import '../../design/primitives/tap_target_expander.dart';
import '../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_bulk_bar.dart';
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
    this.onToggleArchive,
    this.onToggleBulkSelect,
    this.onEnterSelectionMode,
    this.selectionMode = false,
    this.isBulkSelected = false,
    this.isArchived = false,
    this.searchQuery = '',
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
  final bool selectionMode, isBulkSelected, isArchived;
  final String searchQuery;
  final String? subtitle, timestampLabel;
  final VoidCallback onTap, onTogglePin, onRename, onRegenerateTitle;
  final VoidCallback onRequestDelete;
  final VoidCallback? onCancelDelete, onToggleArchive;
  final VoidCallback? onToggleBulkSelect, onEnterSelectionMode;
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
        isArchived: widget.isArchived,
        onTogglePin: widget.onTogglePin,
        onToggleArchive: widget.onToggleArchive,
        onSelectThread: widget.onEnterSelectionMode,
        onRename: widget.onRename,
        onRegenerateTitle: widget.onRegenerateTitle,
        onRequestDelete: widget.onRequestDelete,
        isGeneratingTitle: widget.isGeneratingTitle,
        isConfirmingDelete: widget.isConfirmingDelete,
      );

  Widget _buildTitleText(BistreThemeData theme) {
    final title = widget.thread.title;
    final role = widget.isSelected || widget.isBulkSelected
        ? InkTextRole.labelStrong
        : InkTextRole.bodyCompact;
    final baseColor = widget.isArchived ? theme.inkSecondary : theme.inkPrimary;
    final q = widget.searchQuery.trim();
    if (q.isNotEmpty) {
      final ranges = findFuzzyHighlightRanges(title, q);
      if (ranges.isNotEmpty) {
        final baseStyle = resolveInkTextStyle(
          role,
          theme,
          color: baseColor,
          boldText: MediaQuery.boldTextOf(context),
        );
        final matchBg = theme.reducedEffects
            ? theme.bgElevated
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.24 : 0.18);
        final matchStyle = baseStyle.copyWith(
          color: theme.inkPrimary,
          fontWeight: FontWeight.w600,
          backgroundColor: matchBg,
        );
        final spans = <TextSpan>[];
        var cursor = 0;
        for (final r in ranges) {
          if (r.start > cursor) {
            spans.add(TextSpan(text: title.substring(cursor, r.start)));
          }
          spans.add(
            TextSpan(text: title.substring(r.start, r.end), style: matchStyle),
          );
          cursor = r.end;
        }
        if (cursor < title.length) {
          spans.add(TextSpan(text: title.substring(cursor)));
        }
        return Text.rich(
          TextSpan(style: baseStyle, children: spans),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
      }
    }
    return InkText(title, role: role, color: baseColor, singleLine: true);
  }

  Widget _buildLeading(BistreThemeData theme) => bistreColumn([
    OwnDirection(text: widget.thread.title, child: _buildTitleText(theme)),
    if (widget.subtitle case final sub? when sub.isNotEmpty)
      InkText.caption(sub, color: theme.inkMuted, singleLine: true),
  ], start: true);

  Widget? _buildRestingMeta(BistreThemeData theme) {
    final showPin = widget.thread.isPinned && !widget.inPinnedGroup;
    final ts = widget.timestampLabel;
    if (!showPin && (ts == null || ts.isEmpty)) return null;
    return BistreSpacing.only(s: 6, e: 4).pad(
      bistreRow([
        if (showPin)
          SidebarPinMark(
            pinned: true,
            size: 10,
            color: theme.accentBrass.withValues(alpha: 0.88),
            reduceMotionOverride: widget.reduceMotionOverride,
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
      _QuickPinActionButton(
        pinned: isPinned,
        color: isPinned ? theme.accentBrass : theme.inkMuted,
        semanticsLabel: l10n.t(
          isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
        ),
        reduceMotionOverride: widget.reduceMotionOverride,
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
                  !widget.selectionMode &&
                  (hovered ||
                      hasFocusWithin ||
                      widget.isConfirmingDelete ||
                      _menuOpen ||
                      (isTouchPlatform && widget.isSelected));
              final activeFill = theme.reducedEffects
                  ? theme.bgElevated
                  : (theme.isDark
                        ? BistreHsv.blendOver(
                            theme.accentBrass.withValues(alpha: 0.05),
                            theme.bgElevated,
                          )
                        : BistreHsv.blendOver(
                            theme.accentBrass.withValues(alpha: 0.09),
                            theme.bgSurface,
                          ));
              final bulkFill = theme.reducedEffects
                  ? theme.bgElevated
                  : BistreHsv.blendOver(
                      theme.accentWax.withValues(
                        alpha: theme.isDark ? 0.16 : 0.10,
                      ),
                      theme.bgSurface,
                    );
              final rowHighlighted = widget.isBulkSelected || widget.isSelected;
              final railActive = widget.isBulkSelected || widget.isSelected;
              final railColor = widget.isBulkSelected
                  ? (theme.reducedEffects
                        ? theme.borderControl
                        : theme.accentWax)
                  : theme.accentBrass;
              final railKey = widget.isBulkSelected
                  ? const ValueKey<String>('bulk_selected_thread_rail')
                  : (widget.isSelected
                        ? const ValueKey<String>('active_thread_rail')
                        : null);
              return BistreFocusWithinRing(
                hasFocusWithin: hasFocusWithin,
                borderRadius: BistreRadius.control,
                reduceMotionOverride: widget.reduceMotionOverride,
                child: EaseDecoration(
                  decoration: bistreBox(
                    color: widget.isBulkSelected
                        ? bulkFill
                        : widget.isSelected
                        ? activeFill
                        : (hovered ? theme.hoverTint : null),
                    radius: BistreRadius.control,
                    borderColor: rowHighlighted && theme.reducedEffects
                        ? theme.borderControl
                        : null,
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
                          active: railActive,
                          color: railColor,
                          railKey: railKey,
                          reduceMotionOverride: widget.reduceMotionOverride,
                        ),
                      ),
                      BistreSpacing.steb(11, 5, 6, 5).pad(
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 24),
                          child: bistreRow([
                            if (widget.selectionMode)
                              SidebarBulkCheckbox(
                                visible: true,
                                checked: widget.isBulkSelected,
                                semanticsLabel: joinSemanticsLabel(
                                  l10n.t(L10nKey.threadSelect),
                                  title,
                                ),
                                reduceMotionOverride:
                                    widget.reduceMotionOverride,
                                onTap:
                                    widget.onToggleBulkSelect ?? widget.onTap,
                              ),
                            BistreInteractive(
                              focusNode: widget.focusNode,
                              selected: rowHighlighted,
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
                                reduceMotionOverride:
                                    widget.reduceMotionOverride,
                              ),
                            if (!widget.selectionMode)
                              RestAccessibleActions(
                                visible: showActions,
                                child: showActions
                                    ? _QuietActionReveal(
                                        visible: true,
                                        reduceMotionOverride:
                                            widget.reduceMotionOverride,
                                        child: _buildActions(theme, l10n, true),
                                      )
                                    : _buildActions(theme, l10n, false),
                              ),
                            if (!showActions && restingMeta != null)
                              restingMeta,
                          ], max: true),
                        ),
                      ),
                    ],
                  ),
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
    this.railKey,
  });

  final bool active, reduceMotionOverride;
  final Color color;
  final Key? railKey;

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
      key: widget.active ? widget.railKey : null,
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
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!
        ..stop()
        ..value = widget.visible ? 1.0 : 0.0;
    }
  }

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

/// Quiet `24x24` desktop quick-pin control pairing [SidebarPinMark] with tonal
/// hover/focus chrome (`deferChrome` resting feel, zero nested borders).
class _QuickPinActionButton extends StatelessWidget {
  const _QuickPinActionButton({
    required this.pinned,
    required this.color,
    required this.semanticsLabel,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool pinned, reduceMotionOverride;
  final Color color;
  final String semanticsLabel;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      semanticsLabel: semanticsLabel,
      focusBorderRadius: 6,
      onTap: onPressed,
      builder: (_, hovered, _) => SizedBox.square(
        dimension: 24 * iconScaleOf(context),
        child: DecoratedBox(
          decoration: bistreBox(
            color: hovered ? theme.hoverTint : null,
            radius: BistreRadius.chip,
            borderColor: hovered && theme.reducedEffects
                ? theme.borderControl
                : null,
          ),
          child: Center(
            child: SidebarPinMark(
              pinned: pinned,
              size: 12,
              color: hovered && !pinned ? theme.inkPrimary : color,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ),
        ),
      ),
    );
  }
}

/// Pixel-aligned pin vector mark for sidebar headers, resting badges, and
/// quick-pin actions. Morphs smoothly between tilted outline (unpinned) and
/// upright filled (pinned) via bounded VSYNC motion.
class SidebarPinMark extends StatefulWidget {
  const SidebarPinMark({
    super.key,
    required this.pinned,
    required this.color,
    this.size = 12,
    this.reduceMotionOverride = false,
  });

  final bool pinned, reduceMotionOverride;
  final Color color;
  final double size;

  @override
  State<SidebarPinMark> createState() => _SidebarPinMarkState();
}

class _SidebarPinMarkState extends State<SidebarPinMark>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!
        ..stop()
        ..value = widget.pinned ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant SidebarPinMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pinned == widget.pinned) return;
    final target = widget.pinned ? 1.0 : 0.0;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _ctrl?.stop();
      _ctrl?.value = target;
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        value: oldWidget.pinned ? 1.0 : 0.0,
        duration: BistreMotion.micro,
        reverseDuration: BistreMotion.leaving,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
    }
    unawaited(widget.pinned ? ctrl.forward() : ctrl.reverse());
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
    final scaledSize = widget.size * iconScaleOf(context);
    if (ctrl == null) {
      return SizedBox.square(
        dimension: scaledSize,
        child: CustomPaint(
          painter: SidebarPinMarkPainter(
            progress: widget.pinned ? 1.0 : 0.0,
            color: widget.color,
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: ctrl,
        builder: (_, _) => SizedBox.square(
          dimension: scaledSize,
          child: CustomPaint(
            painter: SidebarPinMarkPainter(
              progress: _curved!.value,
              color: widget.color,
            ),
          ),
        ),
      ),
    );
  }
}

/// Custom vector painter for [SidebarPinMark] with consistent `1.4 px` optical
/// stroke weight, crisp pixel-aligned geometry, and balanced negative space.
@visibleForTesting
class SidebarPinMarkPainter extends CustomPainter {
  const SidebarPinMarkPainter({required this.progress, required this.color});

  /// Normalized pin morph progress: `0.0` (unpinned tilted outline) to `1.0`
  /// (pinned upright filled silhouette).
  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final t = progress.clamp(0.0, 1.0);
    final s = size.shortestSide;
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final strokeWidth = (s * 0.12).clamp(1.25, 1.55);

    canvas.save();
    canvas.translate(cx, cy);
    // Subtle purposeful tilt: 24 deg unpinned -> 0 deg locked upright when pinned.
    canvas.rotate((1.0 - t) * (24.0 * math.pi / 180.0));
    final settleScale = 1.0 - 0.06 * math.sin(t * math.pi);
    canvas.scale(settleScale);
    canvas.translate(-cx, -cy);

    // Architectural pin head: crisp cap + tapered body with balanced negative space.
    final head = Path()
      ..moveTo(cx - s * 0.24, s * 0.15)
      ..lineTo(cx + s * 0.24, s * 0.15)
      ..lineTo(cx + s * 0.17, s * 0.44)
      ..lineTo(cx + s * 0.30, s * 0.59)
      ..lineTo(cx - s * 0.30, s * 0.59)
      ..lineTo(cx - s * 0.17, s * 0.44)
      ..close();

    if (t > 0.01) {
      canvas.drawPath(
        head,
        Paint()
          ..color = color.withValues(alpha: color.a * (0.88 * t))
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
    }

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    canvas.drawPath(head, stroke);
    canvas.drawLine(Offset(cx, s * 0.59), Offset(cx, s * 0.88), stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(SidebarPinMarkPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

/// Sidebar run-state mark pairing pixel-aligned `10 px` [BistreStatusMark]
/// with a bounded GPU-composited VSYNC state-change morph (zero idle tickers).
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
  CurvedAnimation? _curved;
  Animation<double>? _scale;
  Animation<double>? _opacity;

  void _triggerMorph() {
    if (widget.state == ThreadRunState.idle ||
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
      duration: BistreMotion.micro,
    );
    final curved = _curved ??= CurvedAnimation(
      parent: ctrl,
      curve: BistreMotion.easeOut,
    );
    _scale ??= Tween<double>(begin: 0.76, end: 1.0).animate(curved);
    _opacity ??= Tween<double>(begin: 0.45, end: 1.0).animate(curved);
    unawaited(ctrl.forward(from: 0.0));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_pulse != null &&
        _pulse!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _pulse!
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant _ThreadRunMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) _triggerMorph();
  }

  @override
  void dispose() {
    _curved?.dispose();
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
      size: 10,
      semanticsLabel: key == null ? '' : l10n.t(key),
    );
    final animating = _pulse?.isAnimating ?? false;
    return BistreSpacing.sym(6).pad(
      animating
          ? RepaintBoundary(
              child: FadeTransition(
                opacity: _opacity!,
                child: ScaleTransition(scale: _scale!, child: mark),
              ),
            )
          : mark,
    );
  }
}
