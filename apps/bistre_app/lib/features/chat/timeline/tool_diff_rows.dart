part of 'tool_timeline_view.dart';

Color _diffDivider(BistreThemeData t) =>
    t.reducedEffects ? t.borderControl : t.borderHairline;

Color _diffInk(BistreThemeData t, Color raw, Color bg, {double apca = 60.0}) =>
    Color(
      BistreContrast.ensureContrast(
        raw.toARGB32(),
        <int>[bg.toARGB32()],
        towardArgb: t.inkPrimary.toARGB32(),
        minRatio: t.reducedEffects ? 7.0 : 4.5,
        minApcaLc: t.reducedEffects ? 75.0 : apca,
      ),
    );

/// Borderless tabular `+N -M` diff stat readout shared by diff headers and file rails.
Widget buildDiffLineCountsBadge(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ({int added, int removed}) counts,
) => bistreRow([
  for (final (n, k, raw) in [
    (counts.added, L10nKey.toolDiffAdded, theme.statusOk),
    (counts.removed, L10nKey.toolDiffRemoved, theme.statusErr),
  ])
    if (n > 0)
      InkText.caption(
        l10n.t(k, {'count': n}),
        color: _diffInk(theme, raw, theme.bgSurface),
        fontWeight: FontWeight.w600,
        tabularFigures: true,
        singleLine: true,
      ),
], spacing: 6);

Widget _buildDiffCardHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool frameless,
  required bool split,
  required bool showSplitToggle,
  required VoidCallback onToggleSplit,
  String? filePath,
  ({int added, int removed})? counts,
  VoidCallback? onCopyDiff,
}) {
  final hasCounts = counts != null && (counts.added > 0 || counts.removed > 0);
  final pad = frameless
      ? BistreSpacing.steb(16, 6, 12, 6)
      : BistreSpacing.steb(10, 5, 8, 5);
  return DecoratedBox(
    key: const ValueKey('tool_diff_header'),
    decoration: BoxDecoration(
      color: frameless
          ? theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.42)
          : theme.bgSurface,
      border: Border(bottom: BorderSide(color: _diffDivider(theme))),
    ),
    child: pad.pad(
      bistreRow(
        [
          bistreRow([
            if (filePath != null && filePath.isNotEmpty) ...[
              BistreUiIcon.document.glyph(12, theme.inkMuted),
              InkText.caption(
                filePath,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w500,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).flexible,
            ],
            if (hasCounts)
              buildDiffLineCountsBadge(theme, l10n, counts).flexible,
          ], spacing: 8).exp,
          if (onCopyDiff != null)
            BistreCopyIconButton(
              key: const ValueKey<String>('tool_diff_copy_button'),
              dimension: 24,
              size: 12,
              color: theme.inkSecondary,
              copiedColor: theme.statusOk,
              semanticsLabel: l10n.t(L10nKey.chatActionCopy),
              copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
              onCopy: onCopyDiff,
            ),
          if (showSplitToggle)
            EngravedButton(
              key: const ValueKey('tool_diff_mode_toggle'),
              label: l10n.t(
                split ? L10nKey.toolDiffUnified : L10nKey.toolDiffSplit,
              ),
              compact: true,
              borderless: frameless,
              onPressed: onToggleSplit,
            ),
        ],
        spacing: 6,
        max: true,
      ),
    ),
  );
}

Widget _buildSplitDiffColumnHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n,
) {
  final pad = BistreSpacing.xy(10, 6), divider = _diffDivider(theme);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: theme.bgElevated,
      border: Border(bottom: BorderSide(color: divider)),
    ),
    child: bistreRow([
      pad.pad(InkText.caption(l10n.t(L10nKey.toolDiffOriginal))).exp,
      DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(start: BorderSide(color: divider)),
        ),
        child: pad.pad(InkText.caption(l10n.t(L10nKey.toolDiffModified))),
      ).exp,
    ], max: true),
  );
}

Widget _buildSplitDiffRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ProjectedSplitDiffRow row,
  double rowExtent, {
  required double gutterWidth,
  int? oldLine,
  int? newLine,
}) {
  final divider = _diffDivider(theme);
  final emptyFill = theme.reducedEffects
      ? theme.bgCanvas
      : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.03);
  final emptyGutter = resolveDiffLinePalette(
    theme,
    DiffLineKind.context,
  ).gutterBg;
  Widget cell(String? line, DiffLineKind kind, int? lineNumber) =>
      (line != null
              ? _buildDiffLineRow(
                  theme,
                  l10n,
                  line: line,
                  kind: kind,
                  lineNumber: lineNumber,
                  gutterWidth: gutterWidth,
                  rowExtent: rowExtent,
                )
              : ColoredBox(
                  color: emptyFill,
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: emptyGutter,
                        border: BorderDirectional(
                          end: BorderSide(color: divider),
                        ),
                      ),
                      child: SizedBox(width: gutterWidth, height: rowExtent),
                    ),
                  ),
                ))
          .exp;
  return SizedBox(
    height: rowExtent,
    child: bistreRow(
      [
        cell(row.left, row.leftKind, oldLine),
        SizedBox(width: 1, child: ColoredBox(color: divider)),
        cell(row.right, row.rightKind, newLine),
      ],
      max: true,
      crossAxisAlignment: CrossAxisAlignment.stretch,
    ),
  );
}

