import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart' show DiffLineKind;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/tool_timeline_view.dart';

/// File entry displayed in [DiffReviewWorkbench]'s searchable left rail.
class DiffReviewFileItem {
  const DiffReviewFileItem({
    required this.path,
    required this.diffText,
    required this.callId,
    this.badgeLabel,
    this.badgeColor,
    this.hasConflict = false,
    this.isBinary = false,
  });

  final String path, diffText, callId;
  final String? badgeLabel;
  final Color? badgeColor;
  final bool hasConflict, isBinary;
}

/// Resolves [selectedPath] within [files], falling back to the first file.
DiffReviewFileItem? resolveSelectedDiffFile(
  List<DiffReviewFileItem> files,
  String? selectedPath,
) {
  if (files.isEmpty) return null;
  if (selectedPath != null) {
    for (final f in files) {
      if (f.path == selectedPath) return f;
    }
  }
  return files.first;
}

/// Counts diff hunk headers for [file] using the memoized diff frame cache.
int countDiffHunks(DiffReviewFileItem? file) {
  if (file == null || file.isBinary || file.diffText.isEmpty) return 0;
  final frame = memoizedDiffFrame(file.callId, file.diffText);
  var count = 0;
  for (final l in frame.lines) {
    if (l.kind == DiffLineKind.hunk) count++;
  }
  return count;
}

/// Shared compact fuzzy search input with tabular match count and clear button for rail headers.
Widget buildRailSearchInput(
  BistreThemeData t,
  BistreLocalizationController l, {
  required Key fieldKey,
  required TextEditingController controller,
  required FocusNode focusNode,
  required String placeholder,
  required int matchedCount,
  required int totalCount,
  required ValueChanged<String> onChanged,
  required VoidCallback onClear,
  required VoidCallback onSubmitted,
}) => QuillInput(
  key: fieldKey,
  controller: controller,
  focusNode: focusNode,
  placeholder: placeholder,
  semanticsLabel: placeholder,
  maxLines: 1,
  compact: true,
  submitOnEnter: false,
  leading: BistreUiIcon.search.glyph(12, t.inkMuted),
  trailing: controller.text.isEmpty
      ? null
      : bistreRow([
          InkText.caption(
            '$matchedCount/$totalCount',
            color: t.inkMuted,
            tabularFigures: true,
          ),
          bistreCloseButton(
            l.t(L10nKey.settingsClearSearch),
            onClear,
            size: 11,
            dimension: 20,
          ),
        ], spacing: 4),
  onChanged: onChanged,
  onSubmitted: onSubmitted,
);

/// Two-zone footer layout keeping leading scope controls distinct from trailing confirmation actions.
class DiffReviewWorkbenchFooter extends StatelessWidget {
  const DiffReviewWorkbenchFooter({
    super.key,
    this.leading,
    required this.trailing,
  });

  final Widget? leading;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final trailingZone = KeyedSubtree(
      key: const ValueKey('workbench_footer_trailing'),
      child: trailing,
    );
    final lead = leading;
    if (lead == null) {
      return SizedBox(
        width: double.infinity,
        child: bistreWrap(
          [trailingZone],
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.end,
          center: true,
        ),
      );
    }
    final leadingZone = KeyedSubtree(
      key: const ValueKey('workbench_footer_leading'),
      child: lead,
    );
    return LayoutBuilder(
      builder: (_, c) => c.maxWidth < 520
          ? bistreColumn([
              leadingZone.align(AlignmentDirectional.centerStart),
              trailingZone.align(AlignmentDirectional.centerEnd),
            ], spacing: 8)
          : SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [leadingZone, trailingZone],
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            ),
    );
  }
}

