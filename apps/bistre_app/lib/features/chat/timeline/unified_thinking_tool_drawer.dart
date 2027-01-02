import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart'
    show StreamingPulseDot;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show
        Folio3DBevelOverlay,
        folioBorderColor,
        folioCardPressedShadows,
        folioCardSurfaceGradient,
        folioKeycapShadows,
        satinBronzeOrbGradient;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_helpers.dart';
import 'activity_timeline_rows.dart';
import 'disclosure_activity_rows.dart' show ToolResultImages;
import 'thinking_tool_drawer_body.dart';
import 'tool_approval_preview.dart' show ToolApprovalRiskLevel;
import 'turn_timeline.dart';

export 'disclosure_activity_rows.dart' show ToolResultImages;

/// Borderless Thinking and Tool activity timeline (ADR-0022).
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

  @visibleForTesting
  static int debugHeaderComputeCount = 0;

  @visibleForTesting
  static int debugPeekComputeCount = 0;

  @override
  State<UnifiedThinkingToolDrawer> createState() =>
      _UnifiedThinkingToolDrawerState();
}

class _UnifiedThinkingToolDrawerState extends State<UnifiedThinkingToolDrawer> {
  static const Duration _kCollapsedPeekInterval = Duration(milliseconds: 96);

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
  Duration? _lastPeekFrameStamp;

