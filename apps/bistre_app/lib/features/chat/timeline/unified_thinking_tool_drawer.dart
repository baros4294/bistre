import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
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
import 'tool_timeline_view.dart';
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
  final int liveThinkingVersion;
  final Object? liveThinkingStreamId;
  final int totalDurationMs;
  final bool isStreaming;
  final bool hasSignature;
  final bool autoCollapse;
  final bool renderMath;
  final bool foldCodeBlocks;
  final bool reduceMotionOverride;
  final Widget? liveStatusWidget;
  final Color? peekFadeColor;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuoteThinking;
  final FutureOr<void> Function(String)? onApproveOnce;
  final FutureOr<void> Function(String)? onApproveChat;
  final FutureOr<void> Function(String)? onDeny;
  final FutureOr<void> Function(String)? onStop;
  final ValueChanged<String>? onRewindCheckpoint;
  final ValueChanged<String>? onOpenLink;
  final ValueChanged<EngineNodeAttachment>? onOpenAttachment;
  final String Function(EngineNodeAttachment)? attachmentPathResolver;

  @visibleForTesting
  static int debugBodyBuildCount = 0;

  @override
  State<UnifiedThinkingToolDrawer> createState() =>
      _UnifiedThinkingToolDrawerState();
}

class _UnifiedThinkingToolDrawerState extends State<UnifiedThinkingToolDrawer> {
  late bool _expanded = widget.isStreaming
      ? false
      : !widget.autoCollapse && (widget.steps.isNotEmpty || _hasLiveThinking);
  bool _userToggled = false;
  bool _showAllSteps = false;
  List<TurnTimelineStep>? _headerSteps;
  Object? _headerKey;
  String? _cachedHeader;
  List<TurnTimelineStep>? _peekSteps;
  Object? _peekKey;
  LiveAgentPeekInfo? _cachedPeek;
  Object? _peekViewKey;
  Widget? _cachedPeekView;

  bool get _hasLiveThinking =>
      (widget.liveThinkingRope?.isNotEmpty ?? false) ||
      widget.liveThinking.trim().isNotEmpty;

  bool get _hasPendingApproval => widget.steps.any(
    (s) => s is ToolTimelineStep && s.entry.status == 'awaiting_approval',
  );

  void _handleCopyCode(String code) => widget.onCopyCode(code);
  void _handleOpenLink(String url) => widget.onOpenLink?.call(url);

