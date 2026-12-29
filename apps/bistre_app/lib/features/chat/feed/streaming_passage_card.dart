import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../settings/shared/settings_helpers.dart' show providerLabIcon;
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/live_turn_notifier.dart'
    show LiveTurn, LiveTurnNotifier;
import '../markdown/markdown_folio_view.dart';
import '../timeline/live_run_status_bar.dart';
import '../timeline/tool_approval_controls.dart' show ToolApprovalResponder;
import '../timeline/tool_timeline_view.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';

/// Builds the live streaming assistant passage card with a narrow
/// [LiveTurnNotifier] scope and localized [RepaintBoundary].
Widget buildStreamingPassageCard(
  BuildContext context, {
  required FolioController controller,
  required String assistantName,
  required EngineProvider? provider,
  required String modelId,
  List<TurnTimelineStep> committedSteps = const [],
  int committedDurationMs = 0,
  bool hasSignature = false,
  List<ToolActivityEntry> toolActivities = const [],
  UiDisplayPrefs prefs = const UiDisplayPrefs(),
  required bool reduceMotionOverride,
  required ValueChanged<String> onCopyCode,
  ValueChanged<String>? onOpenLink,
  ValueChanged<String>? onQuoteThinking,
  ToolApprovalResponder? onToolApproval,
  ValueChanged<String>? onRewindCheckpoint,
}) {
  final theme = BistreTheme.of(context);
  final phone = isPhoneWidth(context);
  final combinedSteps = <TurnTimelineStep>[
    ...committedSteps,
    for (final e in toolActivities)
      if (prefs.showToolCards || e.status == 'awaiting_approval')
        ToolTimelineStep(entry: e),
  ];
  final staticHeaderPrefix = bistreRow([
    if (prefs.showModelIcon)
      providerLabIcon(provider, modelId: modelId, size: 16),
    Text(
      assistantName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: BistreTypography.labelStrong(
        theme.inkPrimary,
        config: theme.typography,
        isRtl: Directionality.maybeOf(context) == TextDirection.rtl,
      ),
    ).flexible,
    FolioStreamingCursor(reduceMotionOverride: reduceMotionOverride),
  ], spacing: BistreSpacing.s8);
  final staticHeaderRow = bistreRow(
    [
      Flexible(flex: 0, child: staticHeaderPrefix),
      InlineLiveRunStatus(controller: controller).exp,
    ],
    spacing: BistreSpacing.s12,
    max: true,
  );
  final liveStatusWidget = InlineLiveRunStatus(
    controller: controller,
    compactMetaOnly: true,
  );
  return RepaintBoundary(
    child: Semantics(
      container: true,
      child: _StreamingPassageHost(
        liveTurn: controller.liveTurn,
        showThinkingCards: prefs.showThinkingCards,
        builder: (context, turn, hasText, hasLiveThinking, thinkingVersion) {
          final liveThinkingRope = hasLiveThinking ? turn?.thinkingRope : null;
          final liveThinking = hasLiveThinking && liveThinkingRope == null
              ? (turn?.thinking ?? '')
              : '';
          final hasActivity = combinedSteps.isNotEmpty || hasLiveThinking;
          final rawHeaderRow = hasActivity
              ? Row(children: [staticHeaderPrefix.flexible])
              : staticHeaderRow;
          final headerRow = phone
              ? rawHeaderRow
              : ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 28),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: rawHeaderRow,
                  ),
                );
          final contentChildren = <Widget>[
            if (hasActivity)
              UnifiedThinkingToolDrawer(
                steps: combinedSteps,
                liveThinking: liveThinking,
                liveThinkingRope: liveThinkingRope,
                liveThinkingVersion: thinkingVersion,
                liveThinkingStreamId: hasLiveThinking ? turn?.nodeId : null,
                totalDurationMs: committedDurationMs,
                isStreaming: true,
                hasSignature: hasSignature,
                autoCollapse: prefs.autoCollapseThinking,
                renderMath: prefs.renderMathFormulas,
                foldCodeBlocks: prefs.autoCollapseCodeBlocks,
                reduceMotionOverride: reduceMotionOverride,
                liveStatusWidget: liveStatusWidget,
                peekFadeColor: theme.bgCanvas,
                onCopyCode: onCopyCode,
                onQuoteThinking: onQuoteThinking,
                onToolApproval: onToolApproval,
                onRewindCheckpoint: onRewindCheckpoint,
                onOpenLink: onOpenLink ?? controller.openLink,
                onOpenAttachment:
                    controller.threadTransferController.openSentAttachment,
                attachmentPathResolver:
                    controller.threadTransferController.sentAttachmentPath,
              ),
            if (hasText)
              MarkdownFolioView(
                markdown: '',
                streamId: turn?.nodeId,
                liveTurnListenable: controller.liveTurn,
                onCopyCode: onCopyCode,
                onOpenLink: onOpenLink ?? controller.openLink,
                renderMath: prefs.renderMathFormulas,
                foldCodeBlocks: prefs.autoCollapseCodeBlocks,
                isStreaming: true,
              ),
          ];
          final body = contentChildren.isEmpty
              ? null
              : bistreColumn(contentChildren, max: true);
          return BistreSpacing.only(
            t: 14,
            b: 20,
          ).pad(bistreColumn([headerRow, ?body], spacing: 10));
        },
      ),
    ),
  );
}

class _StreamingPassageHost extends StatefulWidget {
  const _StreamingPassageHost({
    required this.liveTurn,
    required this.showThinkingCards,
    required this.builder,
  });

  final LiveTurnNotifier liveTurn;
  final bool showThinkingCards;
  final Widget Function(
    BuildContext context,
    LiveTurn? turn,
    bool hasText,
    bool hasLiveThinking,
    int thinkingVersion,
  )
  builder;

  @override
  State<_StreamingPassageHost> createState() => _StreamingPassageHostState();
}

class _StreamingPassageHostState extends State<_StreamingPassageHost> {
  bool _hasText = false, _hasLiveThinking = false;
  int _thinkingVersion = 0;
  String? _nodeId;

  @override
  void initState() {
    super.initState();
    _capture();
    widget.liveTurn.addListener(_onTick);
  }

  @override
  void didUpdateWidget(covariant _StreamingPassageHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.liveTurn != widget.liveTurn) {
      oldWidget.liveTurn.removeListener(_onTick);
      widget.liveTurn.addListener(_onTick);
    }
    _capture();
  }

  @override
  void dispose() {
    widget.liveTurn.removeListener(_onTick);
    super.dispose();
  }

  bool _capture() {
    final turn = widget.liveTurn.value;
    final nextText = turn?.hasText ?? false;
    final nextThink = widget.showThinkingCards && (turn?.hasThinking ?? false);
    final nextThinkVer = nextThink ? turn!.thinkingVersion : 0;
    final nextId = turn?.nodeId;
    final changed =
        nextText != _hasText ||
        nextThink != _hasLiveThinking ||
        nextThinkVer != _thinkingVersion ||
        nextId != _nodeId;
    _hasText = nextText;
    _hasLiveThinking = nextThink;
    _thinkingVersion = nextThinkVer;
    _nodeId = nextId;
    return changed;
  }

  void _onTick() {
    if (_capture() && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => widget.builder(
    context,
    widget.liveTurn.value,
    _hasText,
    _hasLiveThinking,
    _thinkingVersion,
  );
}
