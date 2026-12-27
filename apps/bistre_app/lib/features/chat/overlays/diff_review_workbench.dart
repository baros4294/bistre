import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/vertical_fuzzy_picker.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/tool_timeline_view.dart';

String _fileBaseName(String path) {
  final i = path.lastIndexOf('/');
  return i >= 0 && i + 1 < path.length ? path.substring(i + 1) : path;
}

String _fileParentDir(String path) {
  final i = path.lastIndexOf('/');
  return i > 0 ? path.substring(0, i) : '';
}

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

/// Shared borderless split-pane workbench for turn rewind and subagent conflict review.
///
/// Renders ONE outer elevated surface with a single hairline [FolioDivider] between
/// the vertical fuzzy-searchable file rail and the full-bleed [ToolDiffViewer] stage.
class DiffReviewWorkbench extends StatefulWidget {
  const DiffReviewWorkbench({
    super.key,
    required this.title,
    required this.closeLabel,
    required this.onClose,
    required this.files,
    required this.selectedFilePath,
    required this.onSelectFile,
    required this.footer,
    this.modalKey,
    this.icon,
    this.headerMeta,
    this.railHeader,
    this.stageBanner,
    this.stageOverlay,
    this.stageFooterBanner,
    this.submittingBar,
    this.liveAnnouncement = '',
    this.debugLabel = 'diff_review_workbench',
    this.registerInPopoverRegistry = false,
    this.reduceMotionOverride = false,
    this.diffPaneKey = const ValueKey<String>('workbench_diff_pane'),
    this.fileRailKey = const ValueKey<String>('workbench_file_rail'),
    this.searchFieldKey = const ValueKey<String>('workbench_file_search'),
  });

  final Key? modalKey;
  final Key diffPaneKey, fileRailKey, searchFieldKey;
  final String title, closeLabel, debugLabel, liveAnnouncement;
  final BistreUiIcon? icon;
  final VoidCallback onClose;
  final List<DiffReviewFileItem> files;
  final String? selectedFilePath;
  final ValueChanged<String> onSelectFile;
  final Widget? headerMeta,
      railHeader,
      stageBanner,
      stageOverlay,
      stageFooterBanner,
      submittingBar;
  final Widget footer;
  final bool registerInPopoverRegistry, reduceMotionOverride;

  @override
  State<DiffReviewWorkbench> createState() => _DiffReviewWorkbenchState();
}

class _DiffReviewWorkbenchState extends State<DiffReviewWorkbench> {
  bool _splitMode = false;
  bool _narrowRailExpanded = false;

