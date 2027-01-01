import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_segmented_control.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Compact full-bleed header for [BranchCompareCanvas] with searchable vertical
/// Branch A/B pickers, GPU-rotated swap control, 3-mode view switcher, diff badge,
/// promote action, and close button.
class BranchCompareHeader extends StatelessWidget {
  const BranchCompareHeader({
    super.key,
    required this.frame,
    required this.activeIndex,
    required this.safeBase,
    required this.safeCompare,
    required this.viewMode,
    required this.promoteTarget,
    required this.compact,
    required this.reduceMotionOverride,
    required this.swapAnimation,
    required this.swapTurns,
    required this.isSwapTransition,
    required this.onSelectBase,
    required this.onSelectCompare,
    required this.onSwap,
    required this.onSelectMode,
    required this.onPromote,
    required this.onClose,
  });

  final BranchCompareFrame frame;
  final int activeIndex, safeBase, safeCompare, swapTurns;
  final int? promoteTarget;
  final BranchCompareViewMode viewMode;
  final bool compact, reduceMotionOverride, isSwapTransition;
  final Animation<double> swapAnimation;
  final ValueChanged<int> onSelectBase, onSelectCompare, onPromote;
  final ValueChanged<BranchCompareViewMode> onSelectMode;
  final VoidCallback onSwap, onClose;

  List<BistreDropdownOption<int>> _buildBranchOptions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => <BistreDropdownOption<int>>[
    for (final s in frame.siblings) _optionForSibling(theme, l10n, s),
  ];

