import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import 'content_direction.dart';

/// Formats a branch summary's model, 24-hour clock timestamp, and descendant turn count.
String formatBranchMeta(
  BistreLocalizationController l10n,
  BranchSiblingSummary summary, {
  bool includeModel = true,
}) {
  final timeLabel = summary.createdAtMs > 0
      ? l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(summary.createdAtMs),
        )
      : '';
  return l10n.joinMeta(<String>[
    if (includeModel && summary.modelId.isNotEmpty)
      l10n.isolate(summary.modelId),
    if (timeLabel.isNotEmpty) l10n.isolate(timeLabel),
    l10n.t(L10nKey.chatBranchCompareTurns, {'count': summary.descendantCount}),
  ]);
}

/// Resolves WCAG AA/AAA addition/deletion wash, stripe, sign ink, and readable body ink
/// across Warm Sepia, Deep Sepia, Warm Dark, Pure Black OLED, and High Contrast.
({Color? bg, Color? stripe, Color signInk, Color textInk, String sign})
readableDiffColors(
  BistreThemeData theme,
  BranchDiffRowKind kind, {
  required bool isCode,
}) {
  final hc = theme.reducedEffects;
  final minSignRatio = hc ? 7.0 : 4.5;
  final washAlpha = hc
      ? (theme.isDark ? 0.22 : 0.14)
      : (theme.isDark ? 0.16 : 0.10);
  if (kind == BranchDiffRowKind.added) {
    final bg = BistreHsv.blendOver(
      theme.statusOk.withValues(alpha: washAlpha),
      theme.bgCanvas,
    );
    final signInk = BistreAccentOption.readableInk(
      theme.statusOk,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: minSignRatio,
    );
    final textInk = BistreAccentOption.readableInk(
      theme.inkPrimary,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: 7.0,
    );
    return (
      bg: bg,
      stripe: signInk,
      signInk: signInk,
      textInk: textInk,
      sign: '+',
    );
  }
  if (kind == BranchDiffRowKind.removed) {
    final bg = BistreHsv.blendOver(
      theme.statusErr.withValues(alpha: washAlpha),
      theme.bgCanvas,
    );
    final signInk = BistreAccentOption.readableInk(
      theme.statusErr,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: minSignRatio,
    );
    final textInk = BistreAccentOption.readableInk(
      theme.inkPrimary,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: 7.0,
    );
    return (
      bg: bg,
      stripe: signInk,
      signInk: signInk,
      textInk: textInk,
      sign: '-',
    );
  }
  return (
    bg: isCode ? (theme.codeBg ?? theme.bgSurface) : null,
    stripe: isCode ? (hc ? theme.borderControl : theme.borderHairline) : null,
    signInk: theme.inkMuted,
    textInk: theme.inkPrimary,
    sign: ' ',
  );
}

/// Flush hairline-ruled archival plate hosting one compared branch version.
class BranchPanePlate extends StatefulWidget {
  const BranchPanePlate({
    super.key,
    required this.summary,
    required this.isActive,
    required this.child,
    this.inlineHeader = false,
    this.reduceMotionOverride = false,
    this.onCopy,
    this.onRestore,
  });

  final BranchSiblingSummary summary;
  final bool isActive, inlineHeader, reduceMotionOverride;
  final VoidCallback? onCopy, onRestore;
  final Widget child;

  @override
  State<BranchPanePlate> createState() => _BranchPanePlateState();
}

class _BranchPanePlateState extends State<BranchPanePlate> {
  bool _hovered = false;
  bool _focusWithin = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hc = theme.reducedEffects;
    final plateBg = hc
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.025,
            darkDepth: 0.22,
          );
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final showActions = phone || _hovered || _focusWithin;

    return MouseRegion(
      opaque: false,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Stack(
        children: [
          DecoratedBox(
            key: ValueKey<String>('branch_pane_plate_${widget.summary.index}'),
            decoration: BoxDecoration(
              color: plateBg,
              border: Border(
                top: BorderSide(color: ruleColor),
                bottom: BorderSide(color: ruleColor),
              ),
            ),
            child: BistreSpacing.steb(12, 8, 10, 10).pad(
              bistreColumn(
                [
                  BranchPaneHeader(
                    summary: widget.summary,
                    isActive: widget.isActive,
                    inlineLayout: widget.inlineHeader,
                    showActions: showActions,
                    reduceMotionOverride: widget.reduceMotionOverride,
                    onFocusWithinChanged: (v) {
                      if (_focusWithin != v) setState(() => _focusWithin = v);
                    },
                    onCopy: widget.onCopy,
                    onRestore: widget.isActive ? null : widget.onRestore,
                  ),
                  widget.child,
                ],
                spacing: BistreSpacing.s8,
                start: true,
              ),
            ),
          ),
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: widget.isActive ? 2 : 1,
            child: ColoredBox(
              key: ValueKey<String>('branch_pane_rail_${widget.summary.index}'),
              color: widget.isActive ? railColor : ruleColor,
            ),
          ),
        ],
      ),
    );
  }
}

