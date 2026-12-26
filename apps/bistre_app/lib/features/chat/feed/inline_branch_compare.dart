import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import 'content_direction.dart';

/// Inline side-by-side DAG branch comparison card rendered directly inside the Living Folio.
/// Stacks cleanly on narrow (`< 620 dp`) or `200%` text-scale viewports.
class InlineBranchCompareCard extends StatelessWidget {
  const InlineBranchCompareCard({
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
  Widget build(BuildContext context) {
    final siblings = controller.siblingNodesFor(parentKey);
    if (siblings.length <= 1) return const SizedBox.shrink();

    final frame = projectBranchCompare(
      parentKey: parentKey,
      activeIndex: activeIndex,
      compareIndex: controller.compareSiblingIndexFor(parentKey),
      siblings: <BranchSiblingInput>[
        for (final node in siblings)
          BranchSiblingInput(
            id: node.id,
            role: node.role,
            modelId: node.usageMeta?.modelId ?? '',
            content: node.content,
            createdAtMs: node.createdAtMs,
            descendantCount: controller.descendantCountFor(node.id),
            inputTokens: node.usageMeta?.inputTokens ?? 0,
            outputTokens: node.usageMeta?.outputTokens ?? 0,
          ),
      ],
    );
    if (frame.siblings.length <= 1) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final safeActive = frame.activeIndex.clamp(0, siblings.length - 1);
    final safeCompare = frame.compareIndex.clamp(0, siblings.length - 1);
    final activeNode = siblings[safeActive];
    final compareNode = siblings[safeCompare];
    final activeSummary = frame.siblings[safeActive];
    final compareSummary = frame.siblings[safeCompare];

    return BistreSpacing.only(t: BistreSpacing.s8, b: BistreSpacing.s12).pad(
      bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.surface,
        border: theme.borderControl,
        child: bistreColumn([
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.reducedEffects
                  ? theme.bgSurface
                  : theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.38 : 0.46,
                    ),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(BistreRadius.r12 - 1),
              ),
              border: Border(bottom: BorderSide(color: theme.borderHairline)),
            ),
            child: BistreSpacing.steb(
              14,
              10,
              10,
              10,
            ).pad(_buildHeader(theme, l10n, frame)),
          ),
          BistreSpacing.steb(14, 12, 14, 14).pad(
            LayoutBuilder(
              builder: (ctx, constraints) {
                final sideBySide =
                    constraints.maxWidth >= BistreBreakpoints.splitDiffMin &&
                    textScaleOf(ctx) < 1.6;
                if (sideBySide) {
                  final divider = BistreSpacing.sym(16).pad(
                    SizedBox(
                      width: 1,
                      child: ColoredBox(color: theme.borderHairline),
                    ),
                  );
                  return bistreColumn([
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: BistreSpacing.only(b: BistreSpacing.s8).pad(
                              _BranchComparePaneHeader(
                                summary: activeSummary,
                                isActive: true,
                                inlineLayout: true,
                              ),
                            ),
                          ),
                          divider,
                          Expanded(
                            child: BistreSpacing.only(b: BistreSpacing.s8).pad(
                              _BranchComparePaneHeader(
                                summary: compareSummary,
                                isActive: false,
                                inlineLayout: true,
                                onSwitchHere: () => onSelectBranch(safeCompare),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: _BranchComparePaneBody(
                              controller: controller,
                              node: activeNode,
                            ),
                          ),
                          divider,
                          Expanded(
                            child: _BranchComparePaneBody(
                              controller: controller,
                              node: compareNode,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ]);
                }
                return bistreColumn([
                  _BranchComparePane(
                    controller: controller,
                    node: activeNode,
                    summary: activeSummary,
                    isActive: true,
                  ),
                  const FolioDivider(),
                  _BranchComparePane(
                    controller: controller,
                    node: compareNode,
                    summary: compareSummary,
                    isActive: false,
                    onSwitchHere: () => onSelectBranch(safeCompare),
                  ),
                ], spacing: BistreSpacing.s12);
              },
            ),
          ),
        ]),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    BranchCompareFrame frame,
  ) {
    final diffText = formatBranchCompareDiffSummary(
      l10n,
      added: frame.addedLines,
      removed: frame.removedLines,
    );
    return bistreRow(
      [
        bistreWrap(
          [
            bistreRow([
              const BistreIcon.accent(BistreUiIcon.branchTree, size: 14),
              InkText.label(
                l10n.t(L10nKey.chatBranchCompare),
                color: theme.accentBrass,
                isHeader: true,
              ),
            ], spacing: 6),
            for (final s in frame.siblings) _buildSiblingPill(theme, l10n, s),
            bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.full,
              border: theme.borderHairline,
              padding: BistreSpacing.xy(8, 2),
              child: InkText.caption(
                diffText,
                color: theme.inkSecondary,
                tabularFigures: true,
              ),
            ),
          ],
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s4,
          center: true,
        ).exp,
        bistreCloseButton(
          l10n.t(L10nKey.chatBranchCompareClose),
          onClose,
          size: 13,
          dimension: 28,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _buildSiblingPill(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    BranchSiblingSummary summary,
  ) {
    final label = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final selected = summary.isActive || summary.isCompared;
    final fill = summary.isActive
        ? BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.18 : 0.12),
            theme.bgElevated,
          )
        : summary.isCompared
        ? theme.bgSurface
        : null;
    final borderColor = summary.isActive
        ? theme.accentBrass
        : summary.isCompared
        ? theme.borderControl
        : theme.borderHairline;
    return BistreInteractive(
      semanticsLabel: label,
      selected: selected,
      onTap: summary.isActive
          ? null
          : () => controller.setCompareBranchIndex(parentKey, summary.index),
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : fill,
        radius: BistreRadius.full,
        border: borderColor,
        padding: BistreSpacing.xy(8, 3),
        child: InkText.caption(
          summary.isActive
              ? '$label · ${l10n.t(L10nKey.chatBranchCompareActive)}'
              : label,
          color: summary.isActive ? theme.accentBrass : theme.inkPrimary,
          fontWeight: selected ? FontWeight.w600 : null,
          tabularFigures: true,
        ),
      ),
    );
  }
}

class _BranchComparePaneHeader extends StatelessWidget {
  const _BranchComparePaneHeader({
    required this.summary,
    required this.isActive,
    this.inlineLayout = false,
    this.onSwitchHere,
  });

  final BranchSiblingSummary summary;
  final bool isActive;
  final bool inlineLayout;
  final VoidCallback? onSwitchHere;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final meta = l10n.joinMeta(<String>[
      if (summary.modelId.isNotEmpty) l10n.isolate(summary.modelId),
      l10n.t(L10nKey.chatBranchCompareTurns, {
        'count': summary.descendantCount,
      }),
    ]);
    final switchBtn = !isActive && onSwitchHere != null
        ? EngravedButton(
            label: l10n.t(L10nKey.chatBranchCompareSwitch),
            compact: true,
            primary: true,
            onPressed: onSwitchHere,
          )
        : null;

    if (inlineLayout) {
      final leading = isActive
          ? bistreRow(
              [
                bistreDot(theme.accentBrass, 6),
                if (meta.isNotEmpty)
                  InkText.caption(
                    meta,
                    color: theme.inkMuted,
                    singleLine: true,
                  ).exp,
              ],
              spacing: 6,
              max: true,
            )
          : Text.rich(
              TextSpan(
                children: <InlineSpan>[
                  TextSpan(
                    text: title,
                    style: BistreTypography.labelStrong(
                      theme.inkPrimary,
                      config: theme.typography,
                    ),
                  ),
                  if (meta.isNotEmpty)
                    TextSpan(
                      text: '  $meta',
                      style: BistreTypography.captionMeta(
                        theme.inkMuted,
                        config: theme.typography,
                      ),
                    ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            );
      return bistreRow(
        [leading.exp, ?switchBtn],
        spacing: 6,
        max: true,
      ).constrain(minHeight: 32);
    }

    return bistreWrap(
      [
        if (isActive)
          bistreWrap(
            [
              bistreDot(theme.accentBrass, 6),
              if (meta.isNotEmpty) InkText.caption(meta, color: theme.inkMuted),
            ],
            spacing: 6,
            runSpacing: 2,
            center: true,
          )
        else
          bistreWrap(
            [
              InkText.label(title, color: theme.inkPrimary),
              if (meta.isNotEmpty) InkText.caption(meta, color: theme.inkMuted),
            ],
            spacing: 8,
            runSpacing: 2,
            center: true,
          ),
        ?switchBtn,
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    ).constrain(minHeight: 32);
  }
}

class _BranchComparePaneBody extends StatelessWidget {
  const _BranchComparePaneBody({required this.controller, required this.node});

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

class _BranchComparePane extends StatelessWidget {
  const _BranchComparePane({
    required this.controller,
    required this.node,
    required this.summary,
    required this.isActive,
    this.onSwitchHere,
  });

  final FolioController controller;
  final EngineNode node;
  final BranchSiblingSummary summary;
  final bool isActive;
  final VoidCallback? onSwitchHere;

  @override
  Widget build(BuildContext context) => bistreColumn(
    [
      _BranchComparePaneHeader(
        summary: summary,
        isActive: isActive,
        onSwitchHere: onSwitchHere,
      ),
      _BranchComparePaneBody(controller: controller, node: node),
    ],
    spacing: BistreSpacing.s8,
    start: true,
  );
}
