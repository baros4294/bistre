import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'branch_compare_header.dart';
import 'branch_compare_views.dart';

export '../../shell/controller/branch_compare_controller.dart'
    show BranchCompareViewMode;

/// Full-bleed inline DAG branch comparison diff canvas rendered inside the Living Folio.
///
/// Replaces the legacy boxed pill card with vertical fuzzy-searchable A/B branch pickers,
/// a GPU-composited swap control, ordered Rust line-diff markers, and a fixed 3-mode view
/// switcher (`Diff-Highlight`, `Side-by-Side`, `Stacked`).
class BranchCompareCanvas extends StatefulWidget {
  const BranchCompareCanvas({
    super.key,
    required this.controller,
    required this.parentKey,
    required this.activeIndex,
    required this.onSelectBranch,
    required this.onClose,
  });

  final FolioController controller;
  final String parentKey;
  final int activeIndex;
  final ValueChanged<int> onSelectBranch;
  final VoidCallback onClose;

  @override
  State<BranchCompareCanvas> createState() => _BranchCompareCanvasState();
}

class _BranchCompareCanvasState extends State<BranchCompareCanvas>
    with SingleTickerProviderStateMixin {
  late final AnimationController _transitionCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.travelling,
    value: 1.0,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _transitionCtrl,
    curve: BistreMotion.easeOut,
  );
  late final Animation<double> _fade = Tween<double>(
    begin: 0.65,
    end: 1.0,
  ).animate(_curved);

  final GlobalKey _bodyKey = GlobalKey();
  final FocusNode _canvasFocus = FocusNode(
    debugLabel: 'branch_compare_canvas',
    skipTraversal: true,
  );
  int _swapTurns = 0;
  bool _isSwapTransition = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_transitionCtrl.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        )) {
      _transitionCtrl
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void dispose() {
    _canvasFocus.dispose();
    _transitionCtrl.dispose();
    super.dispose();
  }

  void _triggerTransition({required bool isSwap}) {
    if (isSwap) _swapTurns++;
    _isSwapTransition = isSwap;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (reduced) {
      _transitionCtrl.value = 1.0;
      return;
    }
    _transitionCtrl
      ..duration = isSwap ? BistreMotion.travelling : BistreMotion.arriving
      ..forward(from: 0.0);
  }

  void _handleSelectBase(int idx) {
    if (widget.controller.compareBaseIndexFor(widget.parentKey) == idx) return;
    _triggerTransition(isSwap: false);
    widget.controller.setCompareBaseBranchIndex(widget.parentKey, idx);
  }

  void _handleSelectCompare(int idx) {
    if (widget.controller.compareSiblingIndexFor(widget.parentKey) == idx) {
      return;
    }
    _triggerTransition(isSwap: false);
    widget.controller.setCompareBranchIndex(widget.parentKey, idx);
  }

  void _handleSwap() {
    _triggerTransition(isSwap: true);
    widget.controller.swapCompareBranches(
      widget.parentKey,
      activeIndex: widget.activeIndex,
    );
  }

  void _handleModeChange(BranchCompareViewMode mode) {
    if (widget.controller.compareViewModeFor(widget.parentKey) == mode) return;
    _triggerTransition(isSwap: false);
    widget.controller.setCompareViewMode(widget.parentKey, mode);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hydrationError = widget.controller.compareHydrationErrorFor(
      widget.parentKey,
    );
    if (hydrationError != null) {
      return _buildErrorFallback(theme, l10n);
    }

    final siblings = widget.controller.siblingNodesFor(widget.parentKey);
    if (siblings.length <= 1) return const SizedBox.shrink();

    final baseIdx =
        (widget.controller.compareBaseIndexFor(widget.parentKey) ??
                widget.activeIndex)
            .clamp(0, siblings.length - 1);
    final frame = projectBranchCompare(
      parentKey: widget.parentKey,
      activeIndex: baseIdx,
      compareIndex: widget.controller.compareSiblingIndexFor(widget.parentKey),
      siblings: <BranchSiblingInput>[
        for (final node in siblings)
          BranchSiblingInput(
            id: node.id,
            role: node.role,
            modelId: node.usageMeta?.modelId ?? '',
            content: node.content,
            createdAtMs: node.createdAtMs,
            descendantCount: widget.controller.descendantCountFor(node.id),
            inputTokens: node.usageMeta?.inputTokens ?? 0,
            outputTokens: node.usageMeta?.outputTokens ?? 0,
          ),
      ],
    );
    if (frame.siblings.length <= 1) return const SizedBox.shrink();

    final safeBase = frame.activeIndex.clamp(0, siblings.length - 1);
    final safeCompare = frame.compareIndex.clamp(0, siblings.length - 1);
    final viewMode = widget.controller.compareViewModeFor(widget.parentKey);
    final promoteTarget = safeCompare != widget.activeIndex
        ? safeCompare
        : (safeBase != widget.activeIndex ? safeBase : null);
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
      },
      child: Focus(
        focusNode: _canvasFocus,
        skipTraversal: true,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) {
            if (!_canvasFocus.hasFocus) _canvasFocus.requestFocus();
          },
          child: BistreSpacing.only(t: BistreSpacing.s8, b: BistreSpacing.s16)
              .pad(
                DecoratedBox(
                  key: const ValueKey<String>('branch_compare_canvas_frame'),
                  decoration: BoxDecoration(
                    color: theme.bgElevated,
                    border: BorderDirectional(
                      start: BorderSide(
                        color: theme.reducedEffects
                            ? theme.borderControl
                            : theme.accentBrass,
                        width: 2,
                      ),
                      top: BorderSide(color: border),
                      bottom: BorderSide(color: border),
                    ),
                  ),
                  child: LayoutBuilder(
                    builder: (ctx, constraints) {
                      final compact =
                          constraints.maxWidth <
                              BistreBreakpoints.compactPane ||
                          textScaleOf(ctx) >= 1.6;
                      final canSplit =
                          constraints.maxWidth >=
                              BistreBreakpoints.splitDiffMin &&
                          textScaleOf(ctx) < 1.6;
                      final effectiveMode =
                          viewMode == BranchCompareViewMode.sideBySide &&
                              !canSplit
                          ? BranchCompareViewMode.stacked
                          : viewMode;
                      final animatedBody = _buildAnimatedBody(
                        viewMode: viewMode,
                        canSplit: canSplit,
                        frame: frame,
                        baseNode: siblings[safeBase],
                        compareNode: siblings[safeCompare],
                        baseSummary: frame.siblings[safeBase],
                        compareSummary: frame.siblings[safeCompare],
                      );
                      return bistreColumn([
                        BranchCompareHeader(
                          frame: frame,
                          activeIndex: widget.activeIndex,
                          safeBase: safeBase,
                          safeCompare: safeCompare,
                          viewMode: viewMode,
                          promoteTarget: promoteTarget,
                          compact: compact,
                          reduceMotionOverride:
                              widget.controller.reduceMotionOverride,
                          swapAnimation: _curved,
                          swapTurns: _swapTurns,
                          isSwapTransition: _isSwapTransition,
                          onSelectBase: _handleSelectBase,
                          onSelectCompare: _handleSelectCompare,
                          onSwap: _handleSwap,
                          onSelectMode: _handleModeChange,
                          onPromote: widget.onSelectBranch,
                          onClose: widget.onClose,
                        ),
                        if (effectiveMode ==
                            BranchCompareViewMode.diffHighlight)
                          animatedBody
                        else
                          BistreSpacing.xy(
                            BistreSpacing.s12,
                            BistreSpacing.s12,
                          ).pad(animatedBody),
                      ]);
                    },
                  ),
                ),
              ),
        ),
      ),
    );
  }

  Widget _buildErrorFallback(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => BistreSpacing.only(t: BistreSpacing.s12, b: BistreSpacing.s16).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: theme.borderHairline),
          bottom: BorderSide(color: theme.borderHairline),
        ),
      ),
      child: BistreSpacing.xy(4, 12).pad(
        bistreRow(
          [
            BistreUiIcon.info.glyph(15, theme.statusErr),
            InkText.compact(
              l10n.t(L10nKey.chatBranchCompareLoadError),
              color: theme.inkSecondary,
            ).exp,
            EngravedButton(
              key: const ValueKey<String>('branch_compare_retry'),
              label: l10n.t(L10nKey.chatBranchCompareRetry),
              compact: true,
              onPressed: () =>
                  widget.controller.retryCompareHydration(widget.parentKey),
            ),
            bistreCloseButton(
              l10n.t(L10nKey.chatBranchCompareClose),
              widget.onClose,
              size: 13,
              dimension: 28,
            ),
          ],
          spacing: BistreSpacing.s8,
          max: true,
        ),
      ),
    ),
  );

  Widget _buildAnimatedBody({
    required BranchCompareViewMode viewMode,
    required bool canSplit,
    required BranchCompareFrame frame,
    required EngineNode baseNode,
    required EngineNode compareNode,
    required BranchSiblingSummary baseSummary,
    required BranchSiblingSummary compareSummary,
  }) {
    final effectiveMode =
        viewMode == BranchCompareViewMode.sideBySide && !canSplit
        ? BranchCompareViewMode.stacked
        : viewMode;
    final body = switch (effectiveMode) {
      BranchCompareViewMode.diffHighlight => BranchDiffHighlightView(
        rows: frame.diffRows,
        fallbackContent: compareNode.content,
        compareSummary: compareSummary,
        compareIsActive: compareSummary.index == widget.activeIndex,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onCopyCompare: () => widget.controller.copyText(compareNode.content),
        onRestoreCompare: () => widget.onSelectBranch(compareSummary.index),
      ),
      BranchCompareViewMode.sideBySide => BranchSideBySideView(
        controller: widget.controller,
        baseNode: baseNode,
        compareNode: compareNode,
        baseSummary: baseSummary,
        compareSummary: compareSummary,
        baseIsActive: baseSummary.index == widget.activeIndex,
        compareIsActive: compareSummary.index == widget.activeIndex,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onCopyBranch: (n) => widget.controller.copyText(n.content),
        onRestoreBranch: widget.onSelectBranch,
      ),
      BranchCompareViewMode.stacked => BranchStackedView(
        controller: widget.controller,
        baseNode: baseNode,
        compareNode: compareNode,
        baseSummary: baseSummary,
        compareSummary: compareSummary,
        baseIsActive: baseSummary.index == widget.activeIndex,
        compareIsActive: compareSummary.index == widget.activeIndex,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onCopyBranch: (n) => widget.controller.copyText(n.content),
        onRestoreBranch: widget.onSelectBranch,
      ),
    };
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    )) {
      return body;
    }
    return AnimatedBuilder(
      animation: _curved,
      builder: (ctx, child) {
        final t = _curved.value;
        if (t >= 1.0) return child!;
        final rtl = Directionality.of(ctx) == TextDirection.rtl;
        final dx = _isSwapTransition
            ? (rtl ? -1.0 : 1.0) * 10.0 * (1 - t)
            : 0.0;
        final dy = _isSwapTransition ? 0.0 : 6.0 * (1 - t);
        return RepaintBoundary(
          child: FadeTransition(
            opacity: _fade,
            child: Transform.translate(offset: Offset(dx, dy), child: child),
          ),
        );
      },
      child: KeyedSubtree(key: _bodyKey, child: body),
    );
  }
}