/// Editorial metadata header (`InkTextRole.sectionEyebrow`) with quiet hover/focus
/// Copy and Restore actions above a compared branch pane.
class BranchPaneHeader extends StatelessWidget {
  const BranchPaneHeader({
    super.key,
    required this.summary,
    required this.isActive,
    this.inlineLayout = false,
    this.showActions = true,
    this.reduceMotionOverride = false,
    this.onFocusWithinChanged,
    this.onCopy,
    this.onRestore,
  });

  final BranchSiblingSummary summary;
  final bool isActive, inlineLayout, showActions, reduceMotionOverride;
  final ValueChanged<bool>? onFocusWithinChanged;
  final VoidCallback? onCopy, onRestore;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final title = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final meta = formatBranchMeta(l10n, summary);
    final activeInk = hc ? theme.borderControl : theme.accentBrass;
    final borderColor = hc ? theme.borderControl : theme.borderHairline;

    final label = inlineLayout
        ? bistreRow(
            [
              if (isActive) bistreDot(activeInk, 5),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    InkText(
                      title,
                      role: InkTextRole.sectionEyebrow,
                      color: isActive ? activeInk : theme.inkPrimary,
                      tabularFigures: true,
                      singleLine: true,
                    ),
                    if (meta.isNotEmpty)
                      InkText(
                        meta,
                        role: InkTextRole.sectionEyebrow,
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                  ],
                ),
              ),
            ],
            spacing: 6,
            max: true,
          )
        : bistreWrap(
            [
              if (isActive) bistreDot(activeInk, 5),
              InkText(
                title,
                role: InkTextRole.sectionEyebrow,
                color: isActive ? activeInk : theme.inkPrimary,
                tabularFigures: true,
              ),
              if (meta.isNotEmpty)
                InkText(
                  meta,
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkMuted,
                  tabularFigures: true,
                ),
            ],
            spacing: 6,
            runSpacing: 2,
            center: true,
          );

    final hasActions = onCopy != null || onRestore != null;
    final actions = hasActions
        ? RestAccessibleActions(
            visible: showActions,
            reduceMotionOverride: reduceMotionOverride,
            onFocusWithinChanged: onFocusWithinChanged,
            child: BistreSpacing.only(s: 6).pad(
              bistreRow([
                if (onCopy != null)
                  BistreCopyIconButton(
                    key: ValueKey<String>('branch_pane_copy_${summary.index}'),
                    size: 12,
                    dimension: 26,
                    copiedColor: theme.statusOk,
                    semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                    copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                    onCopy: onCopy!,
                  ),
                if (onRestore != null)
                  BistreIconButton(
                    key: ValueKey<String>(
                      'branch_pane_restore_${summary.index}',
                    ),
                    icon: BistreUiIcon.check,
                    size: 12,
                    dimension: 26,
                    color: activeInk,
                    semanticsLabel: l10n.t(L10nKey.chatBranchCompareSwitch),
                    tooltip: l10n.t(L10nKey.chatBranchCompareSwitch),
                    onPressed: onRestore,
                  ),
              ], spacing: 2),
            ),
          )
        : null;

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: isActive ? activeInk : borderColor,
            width: isActive ? 1.5 : 1,
          ),
        ),
      ),
      child: BistreSpacing.only(b: 6)
          .pad(
            Row(
              children: [
                Expanded(child: label),
                ?actions,
              ],
            ),
          )
          .constrain(minHeight: 26),
    );
  }
}

/// Renders one branch body via [MarkdownFolioView] with per-content bidi direction.
class BranchPaneBody extends StatelessWidget {
  const BranchPaneBody({
    super.key,
    required this.controller,
    required this.node,
  });

  final FolioController controller;
  final EngineNode node;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.topStart,
    child: OwnDirection(
      text: node.content,
      child: MarkdownFolioView(
        markdown: node.content,
        onCopyCode: controller.copyCode,
        onOpenLink: controller.openLink,
        renderMath: controller.uiPrefs.renderMathFormulas,
        foldCodeBlocks: controller.uiPrefs.autoCollapseCodeBlocks,
      ),
    ),
  );
}
