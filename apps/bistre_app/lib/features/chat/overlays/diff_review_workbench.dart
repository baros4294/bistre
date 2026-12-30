import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart' show DiffLineKind;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/tool_timeline_view.dart';

part 'diff_review_file_rail.dart';
part 'diff_review_workbench_chrome.dart';

/// Shared borderless split-pane workbench for turn rewind and subagent conflict review.
///
/// Renders one outer elevated surface with [FolioDivider] hairlines separating the
/// vertical fuzzy-searchable [DiffReviewFileRail] and full-bleed [ToolDiffViewer] stage
/// with keyboard hunk navigation (`j`/`k`, `n`/`p`) and GPU-composited Split/Unified transitions.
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
    this.headerMetaItems = const <Widget>[],
    this.headerUtilities = const <Widget>[],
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
  final List<Widget> headerMetaItems, headerUtilities;
  final Widget? railHeader,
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
  int _focusedHunkIndex = 0;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  @override
  void didUpdateWidget(covariant DiffReviewWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedFilePath != widget.selectedFilePath) {
      _focusedHunkIndex = 0;
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    super.dispose();
  }

  void _stepHunk(int delta, int hunkCount) {
    if (hunkCount <= 0) return;
    setState(() {
      _focusedHunkIndex = (_focusedHunkIndex + delta + hunkCount) % hunkCount;
    });
  }

  bool _isTextInputFocused() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    return ctx != null &&
        (ctx.widget is EditableText ||
            ctx.findAncestorWidgetOfExactType<EditableText>() != null);
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted ||
        widget.stageOverlay != null ||
        ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    final selected = resolveSelectedDiffFile(
      widget.files,
      widget.selectedFilePath,
    );
    final hunkCount = countDiffHunks(selected);
    final hw = HardwareKeyboard.instance;
    if (hunkCount <= 0 ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        hw.isControlPressed ||
        hw.isMetaPressed ||
        hw.isAltPressed ||
        _isTextInputFocused()) {
      return false;
    }
    final delta = switch (event.logicalKey) {
      LogicalKeyboardKey.keyJ || LogicalKeyboardKey.keyN => 1,
      LogicalKeyboardKey.keyK || LogicalKeyboardKey.keyP => -1,
      _ => 0,
    };
    if (delta == 0) return false;
    _stepHunk(delta, hunkCount);
    return true;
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
    return widget.railHeader ?? picker ?? const SizedBox.shrink();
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
    final (body, switchKey) = switch ((widget.stageOverlay, selected)) {
      (final overlay?, _) => (overlay, 'overlay:${overlay.key}'),
      (_, null) => (const SizedBox.shrink(), 'empty'),
      (_, final s?) when s.isBinary || s.diffText.isEmpty => (
        Center(
          child: InkText.compact(
            l.t(
              s.isBinary
                  ? L10nKey.rewindBinaryDiffNote
                  : L10nKey.subagentConflictNoDiff,
            ),
            color: t.inkMuted,
          ),
        ),
        '${s.isBinary ? 'binary' : 'nodiff'}:${s.path}',
      ),
      (_, final s?) => (
        ToolDiffViewer(
          key: ValueKey<String>('diff:${s.callId}:$split'),
          diffText: s.diffText,
          callId: s.callId,
          filePath: s.path,
          fillHeight: true,
          frameless: true,
          showHeader: false,
          splitMode: split,
          horizontalScroll: !split,
          enableContextFolds: true,
          focusedHunkIndex: hunkCount > 0 ? focusedHunk : null,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
        'diff:${s.path}:$split',
      ),
    };
    return ColoredBox(
      key: widget.diffPaneKey,
      color: t.bgCanvas,
      child: bistreColumn([
        if (widget.stageBanner case final banner?) ...[
          banner,
          const FolioDivider(),
        ],
        if (widget.stageOverlay == null && selected != null) ...[
          buildWorkbenchStageFileBar(
            t,
            l,
            selected,
            wide: wide,
            hunkCount: hunkCount,
            focusedHunk: focusedHunk,
            onStepHunk: (d) => _stepHunk(d, hunkCount),
            onCopyDiff: () => unawaited(
              Clipboard.setData(ClipboardData(text: selected.diffText)),
            ),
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

  Widget _buildBody(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool wide,
    required bool showRail,
    required bool canSplit,
    required bool effectiveSplit,
    required bool narrowScrollable,
    required DiffReviewFileItem? selected,
    required Widget stage,
  }) {
    final narrowBody = bistreColumn([
      if (showRail) ...[
        buildWorkbenchNarrowSelectorBar(
          t,
          l,
          title: widget.title,
          fileCount: widget.files.length,
          selected: selected,
          expanded: _narrowRailExpanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          onToggle: () =>
              setState(() => _narrowRailExpanded = !_narrowRailExpanded),
        ),
        DisclosureReveal(
          open: _narrowRailExpanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: ColoredBox(
            color: t.bgSurface,
            child: _buildRailContent(selected).constrain(maxHeight: 224),
          ),
        ),
        const FolioDivider(),
      ],
      if (narrowScrollable)
        stage.constrain(minHeight: 160, maxHeight: 260)
      else
        stage.exp,
    ], max: !narrowScrollable);
    return bistreColumn([
      BistreLiveStatus.announcer(announcement: widget.liveAnnouncement),
      buildWorkbenchHeader(
        t,
        l,
        title: widget.title,
        closeLabel: widget.closeLabel,
        onClose: widget.onClose,
        canSplit: canSplit,
        split: effectiveSplit,
        onSetSplit: (v) => setState(() => _splitMode = v),
        icon: widget.icon,
        headerMetaItems: widget.headerMetaItems,
        headerUtilities: widget.headerUtilities,
      ),
      const FolioDivider(),
      if (wide)
        bistreRow(
          [
            if (showRail) ...[
              FocusTraversalGroup(
                child: SizedBox(
                  width: 272,
                  child: ColoredBox(
                    color: t.bgSurface,
                    child: _buildRailContent(selected),
                  ),
                ),
              ),
              const FolioDivider(vertical: true),
            ],
            FocusTraversalGroup(child: stage).exp,
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.stretch,
        ).exp
      else if (narrowScrollable)
        narrowBody
      else
        narrowBody.exp,
      if (widget.stageFooterBanner case final banner?)
        BistreSpacing.steb(16, 8, 16, 4).pad(banner),
      if (widget.submittingBar case final bar?)
        BistreSpacing.steb(16, 6, 16, 6).pad(bar),
      const FolioDivider(),
      BistreSpacing.xy(16, 10).pad(widget.footer),
    ], max: !narrowScrollable);
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final size = MediaQuery.sizeOf(context);
    final wide = size.width >= kPhoneBreakpoint;
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    final showRail = widget.railHeader != null || widget.files.isNotEmpty;
    final selected = resolveSelectedDiffFile(
      widget.files,
      widget.selectedFilePath,
    );
    final hasDiff =
        widget.stageOverlay == null &&
        selected != null &&
        !selected.isBinary &&
        selected.diffText.isNotEmpty;
    final hunkCount = hasDiff ? countDiffHunks(selected) : 0;
    final maxW = math.min(
      size.width - (wide ? 24.0 : 16.0),
      wide ? 1360.0 : 760.0,
    );
    final maxH = math.min(
      size.height - (wide ? 88.0 : 48.0),
      wide ? 820.0 : 760.0,
    );
    final approxStageWidth = (wide ? maxW - 273.0 : maxW).clamp(0.0, 2000.0);
    final canSplit =
        hasDiff && (approxStageWidth / scale >= kSplitDiffMinWidth);
    final effectiveSplit = canSplit && _splitMode;
    final narrowScrollable = !wide && (maxH / scale < 340);
    final stage = _buildStage(
      t,
      l,
      selected,
      effectiveSplit,
      wide: wide,
      hunkCount: hunkCount,
      focusedHunk: hunkCount > 0
          ? _focusedHunkIndex.clamp(0, hunkCount - 1)
          : 0,
    );
    final content = _buildBody(
      t,
      l,
      wide: wide,
      showRail: showRail,
      canSplit: canSplit,
      effectiveSplit: effectiveSplit,
      narrowScrollable: narrowScrollable,
      selected: selected,
      stage: stage,
    );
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
                      child: narrowScrollable
                          ? SingleChildScrollView(child: content)
                          : content,
                    ),
                  ).constrain(maxWidth: maxW, maxHeight: maxH),
                ),
              ),
    );
  }
}