  Widget _resolvePeekMarkdownView(String bodyMarkdown) {
    final key = (bodyMarkdown, widget.renderMath, widget.onOpenLink != null);
    if (_cachedPeekView != null && _peekViewKey == key) return _cachedPeekView!;
    _peekViewKey = key;
    return _cachedPeekView = MarkdownFolioView(
      markdown: bodyMarkdown,
      onCopyCode: _handleCopyCode,
      onOpenLink: widget.onOpenLink == null ? null : _handleOpenLink,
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

  String _resolveHeaderLabel(
    BistreLocalizationController l10n,
    int toolCount,
    int durMs,
  ) {
    final key = (
      widget.isStreaming,
      !widget.isStreaming && toolCount == 0 ? durMs : 0,
      l10n.currentCatalog,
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
      l10n: l10n,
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
    if (oldWidget.isStreaming &&
        !widget.isStreaming &&
        widget.autoCollapse &&
        !_userToggled) {
      _expanded = false;
    } else if (!widget.isStreaming &&
        oldWidget.autoCollapse != widget.autoCollapse &&
        !_userToggled) {
      _expanded = !widget.autoCollapse;
    }
  }

  List<TurnTimelineStep> _allSteps() {
    final cleanLive = (widget.liveThinkingRope?.text ?? widget.liveThinking)
        .trim();
    if (cleanLive.isEmpty) return widget.steps;
    final thoughtCount =
        widget.steps.whereType<ThoughtTimelineStep>().length + 1;
    return <TurnTimelineStep>[
      ...widget.steps,
      ThoughtTimelineStep(
        id: 'live:thought:$thoughtCount',
        index: thoughtCount,
        text: cleanLive,
      ),
    ];
  }

  List<EngineNodeAttachment> _toolImages(List<TurnTimelineStep> all) =>
      <EngineNodeAttachment>[
        for (final s in all)
          if (s is ToolTimelineStep)
            for (final att in s.entry.attachments)
              if (att.mimeType.startsWith('image/')) att,
      ];

  @override
  Widget build(BuildContext context) {
    if (widget.steps.isEmpty && !_hasLiveThinking) {
      return const SizedBox.shrink();
    }

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final effectiveOpen = _expanded || _hasPendingApproval;
    final toolCount = widget.steps.whereType<ToolTimelineStep>().length;
    final hasTools = toolCount > 0;
    final images = _toolImages(widget.steps);

    final durMs = _effectiveDurationMs;
    final headerLabel = _resolveHeaderLabel(l10n, toolCount, durMs);
    final trailingParts = <String>[
      if (!effectiveOpen && toolCount >= 2)
        l10n.t(L10nKey.chatActivityActionsCount, <String, Object?>{
          'count': toolCount,
        }),
      if (hasTools && durMs >= 100)
        l10n.formatDuration(durMs, subSecondDecimals: true),
    ];
    final durLabel = l10n.joinMeta(trailingParts);

    final peek = widget.isStreaming && !effectiveOpen ? _resolvePeek() : null;

    final bodyCol = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildTrigger(
          theme: theme,
          l10n: l10n,
          label: headerLabel,
          durationLabel: durLabel,
          open: effectiveOpen,
        ),
        if (images.isNotEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: 18,
              top: 6,
              bottom: 4,
            ),
            child: ToolResultImages(
              images: images,
              pathResolver: widget.attachmentPathResolver,
              onOpen: widget.onOpenAttachment,
            ),
          ),
        if (peek != null &&
            (peek.headline.isNotEmpty || peek.preview.isNotEmpty))
          _buildCollapsedLivePeek(theme, l10n, peek),
        DisclosureReveal(
          open: effectiveOpen,
          reduceMotionOverride: widget.reduceMotionOverride,
          childBuilder: (_) => Padding(
            padding: const EdgeInsetsDirectional.only(
              start: 6,
              top: 4,
              bottom: 4,
            ),
            child: hasTools
                ? _buildExpandedToolRail(theme, l10n, _allSteps())
                : _buildDirectThoughtBody(theme, l10n),
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
      child: _hasPendingApproval
          ? _startBorderBox(theme.accentWax, 2, 8, bodyCol)
          : bodyCol,
    );
  }

  Widget _buildTrigger({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required String label,
    required String durationLabel,
    required bool open,
  }) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    Widget metaText(String text, {Color? color, int flex = 1}) => Flexible(
      flex: flex,
      child: InkText(
        text,
        role: InkTextRole.captionMeta,
        color: color,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
    void toggle() => setState(() {
      _userToggled = true;
      _expanded = !open;
    });
    final row = ActivityRowTap(
      semanticsLabel: label,
      expanded: open,
      onPressed: _hasPendingApproval ? null : toggle,
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
          child: Row(
            children: [
              AnimatedRotation(
                turns: open ? (isRtl ? -0.25 : 0.25) : 0.0,
                curve: BistreMotion.easeOut,
                duration: BistreMotion.overlayDuration(
                  context,
                  reduceMotionOverride: widget.reduceMotionOverride,
                ),
                child: BistreIcon(
                  BistreUiIcon.chevronEnd,
                  size: 12,
                  color: theme.inkMuted,
                ),
              ),
              const SizedBox(width: 6),
              if (widget.isStreaming)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 6),
                  child: SizedBox.square(
                    dimension: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: _hasPendingApproval
                            ? theme.accentWax
                            : theme.accentBrass,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              metaText(label, color: theme.inkSecondary, flex: 2),
              if (widget.isStreaming && widget.liveStatusWidget != null) ...[
                const SizedBox(width: 8),
                Flexible(child: widget.liveStatusWidget!),
              ] else if (durationLabel.isNotEmpty) ...[
                const SizedBox(width: 8),
                metaText(durationLabel),
              ],
              if (widget.hasSignature) ...[
                const SizedBox(width: 6),
                BistreIcon(
                  BistreUiIcon.shield,
                  size: 11,
                  color: theme.inkMuted,
                ),
                const SizedBox(width: 3),
                metaText(l10n.t(L10nKey.chatPeekSignatureVerified)),
              ],
            ],
          ),
        ),
      ),
    );
    if (!_hasPendingApproval ||
        (widget.isStreaming && widget.liveStatusWidget != null)) {
      return row;
    }
    return Semantics(
      liveRegion: true,
      label: l10n.t(L10nKey.studioRunStatusWaitingApproval),
      child: row,
    );
  }

  Widget _buildCollapsedLivePeek(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    LiveAgentPeekInfo peek,
  ) {
    final headline = peek.activeToolName != null
        ? humanToolName(peek.activeToolName!, l10n)
        : peek.headline;
    final bodyMarkdown = peek.preview.isNotEmpty
        ? peek.preview
        : (!peek.isToolActive ? headline : '');
    final fadeBase = widget.peekFadeColor ?? theme.bgCanvas;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(6, 4, 0, 4),
      child: _startBorderBox(
        theme.accentBrass.withValues(alpha: 0.45),
        1.5,
        10,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (peek.isToolActive && headline.isNotEmpty)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 4),
                child: InkText(
                  headline,
                  role: InkTextRole.captionMeta,
                  color: theme.inkPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (bodyMarkdown.isNotEmpty)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 128),
                child: ClipRect(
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
                ),
              ),
          ],
        ),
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
    child: Padding(
      padding: EdgeInsetsDirectional.only(start: startPad),
      child: child,
    ),
  );

  Widget _railBody(BistreThemeData theme, Widget child) => _startBorderBox(
    theme.borderHairline,
    1,
    isPhoneWidth(context) ? 8.0 : 12.0,
    child,
  );

  Widget _collapseBtn(BistreLocalizationController l10n) => EngravedButton(
    label: l10n.t(L10nKey.chatCollapse),
    compact: true,
    onPressed: () => setState(() {
      _userToggled = true;
      _expanded = false;
    }),
  );

  Widget _buildDirectThoughtBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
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
    return _railBody(
      theme,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (showBottomCollapse) _collapseBtn(l10n),
                  if (widget.onQuoteThinking != null) ...[
                    if (showBottomCollapse) const SizedBox(width: 6),
                    BistreIconButton(
                      icon: BistreUiIcon.reply,
                      size: 12,
                      dimension: 26,
                      semanticsLabel: l10n.t(L10nKey.chatActionReply),
                      onPressed: () => widget.onQuoteThinking!(
                        useRopeStream ? rope.text.trim() : merged,
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildExpandedToolRail(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<TurnTimelineStep> all,
  ) {
    UnifiedThinkingToolDrawer.debugBodyBuildCount++;
    final cap = widget.isStreaming ? 12 : 24;
    final hiddenCount = !_showAllSteps && all.length > cap
        ? all.length - cap
        : 0;
    final visible = hiddenCount > 0 ? all.sublist(hiddenCount) : all;

    final rows = <Widget>[];
    if (hiddenCount > 0) {
      rows.add(
        Row(
          children: [
            Expanded(
              child: InkText(
                l10n.t(L10nKey.chatPeekHiddenSteps, <String, Object?>{
                  'count': hiddenCount,
                }),
                role: InkTextRole.captionMeta,
              ),
            ),
            EngravedButton(
              label: l10n.t(L10nKey.chatPeekShowAllSteps),
              compact: true,
              onPressed: () => setState(() => _showAllSteps = true),
            ),
          ],
        ),
      );
    }

    var i = 0;
    while (i < visible.length) {
      final step = visible[i];
      // Merge adjacent ThoughtTimelineSteps into one collapsible `Thought Xs` row (no #N).
      if (step is ThoughtTimelineStep) {
        final texts = <String>[];
        var durMs = 0;
        var j = i;
        while (j < visible.length && visible[j] is ThoughtTimelineStep) {
          final t = visible[j] as ThoughtTimelineStep;
          if (t.text.trim().isNotEmpty) texts.add(t.text.trim());
          durMs += t.durationMs;
          j++;
        }
        if (texts.isNotEmpty) {
          rows.add(
            CollapsibleThoughtRow(
              key: ValueKey<String>(step.id),
              text: texts.join('\n\n'),
              durationMs: durMs,
              initiallyOpen: !widget.autoCollapse,
              renderMath: widget.renderMath,
              foldCodeBlocks: widget.foldCodeBlocks,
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
      final readGroup = _takeCompletedGroup(visible, i, isReadTool);
      final isReads = readGroup.length >= 2;
      final groupEntries = isReads
          ? readGroup
          : _takeCompletedGroup(
              visible,
              i,
              (name) => name.toLowerCase() == 'skill_load',
            );
      if (groupEntries.length >= 2) {
        rows.add(
          GroupedActionRow(
            key: ValueKey<String>(
              '${isReads ? 'reads' : 'skills'}:${groupEntries.first.id}:${groupEntries.length}',
            ),
            icon: isReads ? BistreUiIcon.document : BistreUiIcon.bookOpen,
            label: l10n.t(
              isReads
                  ? L10nKey.chatPeekQuietReadCount
                  : L10nKey.toolNameLoadedSkillsCount,
              <String, Object?>{'count': groupEntries.length},
            ),
            entries: groupEntries,
            onOpenLink: widget.onOpenLink,
            onRewindCheckpoint: widget.onRewindCheckpoint,
          ),
        );
        i += groupEntries.length;
        continue;
      }

      rows.add(
        ToolTimelineRow(
          key: ValueKey<String>(toolStep.entry.id),
          entry: toolStep.entry,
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

    return _railBody(
      theme,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var k = 0; k < rows.length; k++) ...[
            if (k > 0) const SizedBox(height: 6),
            rows[k],
          ],
          if (rows.length > 4 && !_hasPendingApproval)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 6),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: _collapseBtn(l10n),
              ),
            ),
        ],
      ),
    );
  }

  List<ToolActivityEntry> _takeCompletedGroup(
    List<TurnTimelineStep> steps,
    int start,
    bool Function(String toolName) match,
  ) {
    final group = <ToolActivityEntry>[];
    for (var j = start; j < steps.length; j++) {
      final candidate = steps[j];
      if (candidate is! ToolTimelineStep) break;
      final entry = candidate.entry;
      if (entry.status != 'completed' || !match(entry.toolName)) break;
      group.add(entry);
    }
    return group;
  }
}
