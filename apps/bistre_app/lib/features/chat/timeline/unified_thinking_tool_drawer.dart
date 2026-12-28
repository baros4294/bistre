import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart'
    show StreamingPulseDot;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_helpers.dart';
import 'activity_timeline_rows.dart';
import 'disclosure_activity_rows.dart'
    show ToolResultImages, TopPeekFadePainter;
import 'live_hairline_rule.dart';
import 'tool_timeline_view.dart' show toolIconFor;
import 'turn_timeline.dart';

export 'disclosure_activity_rows.dart' show ToolResultImages;

/// Borderless Thinking + Tool activity timeline (ADR-0022).
///
/// - Thoughts-only turns render directly as one collapsible `Thought Xs` row (zero `#N`).
/// - Tool turns render one flush consequence-ranked header (`edit > run > tool > explore`)
///   and a 1 px start-edge vertical guide rail when expanded, with zero nested card boxes.
/// - Plain localized tool names everywhere, clickable `Search web` URL dropdown, direct
///   clickable `Fetch web` rows, match-count pills on `Glob`/`Grep`, live diffs on pending
///   edit approvals, 1-click BLAKE3 `Rewind`, and inline `ToolResultImages` thumbnails.
class UnifiedThinkingToolDrawer extends StatefulWidget {
  const UnifiedThinkingToolDrawer({
    super.key,
    required this.steps,
    this.liveThinking = '',
    this.liveThinkingRope,
    this.liveThinkingVersion = 0,
    this.liveThinkingStreamId,
    this.totalDurationMs = 0,
    this.isStreaming = false,
    this.hasSignature = false,
    this.autoCollapse = true,
    this.renderMath = true,
    this.foldCodeBlocks = false,
    this.reduceMotionOverride = false,
    this.liveStatusWidget,
    this.peekFadeColor,
    required this.onCopyCode,
    this.onQuoteThinking,
    this.onToolApproval,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
    this.onOpenLink,
    this.onOpenAttachment,
    this.attachmentPathResolver,
  });

  final List<TurnTimelineStep> steps;
  final String liveThinking;
  final LiveTextRope? liveThinkingRope;
  final int liveThinkingVersion, totalDurationMs;
  final Object? liveThinkingStreamId;
  final bool isStreaming,
      hasSignature,
      autoCollapse,
      renderMath,
      foldCodeBlocks,
      reduceMotionOverride;
  final Widget? liveStatusWidget;
  final Color? peekFadeColor;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuoteThinking, onRewindCheckpoint, onOpenLink;
  final ToolApprovalResponder? onToolApproval;
  final FutureOr<void> Function(String)? onApproveOnce,
      onApproveChat,
      onDeny,
      onStop;
  final ValueChanged<EngineNodeAttachment>? onOpenAttachment;
  final String Function(EngineNodeAttachment)? attachmentPathResolver;

  @visibleForTesting
  static int debugBodyBuildCount = 0;

  @override
  State<UnifiedThinkingToolDrawer> createState() =>
      _UnifiedThinkingToolDrawerState();
}

class _UnifiedThinkingToolDrawerState extends State<UnifiedThinkingToolDrawer> {
  late BistreThemeData _t;
  late BistreLocalizationController _l;
  late bool _expanded = widget.isStreaming
      ? false
      : !widget.autoCollapse && (widget.steps.isNotEmpty || _hasLiveThinking);
  bool _userToggled = false, _showAllSteps = false;
  List<TurnTimelineStep>? _headerSteps, _peekSteps;
  Object? _headerKey, _peekKey, _peekViewKey;
  String? _cachedHeader;
  LiveAgentPeekInfo? _cachedPeek;
  Widget? _cachedPeekView;

  bool get _hasLiveThinking =>
      (widget.liveThinkingRope?.isNotEmpty ?? false) ||
      widget.liveThinking.trim().isNotEmpty;

  bool get _hasPendingApproval => widget.steps.any(
    (s) => s is ToolTimelineStep && s.entry.status == 'awaiting_approval',
  );

  bool get _hasDestructiveApproval => widget.steps.any((s) {
    if (s is! ToolTimelineStep || s.entry.status != 'awaiting_approval') {
      return false;
    }
    final name = s.entry.toolName.toLowerCase();
    return s.entry.riskTier == 'tier2_destructive' ||
        isShellTool(name) ||
        name == 'fs_delete';
  });

