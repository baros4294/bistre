import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart'
    show ProjectedDiffLine, ProjectedSplitDiffRow;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

final RegExp _kHunkLineRe = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');

const int _kFoldMinContextRun = 7;
const int _kFoldContextEdge = 2;

/// One displayable block inside a unified or split diff viewport.
sealed class DiffDisplayBlock {
  const DiffDisplayBlock();
}

/// A single visible unified diff line (hunk header, context, addition, or removal).
final class DiffUnifiedLineBlock extends DiffDisplayBlock {
  const DiffUnifiedLineBlock({
    required this.line,
    required this.lineNumber,
    this.hunkIndex,
  });

  final ProjectedDiffLine line;
  final int? lineNumber;
  final int? hunkIndex;
}

/// A single visible side-by-side diff row with old/new line numbers.
final class DiffSplitRowBlock extends DiffDisplayBlock {
  const DiffSplitRowBlock({
    required this.row,
    required this.oldLine,
    required this.newLine,
    this.hunkIndex,
  });

  final ProjectedSplitDiffRow row;
  final int? oldLine;
  final int? newLine;
  final int? hunkIndex;
}

/// A collapsible run of unchanged context lines revealed via [DisclosureReveal].
final class DiffContextFoldBlock extends DiffDisplayBlock {
  const DiffContextFoldBlock({
    required this.id,
    this.unifiedLines = const <DiffUnifiedLineBlock>[],
    this.splitRows = const <DiffSplitRowBlock>[],
  });

  final String id;
  final List<DiffUnifiedLineBlock> unifiedLines;
  final List<DiffSplitRowBlock> splitRows;

  int get lineCount =>
      unifiedLines.isNotEmpty ? unifiedLines.length : splitRows.length;
}

/// Projected blocks and hunk index map for keyboard hunk navigation.
class DiffBlocksPlan {
  const DiffBlocksPlan({required this.blocks, required this.hunkBlockIndices});

  final List<DiffDisplayBlock> blocks;
  final List<int> hunkBlockIndices;

  int get hunkCount => hunkBlockIndices.length;
}

/// Computes unified line numbers and optionally folds long unchanged context runs.
DiffBlocksPlan buildUnifiedDiffBlocks(
  List<ProjectedDiffLine> lines, {
  required bool enableContextFolds,
}) {
  final numbered = <DiffUnifiedLineBlock>[];
  var oldLine = 1, newLine = 1, hunkIdx = 0;
  for (final l in lines) {
    if (l.kind == 'hunk') {
      final m = _kHunkLineRe.firstMatch(l.text);
      if (m != null) {
        oldLine = int.tryParse(m.group(1)!) ?? oldLine;
        newLine = int.tryParse(m.group(2)!) ?? newLine;
      }
      numbered.add(
        DiffUnifiedLineBlock(line: l, lineNumber: null, hunkIndex: hunkIdx++),
      );
    } else if (l.kind == 'removed') {
      numbered.add(DiffUnifiedLineBlock(line: l, lineNumber: oldLine++));
    } else if (l.kind == 'added') {
      numbered.add(DiffUnifiedLineBlock(line: l, lineNumber: newLine++));
    } else if (l.kind == 'context') {
      numbered.add(DiffUnifiedLineBlock(line: l, lineNumber: newLine++));
      oldLine++;
    } else {
      numbered.add(DiffUnifiedLineBlock(line: l, lineNumber: null));
    }
  }
  return _foldUnifiedRuns(numbered, enableContextFolds: enableContextFolds);
}

DiffBlocksPlan _foldUnifiedRuns(
  List<DiffUnifiedLineBlock> items, {
  required bool enableContextFolds,
}) {
  final blocks = <DiffDisplayBlock>[];
  final hunkIndices = <int>[];
  var i = 0, foldSeq = 0;
  while (i < items.length) {
    final item = items[i];
    if (enableContextFolds && item.line.kind == 'context') {
      var j = i;
      while (j < items.length && items[j].line.kind == 'context') {
        j++;
      }
      final runLen = j - i;
      if (runLen >= _kFoldMinContextRun) {
        blocks.addAll(items.sublist(i, i + _kFoldContextEdge));
        blocks.add(
          DiffContextFoldBlock(
            id: 'u-fold-${foldSeq++}',
            unifiedLines: items.sublist(
              i + _kFoldContextEdge,
              j - _kFoldContextEdge,
            ),
          ),
        );
        blocks.addAll(items.sublist(j - _kFoldContextEdge, j));
        i = j;
        continue;
      }
    }
    if (item.hunkIndex != null) hunkIndices.add(blocks.length);
    blocks.add(item);
    i++;
  }
  return DiffBlocksPlan(blocks: blocks, hunkBlockIndices: hunkIndices);
}

