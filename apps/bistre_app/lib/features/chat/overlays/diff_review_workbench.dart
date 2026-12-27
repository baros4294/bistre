import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/tool_timeline_view.dart';
import 'diff_review_file_rail.dart';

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
/// Renders ONE outer elevated surface with crisp architectural [FolioDivider] hairlines
/// separating the vertical fuzzy-searchable [DiffReviewFileRail] and the full-bleed
/// [ToolDiffViewer] stage with keyboard hunk navigation (`j`/`k`, `n`/`p`) and
/// GPU-composited Split/Unified transitions.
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
  bool _copiedDiff = false;
  int _focusedHunkIndex = 0;
  Timer? _copyResetTimer;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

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

  int _hunkCountFor(DiffReviewFileItem? file) {
    if (file == null || file.isBinary || file.diffText.isEmpty) return 0;
    final frame = memoizedDiffFrame(file.callId, file.diffText);
    var count = 0;
    for (final l in frame.lines) {
      if (l.kind == 'hunk') count++;
    }
    return count;
  }

  @override
  void didUpdateWidget(covariant DiffReviewWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedFilePath != widget.selectedFilePath) {
      _focusedHunkIndex = 0;
      _copiedDiff = false;
      _copyResetTimer?.cancel();
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _copyResetTimer?.cancel();
    super.dispose();
  }

  void _stepHunk(int delta, int hunkCount) {
    if (hunkCount <= 0) return;
    setState(() {
      _focusedHunkIndex = (_focusedHunkIndex + delta + hunkCount) % hunkCount;
    });
  }

  void _copyDiff(String diffText) {
    unawaited(Clipboard.setData(ClipboardData(text: diffText)));
    _copyResetTimer?.cancel();
    setState(() => _copiedDiff = true);
    _copyResetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedDiff = false);
    });
  }

  bool _isTextInputFocused() {
    final focusCtx = FocusManager.instance.primaryFocus?.context;
    if (focusCtx == null) return false;
    return focusCtx.widget is EditableText ||
        focusCtx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted || widget.stageOverlay != null) return false;
    final selected = _selectedFile;
    final hunkCount = _hunkCountFor(selected);
    if (hunkCount <= 0 ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        _isTextInputFocused()) {
      return false;
    }
    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed || hw.isMetaPressed || hw.isAltPressed) {
      return false;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.keyJ || key == LogicalKeyboardKey.keyN) {
      _stepHunk(1, hunkCount);
      return true;
    }
    if (key == LogicalKeyboardKey.keyK || key == LogicalKeyboardKey.keyP) {
      _stepHunk(-1, hunkCount);
      return true;
    }
    return false;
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
    final hunkCount = hasDiff ? _hunkCountFor(selected) : 0;
    final safeHunk = hunkCount > 0
        ? _focusedHunkIndex.clamp(0, hunkCount - 1)
        : 0;
    final maxW = wide
        ? math.min(size.width - 24.0, 1360.0)
        : math.min(size.width - 16.0, 760.0);
    final maxH = wide
        ? math.min(size.height - 88.0, 820.0)
        : math.min(size.height - 132.0, 720.0);
    final approxStageWidth = (wide ? maxW - 273.0 : maxW).clamp(0.0, 2000.0);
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
      child:
          EdgeInsetsDirectional.all(wide ? BistreSpacing.s12 : BistreSpacing.s8)
              .pad(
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
                                  width: 272,
                                  child: ColoredBox(
                                    color: t.bgSurface,
                                    child: _buildRailContent(selected),
                                  ),
                                ),
                                const FolioDivider(vertical: true),
                              ],
                              _buildStage(
                                t,
                                l,
                                selected,
                                effectiveSplit,
                                wide: true,
                                hunkCount: hunkCount,
                                focusedHunk: safeHunk,
                              ).exp,
                            ],
                            max: true,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                          ).exp
                        else ...[
                          if (showRail) ...[
                            _buildNarrowSelectorBar(t, l, selected),
                            DisclosureReveal(
                              open: _narrowRailExpanded,
                              reduceMotionOverride: widget.reduceMotionOverride,
                              child: ColoredBox(
                                color: t.bgSurface,
                                child: _buildRailContent(selected)
                                    .constrain(maxHeight: 224),
                              ),
                            ),
                            const FolioDivider(),
                          ],
                          _buildStage(
                            t,
                            l,
                            selected,
                            effectiveSplit,
                            wide: false,
                            hunkCount: hunkCount,
                            focusedHunk: safeHunk,
                          ).exp,
                        ],
                        if (widget.stageFooterBanner case final banner?)
                          BistreSpacing.steb(16, 8, 16, 4).pad(banner),
                        if (widget.submittingBar case final bar?)
                          BistreSpacing.steb(16, 6, 16, 6).pad(bar),
                        const FolioDivider(),
                        BistreSpacing.xy(16, 10).pad(widget.footer),
                      ], max: true),
                    ),
                  ).constrain(maxWidth: maxW, maxHeight: maxH),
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
    final unifiedLabel = l.t(L10nKey.toolDiffUnified);
    final splitLabel = l.t(L10nKey.toolDiffSplit);
    final activeBg = BistreHsv.blendOver(
      t.accentWax.withValues(alpha: t.isDark ? 0.18 : 0.10),
      t.bgSurface,
    );
    Widget segment(String label, bool targetSplit, bool active) =>
        BistreInteractive(
          key: !active
              ? const ValueKey<String>('tool_diff_mode_toggle')
              : ValueKey<String>(
                  targetSplit
                      ? 'tool_diff_mode_split'
                      : 'tool_diff_mode_unified',
                ),
          semanticsLabel: label,
          selected: active,
          onTap: () {
            if (_splitMode != targetSplit) {
              setState(() => _splitMode = targetSplit);
            }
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
          segment(unifiedLabel, false, !split),
          segment(splitLabel, true, split),
        ], spacing: 2),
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

  Widget _buildRailContent(DiffReviewFileItem? selected) {
    final picker = widget.files.isEmpty
        ? null
        : DiffReviewFileRail(
            listKey: widget.fileRailKey,
            searchFieldKey: widget.searchFieldKey,
            files: widget.files,
            selectedFilePath: selected?.path,
            reduceMotionOverride: widget.reduceMotionOverride,
            onSelectFile: (path) {
              widget.onSelectFile(path);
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

  Widget _buildStage(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem? selected,
    bool split, {
    required bool wide,
    required int hunkCount,
    required int focusedHunk,
  }) {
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
        enableContextFolds: true,
        focusedHunkIndex: hunkCount > 0 ? focusedHunk : null,
        reduceMotionOverride: widget.reduceMotionOverride,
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
          _buildStageFileBar(
            t,
            l,
            selected,
            wide: wide,
            hunkCount: hunkCount,
            focusedHunk: focusedHunk,
          ),
          const FolioDivider(),
        ],
        (widget.stageOverlay != null
                ? body
                : RepaintBoundary(
                    child: FolioSwitchTransition(
                      transitionKey: switchKey,
                      beginOpacity: 0.25,
                      duration: BistreMotion.micro,
                      reduceMotionOverride: widget.reduceMotionOverride,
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
    DiffReviewFileItem item, {
    required bool wide,
    required int hunkCount,
    required int focusedHunk,
  }) {
    final counts = !item.isBinary && item.diffText.isNotEmpty
        ? memoizedDiffLineCounts(item.callId, item.diffText)
        : null;
    final hasCounts =
        counts != null && (counts.added > 0 || counts.removed > 0);
    final canCopy = !item.isBinary && item.diffText.isNotEmpty;
    final actions = <Widget>[
      if (hunkCount > 0) ...[
        BistreIconButton(
          key: const ValueKey<String>('workbench_hunk_prev'),
          icon: BistreUiIcon.chevronUp,
          size: 12,
          dimension: 24,
          semanticsLabel: l.t(L10nKey.chatFindPrev),
          onPressed: hunkCount > 1 ? () => _stepHunk(-1, hunkCount) : null,
        ),
        InkText.caption(
          '${focusedHunk + 1}/$hunkCount',
          key: const ValueKey<String>('workbench_hunk_counter'),
          color: t.inkMuted,
          tabularFigures: true,
        ),
        BistreIconButton(
          key: const ValueKey<String>('workbench_hunk_next'),
          icon: BistreUiIcon.chevronDown,
          size: 12,
          dimension: 24,
          semanticsLabel: l.t(L10nKey.chatFindNext),
          onPressed: hunkCount > 1 ? () => _stepHunk(1, hunkCount) : null,
        ),
      ],
      if (canCopy)
        BistreIconButton(
          key: const ValueKey<String>('workbench_copy_diff'),
          icon: _copiedDiff ? BistreUiIcon.check : BistreUiIcon.copy,
          size: 13,
          dimension: 24,
          color: _copiedDiff ? t.statusOk : null,
          semanticsLabel: l.t(
            _copiedDiff ? L10nKey.toastCopied : L10nKey.chatActionCopy,
          ),
          onPressed: () => _copyDiff(item.diffText),
        ),
    ];
    final meta = bistreRow([
      if (item.badgeLabel case final badge?)
        InkText.caption(
          badge,
          color: item.badgeColor ?? t.inkMuted,
          fontWeight: FontWeight.w600,
        ),
      if (hasCounts) buildDiffLineCountsBadge(t, l, counts),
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
            : bistreWrap(
                [meta, bistreRow(actions, spacing: 6)],
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
      ),
    );
  }
}