  Widget _resolvePeekMarkdownView(String bodyMarkdown) {
    final key = (bodyMarkdown, widget.renderMath, widget.onOpenLink != null);
    if (_cachedPeekView != null && _peekViewKey == key) return _cachedPeekView!;
    _peekViewKey = key;
    return _cachedPeekView = MarkdownFolioView(
      markdown: bodyMarkdown,
      onCopyCode: widget.onCopyCode,
      onOpenLink: widget.onOpenLink,
      renderMath: widget.renderMath,
      foldCodeBlocks: true,
      compact: true,
      isStreaming: true,
    );
  }

  int get _effectiveDurationMs =>
      widget.isStreaming && widget.liveStatusWidget == null
      ? (widget.totalDurationMs ~/ 1000) * 1000
      : widget.totalDurationMs;

  String _resolveHeaderLabel(int toolCount, int durMs) {
    final key = (
      widget.isStreaming,
      !widget.isStreaming && toolCount == 0 ? durMs : 0,
      _l.currentCatalog,
    );
    if (_cachedHeader != null &&
        _headerKey == key &&
        listEquals(_headerSteps, widget.steps)) {
      return _cachedHeader!;
    }
    _headerSteps = widget.steps;
    _headerKey = key;
    return _cachedHeader = consequenceHeaderLabel(
      steps: widget.steps,
      totalDurationMs: durMs,
      isStreaming: widget.isStreaming,
      l10n: _l,
    );
  }

  LiveAgentPeekInfo _resolvePeek() {
    final rope = widget.liveThinkingRope;
    final key = rope != null
        ? (widget.liveThinkingStreamId, widget.liveThinkingVersion, rope.length)
        : widget.liveThinking;
    if (_cachedPeek != null &&
        _peekKey == key &&
        listEquals(_peekSteps, widget.steps)) {
      return _cachedPeek!;
    }
    _peekSteps = widget.steps;
    _peekKey = key;
    return _cachedPeek = extractLatestAgentPeek(
      steps: widget.steps,
      liveThinking: widget.liveThinking,
      liveThinkingRope: rope,
    );
  }