/// Top header bar for [DiffReviewWorkbench] with title, optional Unified/Split toggle, and metadata row.
Widget buildWorkbenchHeader(
  BistreThemeData t,
  BistreLocalizationController l, {
  required String title,
  required String closeLabel,
  required VoidCallback onClose,
  required bool canSplit,
  required bool split,
  required ValueChanged<bool> onSetSplit,
  BistreUiIcon? icon,
  List<Widget> headerMetaItems = const <Widget>[],
  List<Widget> headerUtilities = const <Widget>[],
}) => BistreSpacing.steb(16, 10, 10, 10).pad(
  bistreColumn([
    bistreRow(
      [
        if (icon != null) BistreIcon.accent(icon),
        InkText(
          title,
          role: InkTextRole.titleMedium,
          singleLine: true,
          isHeader: true,
        ).exp,
        if (canSplit)
          _buildWorkbenchModeToggle(t, l, split: split, onSetSplit: onSetSplit),
        bistreCloseButton(closeLabel, onClose, size: 14, dimension: 34),
      ],
      spacing: 8,
      max: true,
    ),
    if (headerMetaItems.isNotEmpty || headerUtilities.isNotEmpty)
      _buildWorkbenchHeaderMetaRow(t, headerMetaItems, headerUtilities),
  ], spacing: 6),
);

Widget _buildWorkbenchHeaderMetaRow(
  BistreThemeData t,
  List<Widget> headerMetaItems,
  List<Widget> headerUtilities,
) {
  final metaChildren = <Widget>[
    for (var i = 0; i < headerMetaItems.length; i++) ...[
      if (i > 0)
        ExcludeSemantics(child: InkText.caption('\u00B7', color: t.inkMuted)),
      headerMetaItems[i],
    ],
  ];
  return SizedBox(
    width: double.infinity,
    child: bistreWrap(
      [
        if (metaChildren.isNotEmpty)
          KeyedSubtree(
            key: const ValueKey<String>('workbench_header_meta'),
            child: bistreWrap(
              metaChildren,
              spacing: 6,
              runSpacing: 4,
              center: true,
            ),
          ),
        if (headerUtilities.isNotEmpty)
          KeyedSubtree(
            key: const ValueKey<String>('workbench_header_utilities'),
            child: BistreSpacing.only(e: 4).pad(
              bistreWrap(
                headerUtilities,
                spacing: 6,
                runSpacing: 4,
                center: true,
              ),
            ),
          ),
      ],
      spacing: 10,
      runSpacing: 6,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    ),
  );
}

Widget _buildWorkbenchModeToggle(
  BistreThemeData t,
  BistreLocalizationController l, {
  required bool split,
  required ValueChanged<bool> onSetSplit,
}) {
  final activeBg = BistreHsv.blendOver(
    t.accentWax.withValues(alpha: t.isDark ? 0.18 : 0.10),
    t.bgSurface,
  );
  Widget segment(String label, bool targetSplit, bool active) =>
      BistreInteractive(
        key: !active
            ? const ValueKey<String>('tool_diff_mode_toggle')
            : ValueKey<String>(
                targetSplit ? 'tool_diff_mode_split' : 'tool_diff_mode_unified',
              ),
        semanticsLabel: label,
        selected: active,
        onTap: () {
          if (split != targetSplit) onSetSplit(targetSplit);
        },
        builder: (_, hovered, _) => EaseDecoration(
          decoration: BoxDecoration(
            color: active ? activeBg : (hovered ? t.hoverTint : null),
            borderRadius: BorderRadius.circular(4),
          ),
          child: BistreSpacing.xy(10, 4).pad(
            InkText.caption(
              label,
              color: active
                  ? t.accentWax
                  : (hovered ? t.inkPrimary : t.inkSecondary),
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              singleLine: true,
            ),
          ),
        ),
      );
  return DecoratedBox(
    decoration: BoxDecoration(
      color: t.bgSurface,
      borderRadius: BistreRadius.control,
      border: Border.all(
        color: t.reducedEffects ? t.borderControl : t.borderHairline,
      ),
    ),
    child: const EdgeInsetsDirectional.all(2).pad(
      bistreRow([
        segment(l.t(L10nKey.toolDiffUnified), false, !split),
        segment(l.t(L10nKey.toolDiffSplit), true, split),
      ], spacing: 2),
    ),
  );
}