  DiffReviewFileItem? get _selectedFile {
    if (widget.files.isEmpty) return null;
    final target = widget.selectedFilePath;
    if (target != null) {
      for (final f in widget.files) {
        if (f.path == target) return f;
      }
    }
    return widget.files.first;
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final size = MediaQuery.sizeOf(context);
    final wide = size.width >= kPhoneBreakpoint;
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    final showRail = widget.railHeader != null || widget.files.isNotEmpty;
    final selected = _selectedFile;
    final hasDiff =
        widget.stageOverlay == null &&
        selected != null &&
        !selected.isBinary &&
        selected.diffText.isNotEmpty;
    final approxStageWidth =
        (wide ? size.width.clamp(0, 1040) - 300 : size.width - 32).toDouble();
    final canSplit =
        hasDiff && (approxStageWidth / scale >= kSplitDiffMinWidth);
    final effectiveSplit = canSplit && _splitMode;

    return FolioModalBackdrop(
      key: widget.modalKey,
      debugLabel: widget.debugLabel,
      registerInPopoverRegistry: widget.registerInPopoverRegistry,
      onDismiss: widget.onClose,
      reduceMotionOverride: widget.reduceMotionOverride,
      slideBeginOffset: const Offset(0, 0.025),
      child: const EdgeInsetsDirectional.all(BistreSpacing.s16).pad(
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {},
          child: FolioSurface(
            tone: FolioTone.elevated,
            borderRadius: BistreRadius.r16,
            padding: EdgeInsets.zero,
            boxShadow: folioFloatingShadows(t),
            child: ClipRRect(
              borderRadius: BistreRadius.sheet,
              child: bistreColumn([
                BistreLiveStatus.announcer(
                  announcement: widget.liveAnnouncement,
                ),
                _buildHeader(t, l, canSplit, effectiveSplit),
                const FolioDivider(),
                if (wide)
                  bistreRow(
                    [
                      if (showRail) ...[
                        SizedBox(
                          width: 268,
                          child: ColoredBox(
                            color: t.bgSurface,
                            child: _buildRailContent(t, l, selected),
                          ),
                        ),
                        const FolioDivider(vertical: true),
                      ],
                      _buildStage(t, l, selected, effectiveSplit).exp,
                    ],
                    max: true,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                  ).exp
                else ...[
                  if (showRail) ...[
                    _buildNarrowSelectorBar(t, l, selected),
                    if (_narrowRailExpanded)
                      ColoredBox(
                        color: t.bgSurface,
                        child: _buildRailContent(
                          t,
                          l,
                          selected,
                        ).constrain(maxHeight: 210),
                      ),
                    const FolioDivider(),
                  ],
                  _buildStage(t, l, selected, effectiveSplit).exp,
                ],
                if (widget.stageFooterBanner case final banner?)
                  BistreSpacing.steb(16, 8, 16, 4).pad(banner),
                if (widget.submittingBar case final bar?)
                  BistreSpacing.steb(16, 6, 16, 6).pad(bar),
                const FolioDivider(),
                BistreSpacing.xy(16, 10).pad(widget.footer),
              ], max: true),
            ),
          ).constrain(maxWidth: wide ? 1040 : 720, maxHeight: 680),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData t,
    BistreLocalizationController l,
    bool canSplit,
    bool split,
  ) => BistreSpacing.steb(16, 10, 10, 10).pad(
    bistreColumn([
      bistreRow(
        [
          if (widget.icon != null) BistreIcon.accent(widget.icon!),
          InkText(
            widget.title,
            role: InkTextRole.titleMedium,
            singleLine: true,
            isHeader: true,
          ).exp,
          if (canSplit) _buildModeToggle(t, l, split),
          bistreCloseButton(
            widget.closeLabel,
            widget.onClose,
            size: 14,
            dimension: 34,
          ),
        ],
        spacing: 8,
        max: true,
      ),
      if (widget.headerMeta != null)
        widget.headerMeta!.align(AlignmentDirectional.centerStart),
    ], spacing: 6),
  );

  Widget _buildModeToggle(
    BistreThemeData t,
    BistreLocalizationController l,
    bool split,
  ) {
    final label = l.t(split ? L10nKey.toolDiffUnified : L10nKey.toolDiffSplit);
    return BistreInteractive(
      key: const ValueKey<String>('tool_diff_mode_toggle'),
      semanticsLabel: label,
      selected: split,
      onTap: () => setState(() => _splitMode = !split),
      builder: (_, hovered, _) => EaseDecoration(
        decoration: bistreBox(
          color: split
              ? BistreHsv.blendOver(
                  t.accentWax.withValues(alpha: t.isDark ? 0.16 : 0.09),
                  t.bgElevated,
                )
              : (hovered ? t.hoverTint : null),
          radius: BistreRadius.control,
          borderColor: split
              ? (t.reducedEffects
                    ? t.accentBrass
                    : t.accentWax.withValues(alpha: t.isDark ? 0.32 : 0.22))
              : (t.reducedEffects
                    ? t.borderControl
                    : t.borderHairline.withValues(alpha: 0)),
        ),
        child: BistreSpacing.xy(10, 5).pad(
          InkText.caption(
            label,
            color: split ? t.accentBrass : t.inkSecondary,
            fontWeight: split ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _buildNarrowSelectorBar(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem? selected,
  ) {
    final label = selected?.path ?? widget.title;
    final countText = widget.files.isNotEmpty
        ? l.t(L10nKey.rewindFilesCount, {'count': '${widget.files.length}'})
        : '';
    return ColoredBox(
      color: t.bgSurface,
      child: PressableArea(
        key: const ValueKey<String>('workbench_narrow_rail_toggle'),
        label: countText.isNotEmpty ? '$label, $countText' : label,
        onPressed: () =>
            setState(() => _narrowRailExpanded = !_narrowRailExpanded),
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
              (_narrowRailExpanded
                      ? BistreUiIcon.chevronDown
                      : BistreUiIcon.chevronEnd)
                  .glyph(12, t.inkMuted),
            ],
            spacing: 8,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget _buildRailContent(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem? selected,
  ) {
    final picker = widget.files.isEmpty
        ? null
        : VerticalFuzzyPicker<DiffReviewFileItem>(
            listKey: widget.fileRailKey,
            searchFieldKey: widget.searchFieldKey,
            items: widget.files,
            frameless: true,
            fillHeight: true,
            fadeColor: t.bgSurface,
            showSearch: widget.files.length > 1,
            searchPlaceholder: l.t(L10nKey.toolNameGrep),
            labelDirection: TextDirection.ltr,
            labelOf: (item) => _fileBaseName(item.path),
            subtitleOf: (item) => _fileParentDir(item.path),
            searchFieldsOf: (item) => [item.path, ?item.badgeLabel],
            isSelected: (item) => item.path == selected?.path,
            leadingOf: (item, isSel) => item.hasConflict
                ? bistreDot(t.statusErr, 7)
                : BistreUiIcon.document.glyph(
                    12,
                    isSel ? t.accentWax : (item.badgeColor ?? t.inkMuted),
                  ),
            trailingOf: (item, _) => _buildFileTrailing(t, l, item),
            onSelected: (item) {
              widget.onSelectFile(item.path);
              if (_narrowRailExpanded) {
                setState(() => _narrowRailExpanded = false);
              }
            },
          );

    if (widget.railHeader != null && picker != null) {
      return bistreColumn([
        Expanded(flex: 2, child: widget.railHeader!),
        const FolioDivider(),
        Expanded(flex: 3, child: picker),
      ], max: true);
    }
    if (widget.railHeader != null) return widget.railHeader!;
    return picker ?? const SizedBox.shrink();
  }

  Widget? _buildFileTrailing(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem item,
  ) {
    final counts = !item.isBinary && item.diffText.isNotEmpty
        ? memoizedDiffLineCounts(item.callId, item.diffText)
        : null;
    final hasCounts =
        counts != null && (counts.added > 0 || counts.removed > 0);
    if (!hasCounts && item.badgeLabel == null) return null;
    return bistreRow([
      if (hasCounts) buildDiffLineCountsBadge(t, l, counts),
      if (item.badgeLabel != null && !hasCounts)
        InkText.caption(
          item.badgeLabel!,
          color: item.badgeColor ?? t.inkMuted,
          fontWeight: FontWeight.w600,
        ),
    ], spacing: 4);
  }

  Widget _buildStage(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem? selected,
    bool split,
  ) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final Widget body;
    final String switchKey;
    if (widget.stageOverlay case final overlay?) {
      body = overlay;
      switchKey = 'overlay:${overlay.key}';
    } else if (selected == null) {
      body = const SizedBox.shrink();
      switchKey = 'empty';
    } else if (selected.isBinary) {
      body = Center(
        child: InkText.compact(
          l.t(L10nKey.rewindBinaryDiffNote),
          color: t.inkMuted,
        ),
      );
      switchKey = 'binary:${selected.path}';
    } else if (selected.diffText.isEmpty) {
      body = Center(
        child: InkText.compact(
          l.t(L10nKey.subagentConflictNoDiff),
          color: t.inkMuted,
        ),
      );
      switchKey = 'nodiff:${selected.path}';
    } else {
      body = ToolDiffViewer(
        key: ValueKey<String>('diff:${selected.callId}:$split'),
        diffText: selected.diffText,
        callId: selected.callId,
        filePath: selected.path,
        fillHeight: true,
        frameless: true,
        showHeader: false,
        splitMode: split,
        horizontalScroll: !split,
      );
      switchKey = 'diff:${selected.path}:$split';
    }

    return ColoredBox(
      key: widget.diffPaneKey,
      color: t.bgCanvas,
      child: bistreColumn([
        if (widget.stageBanner case final banner?) ...[
          banner,
          const FolioDivider(),
        ],
        if (widget.stageOverlay == null && selected != null) ...[
          _buildStageFileBar(t, l, selected),
          const FolioDivider(),
        ],
        (widget.stageOverlay != null
                ? body
                : AnimatedSwitcher(
                    duration: reduce ? Duration.zero : BistreMotion.micro,
                    switchInCurve: BistreMotion.easeOut,
                    switchOutCurve: Curves.easeIn,
                    transitionBuilder: (child, anim) => reduce
                        ? child
                        : FadeTransition(opacity: anim, child: child),
                    child: KeyedSubtree(
                      key: ValueKey<String>(switchKey),
                      child: body,
                    ),
                  ))
            .exp,
      ], max: true),
    );
  }

  Widget _buildStageFileBar(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem item,
  ) {
    final counts = !item.isBinary && item.diffText.isNotEmpty
        ? memoizedDiffLineCounts(item.callId, item.diffText)
        : null;
    final hasCounts =
        counts != null && (counts.added > 0 || counts.removed > 0);
    return ColoredBox(
      color: t.bgSurface,
      child: BistreSpacing.xy(14, 6).pad(
        bistreRow(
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
            if (item.badgeLabel case final badge?)
              InkText.caption(
                badge,
                color: item.badgeColor ?? t.inkMuted,
                fontWeight: FontWeight.w600,
              ),
            if (hasCounts) buildDiffLineCountsBadge(t, l, counts),
          ],
          spacing: 8,
          max: true,
        ),
      ),
    );
  }
}