  @override
  void didUpdateWidget(covariant UnifiedThinkingToolDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isStreaming || _userToggled) return;
    if (oldWidget.isStreaming && widget.autoCollapse) {
      _expanded = false;
    } else if (oldWidget.autoCollapse != widget.autoCollapse) {
      _expanded = !widget.autoCollapse;
    }
  }

  List<TurnTimelineStep> _allSteps() {
    final cleanLive = (widget.liveThinkingRope?.text ?? widget.liveThinking)
        .trim();
    if (cleanLive.isEmpty) return widget.steps;
    final thoughtCount =
        widget.steps.whereType<ThoughtTimelineStep>().length + 1;
    return [
      ...widget.steps,
      ThoughtTimelineStep(
        id: 'live:thought:$thoughtCount',
        index: thoughtCount,
        text: cleanLive,
      ),
    ];
  }

  void _setExpanded(bool open) => setState(() {
    _userToggled = true;
    _expanded = open;
  });

  @override
  Widget build(BuildContext context) {
    if (widget.steps.isEmpty && !_hasLiveThinking) {
      return const SizedBox.shrink();
    }

    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final effectiveOpen = _expanded || _hasPendingApproval;
    final toolSteps = widget.steps.whereType<ToolTimelineStep>();
    final toolCount = toolSteps.length, hasTools = toolCount > 0;
    final images = [
      for (final s in toolSteps)
        for (final att in s.entry.attachments)
          if (att.mimeType.startsWith('image/')) att,
    ];
    final durMs = _effectiveDurationMs;
    final headerLabel = _resolveHeaderLabel(toolCount, durMs);
    final durLabel = _l.joinMeta([
      if (!effectiveOpen && toolCount >= 2)
        _l.t(L10nKey.chatActivityActionsCount, {'count': toolCount}),
      if ((hasTools || widget.isStreaming) && durMs >= 100)
        _l.formatDuration(durMs, subSecondDecimals: true),
    ]);
    final peek = widget.isStreaming && !effectiveOpen ? _resolvePeek() : null;
    final hasRunningTool =
        widget.isStreaming &&
        !_hasPendingApproval &&
        toolSteps.any((s) => s.entry.status == 'running');
    final hasFailedTool =
        !_hasPendingApproval &&
        toolSteps.any((s) => s.entry.status == 'failed');
    final isLiveToolCard = hasRunningTool;

    final bodyCol = bistreColumn([
      _buildTrigger(
        headerLabel,
        durLabel,
        effectiveOpen,
        hasTools: hasTools,
        hasFailedTool: hasFailedTool,
        isLiveToolCard: isLiveToolCard,
      ),
      if (images.isNotEmpty)
        BistreSpacing.only(s: 18, t: 6, b: 4).pad(
          ToolResultImages(
            images: images,
            pathResolver: widget.attachmentPathResolver,
            onOpen: widget.onOpenAttachment,
          ),
        ),
      if (peek != null && (peek.headline.isNotEmpty || peek.preview.isNotEmpty))
        _buildCollapsedLivePeek(peek, isLiveToolCard: isLiveToolCard),
      DisclosureReveal(
        open: effectiveOpen,
        reduceMotionOverride: widget.reduceMotionOverride,
        childBuilder: (_) =>
            (_hasPendingApproval
                    ? BistreSpacing.only(t: 8, b: 2)
                    : BistreSpacing.only(s: 6, t: 4, b: 4))
                .pad(
                  hasTools
                      ? _buildExpandedToolRail(
                          _allSteps(),
                          isLiveToolCard: isLiveToolCard,
                        )
                      : _buildDirectThoughtBody(),
                ),
      ),
    ]);
    final approvalAccent = _hasDestructiveApproval
        ? _t.statusErr
        : _t.accentWax;
    final approvalHairline = _t.reducedEffects
        ? approvalAccent
        : _t.borderHairline;
    final isThoughtOnly = !hasTools && !_hasPendingApproval && !isLiveToolCard;
    final thoughtFill = _t.reducedEffects
        ? _t.bgSurface
        : BistreHsv.blendOver(
            _t.bgSurface.withValues(alpha: _t.isDark ? 0.50 : 0.44),
            _t.bgCanvas,
          );
    final thoughtBorder = _t.reducedEffects
        ? _t.borderControl
        : _t.borderHairline;
    return BistreSpacing.only(b: BistreSpacing.s8).pad(
      _hasPendingApproval
          ? DecoratedBox(
              decoration: BoxDecoration(
                color: _t.bgElevated,
                borderRadius: BistreRadius.card,
                border: Border.all(color: approvalHairline),
              ),
              child: BistreSpacing.steb(14, 12, 14, 12).pad(bodyCol),
            )
          : isLiveToolCard
          ? ClipRRect(
              borderRadius: BistreRadius.card,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: _t.isDark
                      ? _t.bgSurface.withValues(alpha: 0.45)
                      : _t.bgElevated.withValues(alpha: 0.58),
                  borderRadius: BistreRadius.card,
                  border: Border.all(color: thoughtBorder),
                ),
                child: bistreColumn([
                  LiveHairlineActivityRule(
                    active: true,
                    color: _t.accentBrass,
                    height: 1.5,
                    reduceMotionOverride: widget.reduceMotionOverride,
                  ),
                  BistreSpacing.steb(10, 6, 10, 6).pad(bodyCol),
                ]),
              ),
            )
          : isThoughtOnly
          ? DecoratedBox(
              decoration: BoxDecoration(
                color: thoughtFill,
                borderRadius: BistreRadius.card,
                border: Border.all(color: thoughtBorder),
              ),
              child: BistreSpacing.xy(12, 8).pad(bodyCol),
            )
          : bodyCol,
    );
  }

  Widget _buildTrigger(
    String label,
    String durationLabel,
    bool open, {
    required bool hasTools,
    required bool hasFailedTool,
    bool isLiveToolCard = false,
  }) {
    final hasLiveStatus = widget.isStreaming && widget.liveStatusWidget != null;
    Widget metaText(
      String text, {
      Color? color,
      int flex = 1,
      TextDirection? textDirection,
    }) => Flexible(
      flex: flex,
      child: InkText.caption(
        text,
        color: color,
        singleLine: true,
        tabularFigures: true,
        textDirection: textDirection,
      ),
    );
    final Widget statusGlyph;
    if (isLiveToolCard) {
      statusGlyph = StreamingPulseDot(
        color: _t.accentBrass,
        size: 7,
        reduceMotionOverride: widget.reduceMotionOverride || _t.reducedEffects,
      );
    } else if (widget.isStreaming) {
      statusGlyph = bistreDot(_t.accentBrass, 6);
    } else if (hasFailedTool) {
      statusGlyph = BistreUiIcon.info.glyph(12, _t.statusErr);
    } else if (hasTools) {
      statusGlyph = BistreUiIcon.check.glyph(12, _t.statusOk);
    } else {
      statusGlyph = BistreUiIcon.think.glyph(12, _t.accentBrass);
    }
    final labelColor = hasFailedTool
        ? _t.statusErr
        : (isLiveToolCard ? _t.inkPrimary : _t.inkSecondary);
    final row = ActivityRowTap(
      semanticsLabel: label,
      expanded: open,
      onPressed: _hasPendingApproval ? null : () => _setExpanded(!open),
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: BistreSpacing.symV(isLiveToolCard ? 2 : 4).pad(
          bistreRow([
            if (_hasPendingApproval) ...[
              BistreUiIcon.shield.glyph(
                14,
                _hasDestructiveApproval ? _t.statusErr : _t.accentWax,
              ),
              const SizedBox(width: 8),
            ] else ...[
              BistreSpacing.only(e: 6).pad(statusGlyph),
            ],
            _hasPendingApproval
                ? Flexible(
                    flex: 2,
                    child: InkText.label(
                      label,
                      color: _t.inkPrimary,
                      singleLine: true,
                    ),
                  )
                : metaText(label, color: labelColor, flex: 2),
            if (hasLiveStatus) ...[
              const SizedBox(width: 8),
              widget.liveStatusWidget!.flexible,
            ] else if (durationLabel.isNotEmpty) ...[
              const SizedBox(width: 8),
              metaText(durationLabel, textDirection: TextDirection.ltr),
            ],
            if (widget.hasSignature) ...[
              const SizedBox(width: 6),
              BistreUiIcon.shield.glyph(11, _t.inkMuted),
              const SizedBox(width: 3),
              metaText(_l.t(L10nKey.chatPeekSignatureVerified)),
            ],
            if (!_hasPendingApproval) ...[
              const SizedBox(width: 6),
              VSyncDisclosureChevron(
                open: open,
                vertical: true,
                size: 11,
                color: open ? _t.inkSecondary : _t.inkMuted,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ],
          ], max: true),
        ),
      ),
    );
    if (!_hasPendingApproval || hasLiveStatus) return row;
    return Semantics(
      liveRegion: true,
      label: _l.t(L10nKey.studioRunStatusWaitingApproval),
      child: row,
    );
  }

  Widget _buildCollapsedLivePeek(
    LiveAgentPeekInfo peek, {
    bool isLiveToolCard = false,
  }) {
    final headline = peek.activeToolName != null
        ? humanToolName(peek.activeToolName!, _l)
        : peek.headline;
    final bodyMarkdown = peek.preview.isNotEmpty
        ? peek.preview
        : (!peek.isToolActive ? headline : '');
    final fadeBase = isLiveToolCard
        ? (_t.isDark ? _t.bgSurface : _t.bgElevated)
        : (widget.peekFadeColor ?? _t.bgCanvas);
    if (peek.isToolActive && isLiveToolCard) {
      final icon = toolIconFor(peek.activeToolName ?? '');
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: _t.reducedEffects ? _t.borderControl : _t.borderHairline,
            ),
          ),
        ),
        child: BistreSpacing.only(t: 7).pad(
          bistreColumn([
            if (headline.isNotEmpty)
              bistreRow(
                [
                  icon.glyph(13, _t.accentBrass),
                  InkText.label(
                    headline,
                    color: _t.inkPrimary,
                    singleLine: true,
                  ).exp,
                ],
                spacing: 8,
                max: true,
              ),
            if (bodyMarkdown.isNotEmpty)
              BistreSpacing.only(t: 6).pad(
                ClipRect(
                  child: Stack(
                    children: [
                      SingleChildScrollView(
                        reverse: true,
                        physics: const NeverScrollableScrollPhysics(),
                        child: _resolvePeekMarkdownView(bodyMarkdown),
                      ),
                      Positioned.fill(
                        child: IgnorePointer(
                          child: CustomPaint(
                            painter: TopPeekFadePainter(fadeBase),
                          ),
                        ),
                      ),
                    ],
                  ),
                ).constrain(maxHeight: 120),
              ),
          ], start: true),
        ),
      );
    }
    return BistreSpacing.steb(6, 4, 0, 4).pad(
      _startBorderBox(
        _t.reducedEffects
            ? _t.borderControl
            : _t.accentBrass.withValues(alpha: 0.55),
        1.0,
        10,
        bistreColumn([
          if (peek.isToolActive && headline.isNotEmpty)
            BistreSpacing.only(b: 4).pad(
              InkText.caption(headline, color: _t.inkPrimary, singleLine: true),
            ),
          if (bodyMarkdown.isNotEmpty)
            ClipRect(
              child: Stack(
                children: [
                  SingleChildScrollView(
                    reverse: true,
                    physics: const NeverScrollableScrollPhysics(),
                    child: _resolvePeekMarkdownView(bodyMarkdown),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(painter: TopPeekFadePainter(fadeBase)),
                    ),
                  ),
                ],
              ),
            ).constrain(maxHeight: 128),
        ], start: true),
      ),
    );
  }

  Widget _startBorderBox(
    Color color,
    double width,
    double startPad,
    Widget child,
  ) => DecoratedBox(
    decoration: BoxDecoration(
      border: BorderDirectional(
        start: BorderSide(color: color, width: width),
      ),
    ),
    child: BistreSpacing.only(s: startPad).pad(child),
  );

  Widget _railBody(Widget child, {Color? accent}) => _startBorderBox(
    accent ?? (_t.reducedEffects ? _t.borderControl : _t.borderHairline),
    1.0,
    isPhoneWidth(context) ? 10.0 : 14.0,
    child,
  );

  Widget _collapseBtn() => EngravedButton(
    label: _l.t(L10nKey.chatCollapse),
    compact: true,
    borderless: true,
    onPressed: () => _setExpanded(false),
  );

  Widget _buildDirectThoughtBody() {
    UnifiedThinkingToolDrawer.debugBodyBuildCount++;
    final rope = widget.liveThinkingRope;
    final useRopeStream =
        widget.isStreaming &&
        rope != null &&
        widget.liveThinkingStreamId != null &&
        !widget.steps.any(
          (s) => s is ThoughtTimelineStep && s.text.trim().isNotEmpty,
        );
    final merged = useRopeStream
        ? ''
        : _allSteps()
              .whereType<ThoughtTimelineStep>()
              .map((t) => t.text.trim())
              .where((t) => t.isNotEmpty)
              .join('\n\n');
    final showBottomCollapse =
        (useRopeStream ? rope.length : merged.length) > 600;
    return BistreSpacing.only(t: 4).pad(
      bistreColumn([
        MarkdownFolioView(
          markdown: merged,
          streamRope: useRopeStream ? rope : null,
          streamId: useRopeStream
              ? (widget.liveThinkingStreamId!, 'thinking')
              : null,
          streamVersion: useRopeStream ? widget.liveThinkingVersion : 0,
          onCopyCode: widget.onCopyCode,
          onOpenLink: widget.onOpenLink,
          renderMath: widget.renderMath,
          foldCodeBlocks: widget.foldCodeBlocks,
          compact: true,
          isStreaming: widget.isStreaming,
        ),
        if (widget.onQuoteThinking != null || showBottomCollapse)
          BistreSpacing.only(t: 4).pad(
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 6,
              children: [
                if (showBottomCollapse) _collapseBtn(),
                if (widget.onQuoteThinking case final onQuote?)
                  BistreIconButton(
                    icon: BistreUiIcon.reply,
                    size: 12,
                    dimension: 26,
                    semanticsLabel: _l.t(L10nKey.chatActionReply),
                    onPressed: () =>
                        onQuote(useRopeStream ? rope.text.trim() : merged),
                  ),
              ],
            ),
          ),
      ]),
    );
  }

  Widget _buildExpandedToolRail(
    List<TurnTimelineStep> all, {
    bool isLiveToolCard = false,
  }) {
    UnifiedThinkingToolDrawer.debugBodyBuildCount++;
    final cap = widget.isStreaming ? 12 : 24;
    final hidden = !_showAllSteps && all.length > cap ? all.length - cap : 0;
    final visible = hidden > 0 ? all.sublist(hidden) : all;

    final rows = <Widget>[
      if (hidden > 0)
        bistreRow([
          InkText.caption(_l.t(L10nKey.chatPeekHiddenSteps, {'count': hidden}))
              .exp,
          EngravedButton(
            label: _l.t(L10nKey.chatPeekShowAllSteps),
            compact: true,
            borderless: true,
            onPressed: () => setState(() => _showAllSteps = true),
          ),
        ], max: true),
    ];

    bool isSkill(String n) => n.toLowerCase() == 'skill_load';
    var i = 0;
    while (i < visible.length) {
      final step = visible[i];
      // Merge adjacent ThoughtTimelineSteps into one collapsible `Thought Xs` row (no #N).
      if (step is ThoughtTimelineStep) {
        final texts = <String>[];
        var durMs = 0, j = i;
        for (; j < visible.length && visible[j] is ThoughtTimelineStep; j++) {
          final t = visible[j] as ThoughtTimelineStep;
          if (t.text.trim().isNotEmpty) texts.add(t.text.trim());
          durMs += t.durationMs;
        }
        if (texts.isNotEmpty) {
          rows.add(
            CollapsibleThoughtRow(
              key: ValueKey(step.id),
              text: texts.join('\n\n'),
              durationMs: durMs,
              initiallyOpen: !widget.autoCollapse,
              renderMath: widget.renderMath,
              foldCodeBlocks: widget.foldCodeBlocks,
              reduceMotionOverride: widget.reduceMotionOverride,
              onCopyCode: widget.onCopyCode,
              onQuote: widget.onQuoteThinking,
              onOpenLink: widget.onOpenLink,
            ),
          );
        }
        i = j;
        continue;
      }

      final toolStep = step as ToolTimelineStep;

      // Group 2+ consecutive completed Reads or skill loads into one expandable row.
      final readGroup = takeCompletedToolGroup(visible, i, isReadTool);
      final isReads = readGroup.length >= 2;
      final groupEntries = isReads
          ? readGroup
          : takeCompletedToolGroup(visible, i, isSkill);
      if (groupEntries.length >= 2) {
        rows.add(
          GroupedActionRow(
            key: ValueKey(
              '${isReads ? 'reads' : 'skills'}:${groupEntries.first.id}:${groupEntries.length}',
            ),
            icon: isReads ? BistreUiIcon.document : BistreUiIcon.bookOpen,
            label: _l.t(
              isReads
                  ? L10nKey.chatPeekQuietReadCount
                  : L10nKey.toolNameLoadedSkillsCount,
              {'count': groupEntries.length},
            ),
            entries: groupEntries,
            reduceMotionOverride: widget.reduceMotionOverride,
            onOpenLink: widget.onOpenLink,
            onRewindCheckpoint: widget.onRewindCheckpoint,
          ),
        );
        i += groupEntries.length;
        continue;
      }

      rows.add(
        ToolTimelineRow(
          key: ValueKey(toolStep.entry.id),
          entry: toolStep.entry,
          isActiveApproval:
              toolStep.entry.status == 'awaiting_approval' &&
              !rows.any((w) => w is ToolTimelineRow && w.isActiveApproval),
          suppressApprovalHeader:
              all.length == 1 && toolStep.entry.status == 'awaiting_approval',
          reduceMotionOverride: widget.reduceMotionOverride,
          onToolApproval: widget.onToolApproval,
          onApproveOnce: widget.onApproveOnce,
          onApproveChat: widget.onApproveChat,
          onDeny: widget.onDeny,
          onStop: widget.onStop,
          onRewindCheckpoint: widget.onRewindCheckpoint,
          onOpenLink: widget.onOpenLink,
        ),
      );
      i++;
    }

    final content = bistreColumn([
      for (var k = 0; k < rows.length; k++) ...[
        if (k > 0) const FolioDivider(),
        rows[k],
      ],
      if (rows.length > 4 && !_hasPendingApproval)
        _collapseBtn().align(AlignmentDirectional.centerEnd),
    ], spacing: 6);
    return _hasPendingApproval
        ? content
        : _railBody(content, accent: isLiveToolCard ? _t.accentBrass : null);
  }
}