/// Compact narrow-viewport file selector header with smooth [VSyncDisclosureChevron].
Widget buildWorkbenchNarrowSelectorBar(
  BistreThemeData t,
  BistreLocalizationController l, {
  required String title,
  required int fileCount,
  required DiffReviewFileItem? selected,
  required bool expanded,
  required bool reduceMotionOverride,
  required VoidCallback onToggle,
}) {
  final label = selected?.path ?? title;
  final countText = fileCount > 0
      ? l.t(L10nKey.rewindFilesCount, {'count': '$fileCount'})
      : '';
  return ColoredBox(
    color: t.bgSurface,
    child: PressableArea(
      key: const ValueKey<String>('workbench_narrow_rail_toggle'),
      label: countText.isNotEmpty ? '$label, $countText' : label,
      onPressed: onToggle,
      child: BistreSpacing.xy(14, 8).pad(
        bistreRow(
          [
            BistreUiIcon.document.glyph(13, t.accentBrass),
            InkText.compact(
              label,
              color: t.inkPrimary,
              fontWeight: FontWeight.w600,
              singleLine: true,
              textDirection: TextDirection.ltr,
            ).exp,
            if (countText.isNotEmpty)
              InkText.caption(
                countText,
                color: t.inkMuted,
                tabularFigures: true,
              ),
            VSyncDisclosureChevron(
              open: expanded,
              vertical: true,
              color: t.inkMuted,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ],
          spacing: 8,
          max: true,
        ),
      ),
    ),
  );
}

/// Stage file toolbar showing path, line counts, hunk navigation controls, and copy action.
Widget buildWorkbenchStageFileBar(
  BistreThemeData t,
  BistreLocalizationController l,
  DiffReviewFileItem item, {
  required bool wide,
  required int hunkCount,
  required int focusedHunk,
  required ValueChanged<int> onStepHunk,
  required VoidCallback onCopyDiff,
}) {
  final hasDiff = !item.isBinary && item.diffText.isNotEmpty;
  final counts = hasDiff
      ? memoizedDiffLineCounts(item.callId, item.diffText)
      : null;
  final actions = <Widget>[
    if (hunkCount > 0) ...[
      BistreIconButton(
        key: const ValueKey('workbench_hunk_prev'),
        icon: BistreUiIcon.chevronUp,
        size: 12,
        dimension: 24,
        semanticsLabel: l.t(L10nKey.chatFindPrev),
        onPressed: hunkCount > 1 ? () => onStepHunk(-1) : null,
      ),
      InkText.caption(
        '${focusedHunk + 1}/$hunkCount',
        key: const ValueKey('workbench_hunk_counter'),
        color: t.inkMuted,
        tabularFigures: true,
      ),
      BistreIconButton(
        key: const ValueKey('workbench_hunk_next'),
        icon: BistreUiIcon.chevronDown,
        size: 12,
        dimension: 24,
        semanticsLabel: l.t(L10nKey.chatFindNext),
        onPressed: hunkCount > 1 ? () => onStepHunk(1) : null,
      ),
    ],
    if (hasDiff)
      BistreCopyIconButton(
        key: const ValueKey('workbench_copy_diff'),
        size: 13,
        dimension: 24,
        color: t.inkSecondary,
        copiedColor: t.statusOk,
        deferChrome: true,
        semanticsLabel: l.t(L10nKey.chatActionCopy),
        copiedSemanticsLabel: l.t(L10nKey.toastCopied),
        onCopy: onCopyDiff,
      ),
  ];
  final meta = bistreRow([
    if (item.badgeLabel case final badge?)
      InkText.caption(
        badge,
        color: item.badgeColor ?? t.inkMuted,
        fontWeight: FontWeight.w600,
      ),
    if (counts != null && (counts.added > 0 || counts.removed > 0))
      buildDiffLineCountsBadge(t, l, counts),
  ], spacing: 8);
  return ColoredBox(
    color: t.bgSurface,
    child: BistreSpacing.xy(14, 6).pad(
      wide
          ? bistreRow(
              [
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: InkText(
                    item.path,
                    role: InkTextRole.codeBlock,
                    color: t.inkSecondary,
                    singleLine: true,
                  ),
                ).exp,
                meta,
                if (hunkCount > 0)
                  SizedBox(
                    width: 1,
                    height: 14,
                    child: ColoredBox(color: t.borderHairline),
                  ),
                ...actions,
              ],
              spacing: 8,
              max: true,
            )
          : SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [meta, bistreRow(actions, spacing: 6)],
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            ),
    ),
  );
}
