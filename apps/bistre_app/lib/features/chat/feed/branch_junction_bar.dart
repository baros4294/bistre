import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart' show EaseDecoration;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'branch_navigator_popover.dart';
import 'folio_passage_item.dart' show PickerAnchorSlot;

/// Quiet `1 px` hairline-separated metadata items (model / timestamp / turns).
Widget buildBranchMetaTokens(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  BranchSiblingSummary summary, {
  bool includeModel = true,
}) {
  final tokens = <String>[
    if (includeModel && summary.modelId.isNotEmpty)
      l10n.isolate(summary.modelId),
    if (summary.createdAtMs > 0)
      l10n.isolate(
        l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(summary.createdAtMs),
        ),
      ),
    l10n.t(L10nKey.chatBranchCompareTurns, {'count': summary.descendantCount}),
  ];
  if (tokens.isEmpty) return const SizedBox.shrink();
  final rule = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  return bistreWrap(
    [
      for (var i = 0; i < tokens.length; i++) ...[
        if (i > 0)
          ColoredBox(color: rule, child: const SizedBox(width: 1, height: 10)),
        InkText(
          tokens[i],
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
      ],
    ],
    spacing: 6,
    runSpacing: 2,
    center: true,
  );
}

/// Full-rail architectural Fork Junction Bar rendered above every forked turn
/// (user or assistant), anchoring the active branch pager and compare toggle.
class BranchJunctionBar extends StatefulWidget {
  const BranchJunctionBar({
    super.key,
    required this.controller,
    required this.branch,
    required this.comparing,
    required this.reduceMotionOverride,
    required this.onDelta,
    required this.onSelectIndex,
    required this.onToggleCompare,
    this.descendantCount = 0,
  });

  final FolioController controller;
  final BranchSlotInfo branch;
  final bool comparing, reduceMotionOverride;
  final ValueChanged<int> onDelta, onSelectIndex;
  final VoidCallback onToggleCompare;
  final int descendantCount;

  @override
  State<BranchJunctionBar> createState() => _BranchJunctionBarState();
}

class _BranchJunctionBarState extends State<BranchJunctionBar> {
  final PickerAnchorSlot _slot = (
    ctrl: FolioOverlayController(),
    link: LayerLink(),
    key: GlobalKey(),
  );

  @override
  void dispose() {
    _slot.ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final accent = hc ? theme.borderControl : theme.accentBrass;
    final rule = widget.comparing
        ? (hc ? theme.borderControl : accent.withValues(alpha: 0.36))
        : (hc ? theme.borderControl : theme.borderHairline);
    final label = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': widget.branch.index + 1,
    });
    final turns = widget.descendantCount > 1
        ? l10n.t(L10nKey.chatBranchCompareTurns, {
            'count': widget.descendantCount,
          })
        : null;

    final leftCluster = bistreRow([
      BistreUiIcon.branchTree.glyph(12, accent),
      InkText(
        label,
        role: InkTextRole.sectionEyebrow,
        color: widget.comparing ? accent : theme.inkSecondary,
        tabularFigures: true,
        singleLine: true,
      ).flexible,
      if (turns != null) ...[
        ColoredBox(color: rule, child: const SizedBox(width: 1, height: 10)),
        InkText(
          turns,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ).flexible,
      ],
    ], spacing: 6);
    final pager = buildPassageBranchNavigatorPager(
      controller: widget.controller,
      slot: _slot,
      branch: widget.branch,
      onDelta: widget.onDelta,
      onSelectIndex: widget.onSelectIndex,
      comparing: widget.comparing,
      reduceMotionOverride: widget.reduceMotionOverride,
      onToggleCompare: widget.onToggleCompare,
    );

    return BistreSpacing.only(t: 12, b: 2).pad(
      LayoutBuilder(
        builder: (ctx, c) {
          if (c.maxWidth < 340 || textScaleOf(ctx) >= 1.5) {
            return SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [leftCluster, pager],
                spacing: BistreSpacing.s8,
                runSpacing: BistreSpacing.s4,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            );
          }
          return bistreRow(
            [
              leftCluster,
              ColoredBox(color: rule, child: const SizedBox(height: 1)).exp,
              pager,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          );
        },
      ),
    );
  }
}