/// Computes split old/new line numbers and optionally folds long unchanged context runs.
DiffBlocksPlan buildSplitDiffBlocks(
  List<ProjectedSplitDiffRow> rows, {
  required bool enableContextFolds,
}) {
  final numbered = <DiffSplitRowBlock>[];
  var oldLine = 1, newLine = 1, hunkIdx = 0;
  for (final r in rows) {
    if (r.isHeader) {
      if (r.leftKind == 'hunk') {
        final m = _kHunkLineRe.firstMatch(r.left ?? '');
        if (m != null) {
          oldLine = int.tryParse(m.group(1)!) ?? oldLine;
          newLine = int.tryParse(m.group(2)!) ?? newLine;
        }
        numbered.add(
          DiffSplitRowBlock(
            row: r,
            oldLine: null,
            newLine: null,
            hunkIndex: hunkIdx++,
          ),
        );
      } else {
        numbered.add(DiffSplitRowBlock(row: r, oldLine: null, newLine: null));
      }
      continue;
    }
    final o = r.left != null ? oldLine++ : null;
    final n = r.right != null ? newLine++ : null;
    numbered.add(DiffSplitRowBlock(row: r, oldLine: o, newLine: n));
  }
  return _foldSplitRuns(numbered, enableContextFolds: enableContextFolds);
}

bool _isSplitContextRow(DiffSplitRowBlock b) =>
    !b.row.isHeader &&
    b.row.leftKind == 'context' &&
    b.row.rightKind == 'context';

DiffBlocksPlan _foldSplitRuns(
  List<DiffSplitRowBlock> items, {
  required bool enableContextFolds,
}) {
  final blocks = <DiffDisplayBlock>[];
  final hunkIndices = <int>[];
  var i = 0, foldSeq = 0;
  while (i < items.length) {
    final item = items[i];
    if (enableContextFolds && _isSplitContextRow(item)) {
      var j = i;
      while (j < items.length && _isSplitContextRow(items[j])) {
        j++;
      }
      final runLen = j - i;
      if (runLen >= _kFoldMinContextRun) {
        blocks.addAll(items.sublist(i, i + _kFoldContextEdge));
        blocks.add(
          DiffContextFoldBlock(
            id: 's-fold-${foldSeq++}',
            splitRows: items.sublist(
              i + _kFoldContextEdge,
              j - _kFoldContextEdge,
            ),
          ),
        );
        blocks.addAll(items.sublist(j - _kFoldContextEdge, j));
        i = j;
        continue;
      }
    }
    if (item.hunkIndex != null) hunkIndices.add(blocks.length);
    blocks.add(item);
    i++;
  }
  return DiffBlocksPlan(blocks: blocks, hunkBlockIndices: hunkIndices);
}

/// Interactive hairline context-fold bar with critically damped [DisclosureReveal].
class DiffContextFoldSection extends StatelessWidget {
  const DiffContextFoldSection({
    super.key,
    required this.foldId,
    required this.lineCount,
    required this.expanded,
    required this.onToggle,
    required this.bodyBuilder,
    this.reduceMotionOverride = false,
  });

  final String foldId;
  final int lineCount;
  final bool expanded, reduceMotionOverride;
  final VoidCallback onToggle;
  final WidgetBuilder bodyBuilder;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final divider = t.reducedEffects ? t.borderControl : t.borderHairline;
    final label = expanded
        ? l.t(L10nKey.chatCollapse)
        : l.t(L10nKey.chatActivityDiffMoreLines, {'count': lineCount});
    return bistreColumn([
      BistreInteractive(
        key: ValueKey<String>('diff_context_fold_$foldId'),
        semanticsLabel: label,
        selected: expanded,
        onTap: onToggle,
        builder: (_, hovered, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: hovered
                ? t.hoverTint
                : t.bgSurface.withValues(alpha: t.isDark ? 0.55 : 0.65),
            border: Border(
              top: BorderSide(color: divider),
              bottom: BorderSide(color: divider),
            ),
          ),
          child: BistreSpacing.xy(12, 4).pad(
            bistreRow([
              (expanded ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                  .glyph(11, t.accentBrass),
              InkText.caption(
                label,
                color: hovered ? t.inkPrimary : t.inkMuted,
                fontWeight: FontWeight.w500,
                tabularFigures: true,
              ),
            ], spacing: 6),
          ),
        ),
      ),
      DisclosureReveal(
        open: expanded,
        reduceMotionOverride: reduceMotionOverride,
        childBuilder: bodyBuilder,
      ),
    ]);
  }
}