Widget _buildDiffLineGutter(
  BistreThemeData theme,
  DiffLinePalette pal,
  TextStyle codeStyle,
  int lineNumber,
  double gutterWidth,
) => SelectionContainer.disabled(
  child: DecoratedBox(
    key: const ValueKey<String>('tool_diff_line_gutter'),
    decoration: BoxDecoration(
      color: pal.gutterBg,
      border: BorderDirectional(end: BorderSide(color: pal.dividerColor)),
    ),
    child: SizedBox(
      width: gutterWidth,
      child: BistreSpacing.only(s: 6, e: 7).pad(
        Text(
          '$lineNumber',
          textAlign: TextAlign.end,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.clip,
          style: codeStyle.copyWith(
            color: _diffInk(
              theme,
              theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
              pal.gutterBg,
              apca: 50.0,
            ),
            fontSize: (codeStyle.fontSize ?? 13) - 1,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ).align(AlignmentDirectional.centerEnd),
      ),
    ),
  ),
);

Widget _buildDiffLineRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required String line,
  required DiffLineKind kind,
  int? lineNumber,
  double gutterWidth = 22.0,
  double? rowExtent,
  bool unwrapped = false,
  bool focusedHunk = false,
  bool reduceMotion = false,
  int? hunkIndex,
  VoidCallback? onCopyHunk,
}) {
  final pal = resolveDiffLinePalette(theme, kind, focusedHunk: focusedHunk);
  final codeStyle = BistreTypography.codeBlock(
    pal.codeColor,
    config: theme.typography,
  );
  final hasSign =
      (kind == DiffLineKind.added || kind == DiffLineKind.removed) &&
      line.isNotEmpty;
  final hunkStyle = kind == DiffLineKind.hunk
      ? codeStyle.copyWith(
          fontWeight: focusedHunk ? FontWeight.w600 : FontWeight.w500,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        )
      : codeStyle;
  final span = hasSign
      ? TextSpan(
          children: [
            TextSpan(
              text: line[0],
              style: codeStyle.copyWith(
                color: pal.signColor,
                fontWeight: FontWeight.w700,
              ),
            ),
            TextSpan(text: line.substring(1), style: codeStyle),
          ],
        )
      : TextSpan(text: line, style: hunkStyle);
  final textWidget = Text.rich(
    span,
    maxLines: unwrapped ? null : 1,
    overflow: unwrapped ? TextOverflow.visible : TextOverflow.ellipsis,
    softWrap: !unwrapped,
  ).align(AlignmentDirectional.centerStart);

  final startPad = lineNumber != null ? 8.0 : (pal.stripe != null ? 9.0 : 11.0);
  final codeCell = BistreSpacing.steb(startPad, 2, 10, 2).pad(textWidget);
  final rowChild = bistreRow(
    [
      if (lineNumber != null)
        _buildDiffLineGutter(theme, pal, codeStyle, lineNumber, gutterWidth),
      codeCell.exp,
      if (kind == DiffLineKind.hunk && onCopyHunk != null && hunkIndex != null)
        BistreSpacing.only(e: 6).pad(
          BistreCopyIconButton(
            key: ValueKey<String>('diff_copy_hunk_$hunkIndex'),
            size: 11,
            dimension: 20,
            color: pal.codeColor,
            copiedColor: theme.statusOk,
            semanticsLabel: l10n.t(L10nKey.chatActionCopy),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            onCopy: onCopyHunk,
          ),
        ),
    ],
    max: true,
    crossAxisAlignment: rowExtent != null
        ? CrossAxisAlignment.stretch
        : CrossAxisAlignment.center,
  );

  final startSide = pal.stripe != null
      ? BorderSide(color: pal.stripe!, width: pal.stripeWidth)
      : BorderSide.none;
  final hSide = BorderSide(color: pal.dividerColor);
  final decoration = BoxDecoration(
    color: pal.bg,
    border: kind == DiffLineKind.hunk
        ? BorderDirectional(top: hSide, bottom: hSide, start: startSide)
        : (pal.stripe != null ? BorderDirectional(start: startSide) : null),
  );
  final decorated = (kind == DiffLineKind.hunk && !reduceMotion)
      ? EaseDecoration(decoration: decoration, child: rowChild)
      : DecoratedBox(decoration: decoration, child: rowChild);
  return rowExtent != null
      ? SizedBox(height: rowExtent, child: decorated)
      : decorated;
}
