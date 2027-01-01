import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../bridge/display_frame.dart' show DiffLineKind;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show folioBorderColor, iconScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import '../timeline/tool_diff_blocks.dart' show resolveDiffLinePalette;
import 'branch_junction_bar.dart' show buildBranchMetaTokens;

/// Full-width ordered line-diff view reusing [resolveDiffLinePalette], with
/// RTL-pinned `+`/`-` gutters and quiet hover/focus Copy affordance.
class BranchDiffHighlightView extends StatelessWidget {
  const BranchDiffHighlightView({
    super.key,
    required this.rows,
    required this.fallbackContent,
    this.reduceMotionOverride = false,
    this.onCopyCompare,
  });

  final List<BranchDiffRow> rows;
  final String fallbackContent;
  final bool reduceMotionOverride;
  final VoidCallback? onCopyCompare;

  Widget _buildRows(BuildContext context, BistreThemeData theme) {
    if (rows.isEmpty) {
      return BistreSpacing.xy(10, 8).pad(
        DirectionalBlock(
          text: fallbackContent,
          child: InkText(fallbackContent, color: theme.inkPrimary),
        ),
      );
    }
    final children = <Widget>[];
    var i = 0;
    while (i < rows.length) {
      final row = rows[i];
      if (row.text.trimLeft().startsWith('```')) {
        // Group fenced code block lines into a clean framed ivory/espresso code plate.
        final codeLines = <Widget>[];
        final openIdx = i;
        i++;
        while (i < rows.length && !rows[i].text.trimLeft().startsWith('```')) {
          codeLines.add(
            _buildDiffLineRow(
              context,
              theme,
              i,
              rows[i],
              isCode: true,
              isFence: false,
            ),
          );
          i++;
        }
        if (i < rows.length && rows[i].text.trimLeft().startsWith('```')) {
          i++;
        }
        if (codeLines.isNotEmpty) {
          children.add(
            Padding(
              key: ValueKey<String>('branch_diff_row_$openIdx'),
              padding: BistreSpacing.xy(10, 6),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.codeCardSurface,
                  borderRadius: BistreRadius.control,
                  border: Border.all(color: folioBorderColor(theme)),
                ),
                child: ClipRRect(
                  borderRadius: BistreRadius.control,
                  child: BistreSpacing.symV(6)
                      .pad(bistreColumn(codeLines, start: true)),
                ),
              ),
            ),
          );
        }
        continue;
      }
      children.add(
        _buildDiffLineRow(
          context,
          theme,
          i,
          row,
          isCode: false,
          isFence: false,
        ),
      );
      i++;
    }
    return bistreColumn(children, start: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    return BistreActionRow(
      builder: (ctx, hovered, focusWithin) {
        final content = _buildRows(ctx, theme);
        if (onCopyCompare == null) return content;
        final show =
            ViewportLayoutScope.isTouchViewportOf(ctx) ||
            hovered ||
            focusWithin;
        return Stack(
          children: [
            content,
            PositionedDirectional(
              top: 6,
              end: 6,
              child: RestAccessibleActions(
                visible: show,
                reduceMotionOverride: reduceMotionOverride,
                child: bistrePanel(
                  theme.bgElevated,
                  radius: BistreRadius.chip,
                  border: theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline,
                  child: BistreCopyIconButton(
                    key: const ValueKey<String>('branch_diff_copy'),
                    size: 12,
                    dimension: 26,
                    copiedColor: theme.statusOk,
                    semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                    copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                    onCopy: onCopyCompare!,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

Widget _buildDiffLineRow(
  BuildContext context,
  BistreThemeData theme,
  int index,
  BranchDiffRow row, {
  required bool isCode,
  required bool isFence,
}) {
  final (lineKind, sign, markerKey) = switch (row.kind) {
    BranchDiffRowKind.added => (
      DiffLineKind.added,
      '+',
      const ValueKey<String>('diff_marker_added'),
    ),
    BranchDiffRowKind.removed => (
      DiffLineKind.removed,
      '-',
      const ValueKey<String>('diff_marker_removed'),
    ),
    BranchDiffRowKind.unchanged => (DiffLineKind.context, ' ', null),
  };
  final palette = resolveDiffLinePalette(
    theme,
    lineKind,
    surface: theme.bgElevated,
  );
  final textDir = isCode
      ? TextDirection.ltr
      : (contentDirection(row.text) ?? Directionality.of(context));
  final Widget lineContent;
  if (row.text.trim().isEmpty) {
    lineContent = const SizedBox(height: 10);
  } else if (isCode) {
    final s = BistreTypography.codeBlock(
      isFence ? theme.inkMuted : palette.codeColor,
      config: theme.typography,
    );
    lineContent = Text(
      row.text,
      softWrap: true,
      textDirection: TextDirection.ltr,
      style: isFence ? s.copyWith(fontSize: (s.fontSize ?? 13) - 1) : s,
    );
  } else {
    final trimmedLeft = row.text.trimLeft();
    final headingMatch = _kDiffHeadingRe.firstMatch(trimmedLeft);
    final baseInk = row.kind == BranchDiffRowKind.unchanged
        ? theme.inkPrimary
        : palette.codeColor;
    final isRtl = textDir == TextDirection.rtl;
    final TextStyle style;
    final String displayText;
    if (headingMatch != null) {
      style =
          (headingMatch.group(1)!.length <= 2
                  ? BistreTypography.titleMedium(
                      baseInk,
                      config: theme.typography,
                      isRtl: isRtl,
                    )
                  : BistreTypography.labelStrong(
                      baseInk,
                      config: theme.typography,
                      isRtl: isRtl,
                    ))
              .copyWith(fontWeight: FontWeight.w700);
      displayText = headingMatch.group(2)!;
    } else {
      style = BistreTypography.bodyProse(
        baseInk,
        config: theme.typography,
        isRtl: isRtl,
      );
      final bullet = _kDiffBulletRe.firstMatch(trimmedLeft);
      displayText = bullet != null ? '\u2022 ${bullet.group(1)!}' : row.text;
    }
    lineContent = Text.rich(
      TextSpan(
        style: style,
        children: _parseInlineDiffMarkdownSpans(theme, displayText, style),
      ),
      softWrap: true,
      textDirection: textDir,
    );
  }
  final bg = row.kind == BranchDiffRowKind.unchanged
      ? (isCode ? (theme.codeBg ?? theme.bgSurface) : null)
      : palette.bg;
  return Directionality(
    textDirection: textDir,
    child: DecoratedBox(
      key: ValueKey<String>('branch_diff_row_$index'),
      decoration: BoxDecoration(
        color: bg,
        border: theme.reducedEffects && row.kind != BranchDiffRowKind.unchanged
            ? Border(bottom: BorderSide(color: theme.borderControl))
            : null,
      ),
      child: BistreSpacing.steb(8, isCode ? 2 : 3, 10, isCode ? 2 : 3).pad(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6,
          children: [
            SizedBox(
              width: 16 * iconScaleOf(context),
              child: Text(
                key: markerKey,
                sign,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style:
                    BistreTypography.codeBlock(
                      palette.signColor,
                      config: theme.typography,
                    ).copyWith(
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
            ),
            Expanded(child: lineContent),
          ],
        ),
      ),
    ),
  );
}

/// Flush hairline-ruled archival plate hosting one compared branch version.
class BranchPanePlate extends StatelessWidget {
  const BranchPanePlate({
    super.key,
    required this.summary,
    required this.isActive,
    required this.child,
    this.reduceMotionOverride = false,
    this.onCopy,
    this.onRestore,
  });

  final BranchSiblingSummary summary;
  final bool isActive, reduceMotionOverride;
  final VoidCallback? onCopy, onRestore;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final plateBg = hc
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.025,
            darkDepth: 0.22,
          );
    final rule = hc ? theme.borderControl : theme.borderHairline;
    final activeInk = hc ? theme.borderControl : theme.accentBrass;
    final title = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final hasActions = onCopy != null || (!isActive && onRestore != null);
    return BistreActionRow(
      builder: (ctx, hovered, focusWithin) {
        final show =
            ViewportLayoutScope.isTouchViewportOf(ctx) ||
            hovered ||
            focusWithin;
        return bistrePanel(
          plateBg,
          key: ValueKey<String>('branch_pane_plate_${summary.index}'),
          radius: BistreRadius.control,
          border: isActive
              ? (hc ? theme.borderControl : activeInk.withValues(alpha: 0.36))
              : rule,
          padding: BistreSpacing.steb(12, 8, 10, 10),
          child: bistreColumn(
            [
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: isActive ? activeInk : rule,
                      width: isActive ? 1.5 : 1,
                    ),
                  ),
                ),
                child: BistreSpacing.only(b: 6)
                    .pad(
                      Row(
                        spacing: 6,
                        children: [
                          if (isActive) bistreDot(activeInk, 5),
                          Expanded(
                            child: bistreWrap(
                              [
                                InkText(
                                  title,
                                  role: InkTextRole.sectionEyebrow,
                                  color: isActive
                                      ? activeInk
                                      : theme.inkPrimary,
                                  tabularFigures: true,
                                  singleLine: true,
                                ),
                                buildBranchMetaTokens(theme, l10n, summary),
                              ],
                              spacing: 6,
                              runSpacing: 2,
                              center: true,
                            ),
                          ),
                          if (hasActions)
                            RestAccessibleActions(
                              visible: show,
                              reduceMotionOverride: reduceMotionOverride,
                              child: bistreRow([
                                if (onCopy case final copy?)
                                  BistreCopyIconButton(
                                    key: ValueKey<String>(
                                      'branch_pane_copy_${summary.index}',
                                    ),
                                    size: 12,
                                    dimension: 26,
                                    copiedColor: theme.statusOk,
                                    semanticsLabel: l10n.t(
                                      L10nKey.chatActionCopy,
                                    ),
                                    copiedSemanticsLabel: l10n.t(
                                      L10nKey.chatActionCopied,
                                    ),
                                    onCopy: copy,
                                  ),
                                if (!isActive && onRestore != null)
                                  BistreIconButton(
                                    key: ValueKey<String>(
                                      'branch_pane_restore_${summary.index}',
                                    ),
                                    icon: BistreUiIcon.check,
                                    size: 12,
                                    dimension: 26,
                                    color: activeInk,
                                    semanticsLabel: l10n.t(
                                      L10nKey.chatBranchCompareSwitch,
                                    ),
                                    tooltip: l10n.t(
                                      L10nKey.chatBranchCompareSwitch,
                                    ),
                                    onPressed: onRestore,
                                  ),
                              ], spacing: 2),
                            ),
                        ],
                      ),
                    )
                    .constrain(minHeight: 26),
              ),
              child,
            ],
            spacing: BistreSpacing.s8,
            start: true,
          ),
        );
      },
    );
  }
}

Widget buildBranchComparePlate(
  FolioController controller,
  BranchSiblingSummary summary,
  EngineNode node, {
  required bool isActive,
  required bool reduceMotionOverride,
  required ValueChanged<EngineNode>? onCopyBranch,
  required ValueChanged<int>? onRestoreBranch,
  Widget Function(Widget body)? wrapBody,
}) {
  final body = Align(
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
  return BranchPanePlate(
    summary: summary,
    isActive: isActive,
    reduceMotionOverride: reduceMotionOverride,
    onCopy: onCopyBranch == null ? null : () => onCopyBranch(node),
    onRestore: onRestoreBranch == null
        ? null
        : () => onRestoreBranch(summary.index),
    child: wrapBody == null ? body : wrapBody(body),
  );
}

final RegExp _kDiffHeadingRe = RegExp(r'^(#{1,6})\s+(.*)$');
final RegExp _kDiffBulletRe = RegExp(r'^[-*]\s+(.*)$');
final RegExp _kInlineDiffTokenRe = RegExp(
  r'`([^`\n]+)`|\*\*([^*\n]+)\*\*|\*([^*\n]+)\*',
);

List<InlineSpan> _parseInlineDiffMarkdownSpans(
  BistreThemeData theme,
  String text,
  TextStyle baseStyle,
) {
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final m in _kInlineDiffTokenRe.allMatches(text)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, m.start)));
    }
    if (m.group(1) case final code?) {
      spans.add(
        TextSpan(
          text: code,
          style: BistreTypography.codeBlock(
            baseStyle.color ?? theme.inkPrimary,
            config: theme.typography,
          ).copyWith(fontSize: (baseStyle.fontSize ?? 14) * 0.9),
        ),
      );
    } else if (m.group(2) case final bold?) {
      spans.add(
        TextSpan(
          text: bold,
          style: baseStyle.copyWith(fontWeight: FontWeight.w700),
        ),
      );
    } else if (m.group(3) case final italic?) {
      spans.add(
        TextSpan(
          text: italic,
          style: baseStyle.copyWith(fontStyle: FontStyle.italic),
        ),
      );
    }
    cursor = m.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }
  return spans.isEmpty ? <InlineSpan>[TextSpan(text: text)] : spans;
}
