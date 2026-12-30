import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show CriticallyDampedMotionDriver;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'branch_compare_header.dart';
import 'branch_compare_views.dart';

export '../../shell/controller/branch_compare_controller.dart'
    show BranchCompareViewMode;

/// Full-bleed in-place DAG branch comparison diff canvas rendered directly
/// under [BranchJunctionBar] without duplicating the active turn above it.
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
  late final CriticallyDampedMotionDriver _transitionDriver =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: 1.0,
        openSpring: BistreMotion.disclosureSpring,
        closeSpring: BistreMotion.disclosureSpring,
      );
  late final Animation<double> _fade = Tween<double>(
    begin: 0.65,
    end: 1.0,
  ).animate(_transitionDriver.animation);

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
    if (_transitionDriver.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        )) {
      _transitionDriver.snapTo(1.0);
    }
  }

  @override
  void dispose() {
    _canvasFocus.dispose();
    _transitionDriver.dispose();
    super.dispose();
  }

  void _triggerTransition({required bool isSwap}) {
    if (isSwap) _swapTurns++;
    _isSwapTransition = isSwap;
    _transitionDriver.animateTo(
      1.0,
      from: 0.0,
      reduced: BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      ),
    );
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
    if (widget.controller.compareHydrationErrorFor(widget.parentKey) != null) {
      return _buildErrorFallback(theme, l10n);
    }

    final siblings = widget.controller.siblingNodesFor(widget.parentKey);
    final frame = widget.controller.branchCompareFrameFor(
      widget.parentKey,
      activeIndex: widget.activeIndex,
    );
    if (siblings.length <= 1 || frame == null || frame.siblings.length <= 1) {
      return const SizedBox.shrink();
    }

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
                    borderRadius: BistreRadius.card,
                    border: Border.all(color: border),
                  ),
                  child: ClipRRect(
                    borderRadius: const BorderRadius.all(
                      Radius.circular(BistreRadius.r10 - 1),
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
                          effectiveMode: effectiveMode,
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
                            swapAnimation: _transitionDriver.animation,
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
    required BranchCompareViewMode effectiveMode,
    required BranchCompareFrame frame,
    required EngineNode baseNode,
    required EngineNode compareNode,
    required BranchSiblingSummary baseSummary,
    required BranchSiblingSummary compareSummary,
  }) {
    final baseActive = baseSummary.index == widget.activeIndex;
    final compareActive = compareSummary.index == widget.activeIndex;
    final reduce = widget.controller.reduceMotionOverride;
    final body = effectiveMode == BranchCompareViewMode.diffHighlight
        ? BranchDiffHighlightView(
            rows: frame.diffRows,
            fallbackContent: compareNode.content,
            reduceMotionOverride: reduce,
            onCopyCompare: () =>
                widget.controller.copyText(compareNode.content),
          )
        : BranchCompareDualView(
            controller: widget.controller,
            sideBySide: effectiveMode == BranchCompareViewMode.sideBySide,
            baseNode: baseNode,
            compareNode: compareNode,
            baseSummary: baseSummary,
            compareSummary: compareSummary,
            baseIsActive: baseActive,
            compareIsActive: compareActive,
            reduceMotionOverride: reduce,
            onCopyBranch: (n) => widget.controller.copyText(n.content),
            onRestoreBranch: widget.onSelectBranch,
          );
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    )) {
      return body;
    }
    return AnimatedBuilder(
      animation: _transitionDriver.animation,
      builder: (ctx, child) {
        final t = _transitionDriver.value;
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

/// Dual-pane branch comparison view rendering synchronized side-by-side plates
/// or full-width stacked plates depending on [sideBySide].
class BranchCompareDualView extends StatefulWidget {
  const BranchCompareDualView({
    super.key,
    required this.controller,
    required this.sideBySide,
    required this.baseNode,
    required this.compareNode,
    required this.baseSummary,
    required this.compareSummary,
    required this.baseIsActive,
    required this.compareIsActive,
    this.maxPaneHeight = 520,
    this.reduceMotionOverride = false,
    this.onCopyBranch,
    this.onRestoreBranch,
  });

  final FolioController controller;
  final EngineNode baseNode, compareNode;
  final BranchSiblingSummary baseSummary, compareSummary;
  final bool sideBySide, baseIsActive, compareIsActive, reduceMotionOverride;
  final double maxPaneHeight;
  final ValueChanged<EngineNode>? onCopyBranch;
  final ValueChanged<int>? onRestoreBranch;

  @override
  State<BranchCompareDualView> createState() => _BranchCompareDualViewState();
}

class _BranchCompareDualViewState extends State<BranchCompareDualView> {
  final ScrollController _baseScroll = ScrollController(),
      _compareScroll = ScrollController();
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    _baseScroll.addListener(() => _syncScroll(_baseScroll, _compareScroll));
    _compareScroll.addListener(() => _syncScroll(_compareScroll, _baseScroll));
  }

  @override
  void dispose() {
    _baseScroll.dispose();
    _compareScroll.dispose();
    super.dispose();
  }

  void _syncScroll(ScrollController src, ScrollController dst) {
    if (_syncing || !src.hasClients || !dst.hasClients) return;
    final srcMax = src.position.maxScrollExtent,
        dstMax = dst.position.maxScrollExtent;
    if (srcMax <= 0 || dstMax <= 0) return;
    _syncing = true;
    try {
      dst.jumpTo((src.offset / srcMax).clamp(0.0, 1.0) * dstMax);
    } finally {
      _syncing = false;
    }
  }

  Widget _plate(
    String key,
    ScrollController? scroll,
    EngineNode node,
    BranchSiblingSummary summary,
    bool active,
  ) => buildBranchComparePlate(
    widget.controller,
    summary,
    node,
    isActive: active,
    reduceMotionOverride: widget.reduceMotionOverride,
    onCopyBranch: widget.onCopyBranch,
    onRestoreBranch: widget.onRestoreBranch,
    wrapBody: scroll == null
        ? null
        : (body) => SingleChildScrollView(
            key: ValueKey(key),
            controller: scroll,
            child: body,
          ).constrain(maxHeight: widget.maxPaneHeight),
  );

  @override
  Widget build(BuildContext context) {
    if (!widget.sideBySide) {
      return bistreColumn([
        _plate(
          'branch_compare_stack_base',
          null,
          widget.baseNode,
          widget.baseSummary,
          widget.baseIsActive,
        ),
        _plate(
          'branch_compare_stack_compare',
          null,
          widget.compareNode,
          widget.compareSummary,
          widget.compareIsActive,
        ),
      ], spacing: BistreSpacing.s12);
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: BistreSpacing.s12,
      children: [
        _plate(
          'branch_compare_scroll_base',
          _baseScroll,
          widget.baseNode,
          widget.baseSummary,
          widget.baseIsActive,
        ).exp,
        _plate(
          'branch_compare_scroll_compare',
          _compareScroll,
          widget.compareNode,
          widget.compareSummary,
          widget.compareIsActive,
        ).exp,
      ],
    );
  }
}