  bool get _hasLiveThinking =>
      (widget.liveThinkingRope?.isNotEmpty ?? false) ||
      widget.liveThinking.trim().isNotEmpty;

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
        timelineStepsEquivalent(_headerSteps, widget.steps)) {
      return _cachedHeader!;
    }
    _headerSteps = widget.steps;
    _headerKey = key;
    UnifiedThinkingToolDrawer.debugHeaderComputeCount++;
    return _cachedHeader = consequenceHeaderLabel(
      steps: widget.steps,
      totalDurationMs: durMs,
      isStreaming: widget.isStreaming,
      l10n: _l,
    );
  }

  LiveAgentPeekInfo _resolvePeek({required bool hasActiveTool}) {
    final rope = widget.liveThinkingRope;
    final key = rope != null
        ? (widget.liveThinkingStreamId, widget.liveThinkingVersion, rope.length)
        : widget.liveThinking;
    final stepsSame = timelineStepsEquivalent(_peekSteps, widget.steps);
    if (_cachedPeek != null && _peekKey == key && stepsSame) {
      return _cachedPeek!;
    }
    final frameStamp = SchedulerBinding.instance.currentFrameTimeStamp;
    if (widget.isStreaming &&
        !hasActiveTool &&
        stepsSame &&
        _cachedPeek != null &&
        (_cachedPeek!.headline.isNotEmpty || _cachedPeek!.preview.isNotEmpty) &&
        _lastPeekFrameStamp != null &&
        frameStamp > _lastPeekFrameStamp! &&
        frameStamp - _lastPeekFrameStamp! < _kCollapsedPeekInterval) {
      return _cachedPeek!;
    }
    _peekSteps = widget.steps;
    _peekKey = key;
    _lastPeekFrameStamp = frameStamp;
    UnifiedThinkingToolDrawer.debugPeekComputeCount++;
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
    final scan = scanTimelineSteps(
      widget.steps,
      isStreaming: widget.isStreaming,
    );
    final pendingRisk = scan.pendingRisk;
    final hasPendingApproval = pendingRisk != null;
    final effectiveOpen = _expanded || hasPendingApproval;
    final toolCount = scan.toolCount, hasTools = toolCount > 0;
    final images = scan.images;
    final durMs = _effectiveDurationMs;
    final headerLabel = _resolveHeaderLabel(toolCount, durMs);
    final durLabel = [
      if (!effectiveOpen && toolCount >= 2)
        _l.t(L10nKey.chatActivityActionsCount, {'count': toolCount}),
      if ((hasTools || widget.isStreaming) && durMs >= 100)
        _l.formatDuration(durMs, subSecondDecimals: true),
    ].join(', ');
    final hasRunningTool = scan.hasRunningTool;
    final hasFailedTool = scan.hasFailedTool;
    final peek = widget.isStreaming && !effectiveOpen
        ? _resolvePeek(hasActiveTool: hasRunningTool || hasPendingApproval)
        : null;

    final bodyCol = bistreColumn([
      _buildTrigger(
        headerLabel,
        durLabel,
        effectiveOpen,
        pendingRisk: pendingRisk,
        hasTools: hasTools,
        hasFailedTool: hasFailedTool,
        isLiveToolCard: hasRunningTool,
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
        buildDrawerCollapsedLivePeek(
          _t,
          _l,
          peek,
          _resolvePeekMarkdownView,
          isLiveToolCard: hasRunningTool,
          peekFadeColor: widget.peekFadeColor,
        ),
      DisclosureReveal(
        open: effectiveOpen,
        reduceMotionOverride: widget.reduceMotionOverride,
        childBuilder: (ctx) {
          UnifiedThinkingToolDrawer.debugBodyBuildCount++;
          final pad = hasPendingApproval
              ? BistreSpacing.only(t: 8, b: 2)
              : BistreSpacing.only(s: 6, t: 4, b: 4);
          final streamLiveRope =
              widget.isStreaming &&
              widget.liveThinkingRope != null &&
              widget.liveThinkingRope!.isNotEmpty &&
              widget.liveThinkingStreamId != null;
          return pad.pad(
            hasTools
                ? buildDrawerExpandedToolRail(
                    ctx,
                    widget,
                    _t,
                    _l,
                    streamLiveRope ? widget.steps : _allSteps(),
                    liveRope: streamLiveRope ? widget.liveThinkingRope : null,
                    showAllSteps: _showAllSteps,
                    hasPendingApproval: hasPendingApproval,
                    isLiveToolCard: hasRunningTool,
                    onShowAllSteps: () => setState(() => _showAllSteps = true),
                    onCollapse: () => _setExpanded(false),
                  )
                : buildDrawerDirectThoughtBody(
                    widget,
                    _l,
                    _allSteps,
                    () => _setExpanded(false),
                  ),
          );
        },
      ),
    ]);

    return Align(
      alignment: AlignmentDirectional.topCenter,
      heightFactor: 1.0,
      child: BistreSpacing.only(b: BistreSpacing.s8).pad(
        frameDrawerSurface(
          _t,
          bodyCol,
          hasTools: hasTools,
          pendingApprovalRisk: pendingRisk,
          isLiveToolCard: hasRunningTool,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
      ),
    );
  }

  Widget _buildTrigger(
    String label,
    String durationLabel,
    bool open, {
    required ToolApprovalRiskLevel? pendingRisk,
    required bool hasTools,
    required bool hasFailedTool,
    bool isLiveToolCard = false,
  }) {
    final hasLiveStatus = widget.isStreaming && widget.liveStatusWidget != null;
    final approvalAccent = switch (pendingRisk) {
      ToolApprovalRiskLevel.destructive => _t.statusErr,
      ToolApprovalRiskLevel.workspaceWrite => _t.statusWarn,
      ToolApprovalRiskLevel.standard => _t.accentWax,
      null => _t.accentBrass,
    };
    final Widget glyph = pendingRisk != null
        ? BistreUiIcon.shield.glyph(14, approvalAccent)
        : isLiveToolCard
        ? StreamingPulseDot(
            color: _t.accentBrass,
            size: 7,
            reduceMotionOverride:
                widget.reduceMotionOverride || _t.reducedEffects,
          )
        : widget.isStreaming
        ? bistreDot(_t.accentBrass, 6)
        : hasFailedTool
        ? BistreUiIcon.info.glyph(12, _t.statusErr)
        : hasTools
        ? BistreUiIcon.check.glyph(12, _t.statusOk)
        : DecoratedBox(
            decoration: BoxDecoration(
              color: _t.reducedEffects
                  ? _t.bgSurface
                  : _t.accentBrass.withValues(alpha: _t.isDark ? 0.28 : 0.20),
              shape: BoxShape.circle,
            ),
            child: SizedBox.square(
              dimension: 13,
              child: Center(
                child: SizedBox.square(
                  dimension: 6,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _t.reducedEffects ? _t.accentBrass : null,
                      gradient: satinBronzeOrbGradient(
                        _t,
                        baseColor: _t.accentBrass,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
    final labelColor = hasFailedTool
        ? _t.statusErr
        : (isLiveToolCard ? _t.inkPrimary : _t.inkSecondary);
    final isWarmPill = pendingRisk == null && !isLiveToolCard && !hasTools;
    final pillFill = _t.reducedEffects
        ? _t.bgSurface
        : (_t.isDark
              ? _t.recessedSurfaceOn(_t.bgCanvas, darkDepth: 0.34)
              : BistreHsv.blendOver(
                  _t.bgSurface.withValues(alpha: 0.62),
                  _t.bgCanvas,
                ));
    final pillBorder = _t.reducedEffects ? _t.borderControl : _t.borderHairline;
    final pillContent = bistreRow(
      [
        pendingRisk != null ? BistreSpacing.only(e: 2).pad(glyph) : glyph,
        if (pendingRisk != null)
          Flexible(
            child: InkText.label(label, color: _t.inkPrimary, singleLine: true),
          )
        else
          Flexible(
            child: InkText.caption(
              label,
              color: isWarmPill ? _t.inkPrimary : labelColor,
              fontWeight: isWarmPill ? FontWeight.w500 : FontWeight.w400,
              singleLine: true,
              tabularFigures: true,
            ),
          ),
        if (hasLiveStatus)
          BistreSpacing.only(s: 2).pad(widget.liveStatusWidget!).flexible
        else if (durationLabel.isNotEmpty)
          Flexible(
            child: BistreSpacing.only(s: 2).pad(
              InkText.caption(
                durationLabel,
                singleLine: true,
                tabularFigures: true,
                textDirection: TextDirection.ltr,
              ),
            ),
          ),
        if (pendingRisk == null)
          VSyncDisclosureChevron(
            open: open,
            vertical: true,
            size: 11,
            color: open ? _t.inkSecondary : _t.inkMuted,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        if (!isWarmPill) const Spacer(),
      ],
      spacing: 6,
      max: !isWarmPill,
    );
    final Widget row = isWarmPill
        ? Align(
            alignment: AlignmentDirectional.centerStart,
            child: AdaptiveTapTarget(
              compact: true,
              child: BistreInteractive(
                semanticsLabel: label,
                expanded: open,
                pressScale: 0.982,
                hoverScale: 1.008,
                onTap: () => _setExpanded(!open),
                stateBuilder: (_, hovered, _, pressed) {
                  final faceBase = oklchSurfaceState(
                    _t.isDark ? _t.bgElevated : pillFill,
                    _t,
                    hovered: hovered,
                    pressed: pressed,
                  );
                  final border = hovered || open
                      ? (_t.reducedEffects
                            ? _t.borderControl
                            : BistreHsv.blendOver(
                                _t.accentBrass.withValues(
                                  alpha: _t.isDark ? 0.34 : 0.24,
                                ),
                                folioBorderColor(_t),
                              ))
                      : pillBorder;
                  return DecoratedBox(
                    decoration: BoxDecoration(
                      color: _t.reducedEffects ? faceBase : null,
                      gradient: folioCardSurfaceGradient(_t, base: faceBase),
                      borderRadius: BistreRadius.control,
                      border: Border.all(color: border),
                      boxShadow: _t.reducedEffects
                          ? null
                          : (pressed
                                ? folioCardPressedShadows(_t)
                                : folioKeycapShadows(_t)),
                    ),
                    child: ClipRRect(
                      borderRadius: BistreRadius.control,
                      child: Folio3DBevelOverlay(
                        radius: BistreRadius.control,
                        child: BistreSpacing.xy(10, 4.5).pad(pillContent),
                      ),
                    ),
                  );
                },
              ),
            ),
          )
        : ActivityRowTap(
            semanticsLabel: label,
            expanded: open,
            onPressed: pendingRisk != null ? null : () => _setExpanded(!open),
            child: PressFeedback(
              pressScale: kRowPressScale,
              hoverScale: 1,
              child: BistreSpacing.symV(isLiveToolCard ? 2 : 3)
                  .pad(pillContent),
            ),
          );
    if (pendingRisk == null || hasLiveStatus) return row;
    return Semantics(
      liveRegion: true,
      label: _l.t(L10nKey.studioRunStatusWaitingApproval),
      child: row,
    );
  }
}