/// Compact inline branch switcher (`< 1 / 2 v > | [branchTree]`) with keyboard
/// arrow navigation, fork navigator popover trigger, and compare toggle.
Widget buildPassageBranchPager(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required int index,
  required int total,
  required ValueChanged<int> onDelta,
  bool comparing = false,
  bool navigatorOpen = false,
  bool reduceMotionOverride = false,
  VoidCallback? onOpenNavigator,
  VoidCallback? onToggleCompare,
}) {
  final hc = theme.reducedEffects, active = comparing || navigatorOpen;
  final hairline = hc ? theme.borderControl : theme.borderHairline;
  final accentInk = hc ? theme.borderControl : theme.accentBrass;
  final fill = hc
      ? theme.bgSurface
      : active
      ? BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.10),
          theme.bgSurface,
        )
      : theme.recessedSurfaceOn(
          theme.bgCanvas,
          lightDepth: 0.03,
          darkDepth: 0.22,
        );
  final borderColor = active
      ? (hc
            ? theme.borderControl
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.44 : 0.34))
      : hairline;
  final indicator = l10n.t(L10nKey.chatBranchIndicator, {
    'current': index + 1,
    'total': total,
  });
  final counterText = Directionality(
    textDirection: TextDirection.ltr,
    child: BistreSpacing.sym(4).pad(
      bistreRow([
        InkText.caption(
          indicator,
          color: active ? accentInk : theme.inkPrimary,
          fontWeight: active ? FontWeight.w600 : FontWeight.w500,
          singleLine: true,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
        ),
        if (onOpenNavigator != null)
          VSyncDisclosureChevron(
            open: navigatorOpen,
            vertical: true,
            size: 10,
            color: active ? accentInk : theme.inkMuted,
            reduceMotionOverride: reduceMotionOverride,
          ),
      ], spacing: 3),
    ),
  );
  final counter = onOpenNavigator == null
      ? counterText
      : AdaptiveTapTarget(
          compact: true,
          child: BistreInteractive(
            key: const ValueKey<String>('passage_branch_counter'),
            semanticsLabel: l10n.t(L10nKey.chatBranchCounterSemantics, {
              'indicator': bidiIsolateAuto(indicator),
            }),
            expanded: navigatorOpen,
            onTap: onOpenNavigator,
            builder: (_, hov, foc) => Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: bistrePanel(
                hov || foc || navigatorOpen ? theme.hoverTint : null,
                radius: BistreRadius.tiny,
                child: counterText,
              ),
            ),
          ),
        );
  final canPrev = index > 0, canNext = index + 1 < total;
  return Builder(
    builder: (context) {
      final rtl = Directionality.of(context) == TextDirection.rtl;
      final touch = isTouchErgonomicsFor(context);
      final tightScale =
          MediaQuery.sizeOf(context).width < 360 && textScaleOf(context) >= 1.5;
      final btnDim = tightScale ? 26.0 : (touch ? 32.0 : 24.0);
      final rowGap = tightScale ? 0.0 : (touch ? 2.0 : 0.0);
      Widget navBtn(BistreUiIcon icon, L10nKey key, VoidCallback? onPressed) =>
          BistreIconButton(
            icon: icon,
            size: 12,
            dimension: btnDim,
            semanticsLabel: l10n.t(key),
            onPressed: onPressed,
          );
      return CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            if (rtl ? canNext : canPrev) onDelta(rtl ? 1 : -1);
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (rtl ? canPrev : canNext) onDelta(rtl ? -1 : 1);
          },
        },
        child: EaseDecoration(
          key: const ValueKey<String>('passage_branch_pager'),
          decoration: bistreBox(
            color: fill,
            borderColor: borderColor,
            radius: BistreRadius.chip,
          ),
          child: BistreSpacing.xy(2, 1).pad(
            bistreRow([
              navBtn(
                BistreUiIcon.chevronStart,
                L10nKey.chatBranchPrev,
                canPrev ? () => onDelta(-1) : null,
              ),
              counter.flexible,
              navBtn(
                BistreUiIcon.chevronEnd,
                L10nKey.chatBranchNext,
                canNext ? () => onDelta(1) : null,
              ),
              if (onToggleCompare != null) ...[
                BistreSpacing.sym(tightScale ? 1 : 2).pad(
                  ColoredBox(
                    color: hairline,
                    child: const SizedBox(width: 1, height: 14),
                  ),
                ),
                BistreIconButton(
                  icon: BistreUiIcon.branchTree,
                  size: 12,
                  dimension: btnDim,
                  active: comparing,
                  toggled: comparing,
                  color: comparing ? accentInk : theme.inkSecondary,
                  semanticsLabel: l10n.t(
                    comparing
                        ? L10nKey.chatBranchCompareClose
                        : L10nKey.chatBranchCompare,
                  ),
                  onPressed: onToggleCompare,
                ),
              ],
            ], spacing: rowGap),
          ),
        ),
      );
    },
  );
}