  BistreDropdownOption<int> _optionForSibling(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    BranchSiblingSummary s,
  ) {
    final branchLabel = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': s.index + 1,
    });
    final timeLabel = s.createdAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(s.createdAtMs),
          )
        : '';
    final turnsLabel = l10n.t(L10nKey.chatBranchCompareTurns, {
      'count': s.descendantCount,
    });
    final primaryLabel = l10n.joinMeta(<String>[
      branchLabel,
      if (s.modelId.isNotEmpty) l10n.isolate(s.modelId),
      if (timeLabel.isNotEmpty) l10n.isolate(timeLabel),
      turnsLabel,
    ]);
    return BistreDropdownOption<int>(
      value: s.index,
      label: primaryLabel,
      leading: s.index == activeIndex ? bistreDot(theme.accentBrass, 6) : null,
      searchTerms: <String>[
        branchLabel,
        s.modelId,
        s.preview,
        if (timeLabel.isNotEmpty) timeLabel,
        turnsLabel,
      ],
    );
  }

  Widget _buildPickerBar(
    BuildContext context,
    BistreLocalizationController l10n,
    List<BistreDropdownOption<int>> options,
  ) {
    final searchHint = l10n.t(L10nKey.chatBranchCompareSearchPlaceholder);
    final pickerA = BistreDropdown<int>(
      key: const ValueKey<String>('branch_compare_picker_a'),
      options: options,
      selected: safeBase,
      onSelected: onSelectBase,
      semanticsLabel: l10n.t(L10nKey.chatBranchComparePickerA),
      searchable: true,
      searchPlaceholder: searchHint,
      searchFieldKey: const ValueKey<String>('branch_compare_search_a'),
      minMenuWidth: 260,
      alignStart: true,
      expand: true,
      active: safeBase == activeIndex,
      reduceMotionOverride: reduceMotionOverride,
    );
    final swapBtn = BistreIconButton(
      key: const ValueKey<String>('branch_compare_swap'),
      semanticsLabel: l10n.t(L10nKey.chatBranchCompareSwap),
      tooltip: l10n.t(L10nKey.chatBranchCompareSwap),
      size: 14,
      dimension: 30,
      onPressed: onSwap,
      iconBuilder: (color) => AnimatedBuilder(
        animation: swapAnimation,
        builder: (_, child) {
          final angle = isSwapTransition
              ? ((swapTurns - 1) + swapAnimation.value) * math.pi
              : swapTurns * math.pi;
          return Transform.rotate(angle: angle, child: child);
        },
        child: CustomPaint(
          size: Size.square(14 * iconScaleOf(context)),
          painter: _SwapArrowsPainter(color),
        ),
      ),
    );
    final pickerB = BistreDropdown<int>(
      key: const ValueKey<String>('branch_compare_picker_b'),
      options: options,
      selected: safeCompare,
      onSelected: onSelectCompare,
      semanticsLabel: l10n.t(L10nKey.chatBranchComparePickerB),
      searchable: true,
      searchPlaceholder: searchHint,
      searchFieldKey: const ValueKey<String>('branch_compare_search_b'),
      minMenuWidth: 260,
      alignStart: true,
      expand: true,
      active: safeCompare == activeIndex,
      reduceMotionOverride: reduceMotionOverride,
    );
    final closeBtn = bistreCloseButton(
      l10n.t(L10nKey.chatBranchCompareClose),
      onClose,
      size: 13,
      dimension: 30,
    );
    return compact
        ? bistreColumn([
            bistreRow([pickerA.exp, closeBtn], spacing: 6, max: true),
            bistreRow([pickerB.exp, swapBtn], spacing: 6, max: true),
          ], spacing: 6)
        : bistreRow(
            [
              bistreRow(
                [pickerA.exp, swapBtn, pickerB.exp],
                spacing: 6,
                max: true,
              ).exp,
              closeBtn,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final options = _buildBranchOptions(theme, l10n);
    final pickerRow = _buildPickerBar(context, l10n, options);
    final switcher = BistreSegmentedControl<BranchCompareViewMode>(
      key: const ValueKey<String>('branch_compare_mode_switcher'),
      semanticsLabel: l10n.t(L10nKey.chatBranchCompareModeLabel),
      expand: compact,
      selected: viewMode,
      onSelected: onSelectMode,
      options: <BistreSegmentedOption<BranchCompareViewMode>>[
        BistreSegmentedOption(
          value: BranchCompareViewMode.diffHighlight,
          label: l10n.t(L10nKey.chatBranchCompareModeDiff),
        ),
        BistreSegmentedOption(
          value: BranchCompareViewMode.sideBySide,
          label: l10n.t(L10nKey.chatBranchCompareModeSplit),
        ),
        BistreSegmentedOption(
          value: BranchCompareViewMode.stacked,
          label: l10n.t(L10nKey.chatBranchCompareModeStacked),
        ),
      ],
    );
    final closeBtn = bistreCloseButton(
      l10n.t(L10nKey.chatBranchCompareClose),
      onClose,
      size: 13,
      dimension: 30,
    );
    final headerBg = folioRecessedFill(theme, host: theme.bgElevated);
    final minDiffRatio = theme.reducedEffects ? 7.0 : 4.5;
    final addedInk = frame.addedLines > 0
        ? BistreAccentOption.readableInk(
            theme.statusOk,
            <Color>[theme.bgElevated, headerBg],
            theme.inkPrimary,
            minRatio: minDiffRatio,
          )
        : theme.inkMuted;
    final removedInk = frame.removedLines > 0
        ? BistreAccentOption.readableInk(
            theme.statusErr,
            <Color>[theme.bgElevated, headerBg],
            theme.inkPrimary,
            minRatio: minDiffRatio,
          )
        : theme.inkMuted;
    final diffSummary = formatBranchCompareDiffSummary(
      l10n,
      added: frame.addedLines,
      removed: frame.removedLines,
    );
    final diffBadge = Semantics(
      label: diffSummary,
      child: KeyedSubtree(
        key: const ValueKey<String>('branch_compare_diff_badge'),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.full,
            border: folioBorderColor(theme),
            padding: BistreSpacing.xy(9, 3),
            child: bistreRow([
              InkText.caption(
                '+${frame.addedLines}',
                color: addedInk,
                fontWeight: FontWeight.w600,
                tabularFigures: true,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ),
              InkText.caption('/', color: theme.inkMuted, singleLine: true),
              InkText.caption(
                '-${frame.removedLines}',
                color: removedInk,
                fontWeight: FontWeight.w600,
                tabularFigures: true,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ),
            ], spacing: 4),
          ),
        ),
      ),
    );
    final switchBtn = promoteTarget != null
        ? EngravedButton(
            label: l10n.t(L10nKey.chatBranchCompareSwitch),
            icon: BistreUiIcon.check,
            compact: true,
            primary: true,
            onPressed: () => onPromote(promoteTarget!),
          )
        : null;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: headerBg,
        border: Border(bottom: BorderSide(color: folioBorderColor(theme))),
      ),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final singleRow =
              !compact &&
              constraints.maxWidth >= 680 &&
              textScaleOf(ctx) < 1.25;
          if (singleRow) {
            final compactOpts = <BistreDropdownOption<int>>[
              for (final s in frame.siblings)
                BistreDropdownOption<int>(
                  value: s.index,
                  label: l10n.t(L10nKey.chatBranchCompareSibling, {
                    'index': s.index + 1,
                  }),
                  leading: s.index == activeIndex
                      ? bistreDot(theme.accentBrass, 6)
                      : null,
                  searchTerms: <String>[
                    l10n.t(L10nKey.chatBranchCompareSibling, {
                      'index': s.index + 1,
                    }),
                    s.modelId,
                    s.preview,
                  ],
                ),
            ];
            final searchHint = l10n.t(
              L10nKey.chatBranchCompareSearchPlaceholder,
            );
            final pickerA = SizedBox(
              width: 112,
              child: BistreDropdown<int>(
                key: const ValueKey<String>('branch_compare_picker_a'),
                options: compactOpts,
                selected: safeBase,
                onSelected: onSelectBase,
                semanticsLabel: l10n.t(L10nKey.chatBranchComparePickerA),
                searchable: true,
                searchPlaceholder: searchHint,
                searchFieldKey: const ValueKey<String>(
                  'branch_compare_search_a',
                ),
                minMenuWidth: 220,
                alignStart: true,
                expand: true,
                active: safeBase == activeIndex,
                reduceMotionOverride: reduceMotionOverride,
              ),
            );
            final swapBtn = BistreIconButton(
              key: const ValueKey<String>('branch_compare_swap'),
              semanticsLabel: l10n.t(L10nKey.chatBranchCompareSwap),
              tooltip: l10n.t(L10nKey.chatBranchCompareSwap),
              size: 13,
              dimension: 28,
              onPressed: onSwap,
              iconBuilder: (color) => AnimatedBuilder(
                animation: swapAnimation,
                builder: (_, child) {
                  final angle = isSwapTransition
                      ? ((swapTurns - 1) + swapAnimation.value) * math.pi
                      : swapTurns * math.pi;
                  return Transform.rotate(angle: angle, child: child);
                },
                child: CustomPaint(
                  size: Size.square(13 * iconScaleOf(ctx)),
                  painter: _SwapArrowsPainter(color),
                ),
              ),
            );
            final pickerB = SizedBox(
              width: 112,
              child: BistreDropdown<int>(
                key: const ValueKey<String>('branch_compare_picker_b'),
                options: compactOpts,
                selected: safeCompare,
                onSelected: onSelectCompare,
                semanticsLabel: l10n.t(L10nKey.chatBranchComparePickerB),
                searchable: true,
                searchPlaceholder: searchHint,
                searchFieldKey: const ValueKey<String>(
                  'branch_compare_search_b',
                ),
                minMenuWidth: 220,
                alignStart: true,
                expand: true,
                active: safeCompare == activeIndex,
                reduceMotionOverride: reduceMotionOverride,
              ),
            );
            return BistreSpacing.xy(12, 9).pad(
              bistreWrap(
                [
                  bistreRow([pickerA, swapBtn, pickerB], spacing: 4),
                  switcher,
                  bistreRow([diffBadge, ?switchBtn, closeBtn], spacing: 6),
                ],
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            );
          }
          final controlsRow = compact
              ? bistreColumn([
                  switcher,
                  SizedBox(
                    width: double.infinity,
                    child: bistreWrap(
                      [diffBadge, ?switchBtn],
                      spacing: BistreSpacing.s8,
                      runSpacing: BistreSpacing.s4,
                      alignment: WrapAlignment.spaceBetween,
                      center: true,
                    ),
                  ),
                ], spacing: BistreSpacing.s8)
              : SizedBox(
                  width: double.infinity,
                  child: bistreWrap(
                    [
                      switcher,
                      bistreWrap(
                        [diffBadge, ?switchBtn],
                        spacing: BistreSpacing.s8,
                        runSpacing: BistreSpacing.s4,
                        center: true,
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    runSpacing: BistreSpacing.s8,
                    alignment: WrapAlignment.spaceBetween,
                    center: true,
                  ),
                );
          return BistreSpacing.xy(BistreSpacing.s12, BistreSpacing.s12).pad(
            bistreColumn([pickerRow, controlsRow], spacing: BistreSpacing.s8),
          );
        },
      ),
    );
  }
}

class _SwapArrowsPainter extends CustomPainter {
  const _SwapArrowsPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    final strokeW = (size.shortestSide * 1.75 / 24.0).clamp(1.2, 2.2);
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    final topY = h * 0.32;
    final botY = h * 0.68;
    final tip = w * 0.20;
    final topHead = Path()
      ..moveTo(w * 0.84 - tip, topY - tip)
      ..lineTo(w * 0.84, topY)
      ..lineTo(w * 0.84 - tip, topY + tip);
    final botHead = Path()
      ..moveTo(w * 0.16 + tip, botY - tip)
      ..lineTo(w * 0.16, botY)
      ..lineTo(w * 0.16 + tip, botY + tip);
    canvas
      ..drawLine(Offset(w * 0.16, topY), Offset(w * 0.84, topY), paint)
      ..drawPath(topHead, paint)
      ..drawLine(Offset(w * 0.84, botY), Offset(w * 0.16, botY), paint)
      ..drawPath(botHead, paint);
  }

  @override
  bool shouldRepaint(_SwapArrowsPainter old) => old.color != color;
}
