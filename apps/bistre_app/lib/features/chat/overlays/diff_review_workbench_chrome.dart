part of 'diff_review_workbench.dart';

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
) => files.isEmpty
    ? null
    : files.firstWhere(
        (f) => f.path == selectedPath,
        orElse: () => files.first,
      );

/// Counts diff hunk headers for [file] using the memoized diff frame cache.
int countDiffHunks(DiffReviewFileItem? file) =>
    file == null || file.isBinary || file.diffText.isEmpty
    ? 0
    : memoizedDiffFrame(
        file.callId,
        file.diffText,
      ).lines.where((l) => l.kind == DiffLineKind.hunk).length;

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
    final trail = KeyedSubtree(
      key: const ValueKey('workbench_footer_trailing'),
      child: trailing,
    );
    Widget wrap(List<Widget> kids, WrapAlignment align, double gap) => SizedBox(
      width: double.infinity,
      child: bistreWrap(
        kids,
        spacing: gap,
        runSpacing: 8,
        alignment: align,
        center: true,
      ),
    );
    final leadWidget = leading;
    if (leadWidget == null) return wrap([trail], WrapAlignment.end, 8);
    final lead = KeyedSubtree(
      key: const ValueKey('workbench_footer_leading'),
      child: leadWidget,
    );
    return LayoutBuilder(
      builder: (_, c) => c.maxWidth < 520
          ? bistreColumn([
              lead.align(AlignmentDirectional.centerStart),
              trail.align(AlignmentDirectional.centerEnd),
            ], spacing: 8)
          : wrap([lead, trail], WrapAlignment.spaceBetween, 12),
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
}) {
  final metaChildren = <Widget>[
    for (var i = 0; i < headerMetaItems.length; i++) ...[
      if (i > 0)
        ExcludeSemantics(
          child: ColoredBox(
            color: t.reducedEffects ? t.borderControl : t.borderHairline,
            child: const SizedBox(width: 1, height: 10),
          ),
        ),
      headerMetaItems[i],
    ],
  ];
  Widget subWrap(String key, List<Widget> children) => KeyedSubtree(
    key: ValueKey(key),
    child: bistreWrap(children, spacing: 6, runSpacing: 4, center: true),
  );
  return BistreSpacing.steb(16, 10, 10, 10).pad(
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
            _buildWorkbenchModeToggle(
              t,
              l,
              split: split,
              onSetSplit: onSetSplit,
            ),
          bistreCloseButton(closeLabel, onClose, size: 14, dimension: 34),
        ],
        spacing: 8,
        max: true,
      ),
      if (metaChildren.isNotEmpty || headerUtilities.isNotEmpty)
        SizedBox(
          width: double.infinity,
          child: bistreWrap(
            [
              if (metaChildren.isNotEmpty)
                subWrap('workbench_header_meta', metaChildren),
              if (headerUtilities.isNotEmpty)
                BistreSpacing.only(
                  e: 4,
                ).pad(subWrap('workbench_header_utilities', headerUtilities)),
            ],
            spacing: 10,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          ),
        ),
    ], spacing: 6),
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
  Widget seg(L10nKey key, bool target) {
    final active = split == target;
    final label = l.t(key);
    return BistreInteractive(
      key: ValueKey<String>(
        !active
            ? 'tool_diff_mode_toggle'
            : (target ? 'tool_diff_mode_split' : 'tool_diff_mode_unified'),
      ),
      semanticsLabel: label,
      selected: active,
      onTap: () {
        if (!active) onSetSplit(target);
      },
      builder: (_, hov, _) => EaseDecoration(
        decoration: BoxDecoration(
          color: active ? activeBg : (hov ? t.hoverTint : null),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: active
                ? (t.reducedEffects
                      ? t.borderControl
                      : t.accentWax.withValues(alpha: t.isDark ? 0.30 : 0.22))
                : const Color(0x00000000),
          ),
        ),
        child: BistreSpacing.xy(10, 4).pad(
          InkText.caption(
            label,
            color: active ? t.accentWax : (hov ? t.inkPrimary : t.inkSecondary),
            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
            singleLine: true,
          ),
        ),
      ),
    );
  }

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
        seg(L10nKey.toolDiffUnified, false),
        seg(L10nKey.toolDiffSplit, true),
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
  Widget hunkBtn(String k, BistreUiIcon icon, L10nKey tip, int delta) =>
      BistreIconButton(
        key: ValueKey(k),
        icon: icon,
        size: 12,
        dimension: 24,
        semanticsLabel: l.t(tip),
        onPressed: hunkCount > 1 ? () => onStepHunk(delta) : null,
      );
  final actions = <Widget>[
    if (hunkCount > 0) ...[
      hunkBtn(
        'workbench_hunk_prev',
        BistreUiIcon.chevronUp,
        L10nKey.chatFindPrev,
        -1,
      ),
      InkText.caption(
        '${focusedHunk + 1}/$hunkCount',
        key: const ValueKey('workbench_hunk_counter'),
        color: hunkCount > 1 ? t.inkSecondary : t.inkMuted,
        tabularFigures: true,
        textDirection: TextDirection.ltr,
      ),
      hunkBtn(
        'workbench_hunk_next',
        BistreUiIcon.chevronDown,
        L10nKey.chatFindNext,
        1,
      ),
    ],
    if (hasDiff)
      BistreCopyIconButton(
        key: const ValueKey('workbench_copy_diff'),
        size: 13,
        dimension: 24,
        color: t.inkSecondary,
        copiedColor: t.statusOk,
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
                item.hasConflict
                    ? bistreDot(t.statusErr, 6)
                    : BistreUiIcon.document.glyph(
                        13,
                        item.badgeColor ?? t.inkMuted,
                      ),
                InkText(
                  item.path,
                  role: InkTextRole.codeBlock,
                  color: t.inkPrimary,
                  singleLine: true,
                  textDirection: TextDirection.ltr,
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