/// Anchors [BranchNavigatorPopover] to [buildPassageBranchPager]'s counter trigger.
Widget buildPassageBranchNavigatorPager({
  required FolioController controller,
  required PickerAnchorSlot slot,
  required BranchSlotInfo branch,
  required ValueChanged<int> onDelta,
  required ValueChanged<int> onSelectIndex,
  required bool comparing,
  required bool reduceMotionOverride,
  VoidCallback? onToggleCompare,
}) => anchoredPopoverTrigger(
  targetKey: slot.key,
  controller: slot.ctrl,
  link: slot.link,
  reduceMotionOverride: reduceMotionOverride,
  overlayBuilder: (ctx) => ListenableBuilder(
    listenable: controller.threadStore,
    builder: (_, _) {
      final nodes = controller.siblingNodesFor(branch.parentKey);
      final comparedIdx = controller.compareSiblingIndexFor(branch.parentKey);
      return BranchNavigatorPopover(
        link: slot.link,
        anchorContext: slot.key.currentContext ?? ctx,
        siblings: [
          for (var i = 0; i < nodes.length; i++)
            BranchSiblingSummary(
              id: nodes[i].id,
              index: i,
              total: nodes.length,
              role: nodes[i].role,
              modelId: nodes[i].usageMeta?.modelId ?? '',
              preview: nodes[i].content,
              createdAtMs: nodes[i].createdAtMs,
              descendantCount: controller.descendantCountFor(nodes[i].id),
              tokenCount:
                  (nodes[i].usageMeta?.inputTokens ?? 0) +
                  (nodes[i].usageMeta?.outputTokens ?? 0),
              wordCount: 0,
              isActive: i == branch.index,
              isCompared: i == comparedIdx,
            ),
        ],
        activeIndex: branch.index,
        reduceMotionOverride: reduceMotionOverride,
        onSelectBranch: onSelectIndex,
        onCompareWith: (idx) =>
            controller.setCompareBranchIndex(branch.parentKey, idx),
        onDismiss: slot.ctrl.hide,
      );
    },
  ),
  builder: (ctx, open) => buildPassageBranchPager(
    BistreTheme.of(ctx),
    BistreLocalizations.of(ctx),
    index: branch.index,
    total: branch.total,
    onDelta: onDelta,
    comparing: comparing,
    navigatorOpen: open,
    reduceMotionOverride: reduceMotionOverride,
    onOpenNavigator: slot.ctrl.toggle,
    onToggleCompare: onToggleCompare,
  ),
);
