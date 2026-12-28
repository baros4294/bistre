import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shared/settings_helpers.dart' show providerLabIcon;
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/live_turn_notifier.dart'
    show LiveTurn, LiveTurnNotifier;
import '../../subagents/subagent_overlay_coordinator.dart'
    show SubagentActionsScope, buildSubagentWakeupNote;
import '../markdown/markdown_folio_view.dart';
import '../timeline/live_run_status_bar.dart';
import '../timeline/tool_approval_controls.dart' show ToolApprovalResponder;
import '../timeline/tool_timeline_view.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'content_direction.dart';

export 'earlier_messages_button.dart'
    show
        PickerAnchorSlot,
        buildPassageBranchNavigatorPager,
        buildPassageBranchPager,
        buildPassageMenuEntries,
        buildPassageSpeakButton,
        passageActionBuilder,
        regenerateWithModelTrigger;

Widget buildPinnedContextBanner(BuildContext context, VoidCallback onClear) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return BistreSpacing.only(t: 4, b: 6).pad(
    bistreRow(
      [
        const Expanded(child: FolioDivider()),
        const BistreIcon.accent(BistreUiIcon.pinFilled, size: 12),
        InkText.caption(
          l10n.t(L10nKey.chatPinnedContextBanner),
          color: theme.accentBrass,
        ),
        bistreCloseButton(
          l10n.t(L10nKey.threadUnpin),
          onClear,
          size: 11,
          dimension: 24,
        ),
        const Expanded(child: FolioDivider()),
      ],
      spacing: 6,
      max: true,
    ),
  );
}

/// A read-only summary standing in for earlier messages in the conversation history.
class CompactionSummaryCard extends StatelessWidget {
  const CompactionSummaryCard({super.key, this.node, this.content});

  final EngineNode? node;
  final String? content;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final text = content ?? node?.content ?? '';
    return BistreSpacing.symV(10).pad(
      FolioSurface(
        padding: BistreSpacing.steb(14, 12, 14, 12),
        child: bistreColumn([
          BistrePanelHeader(
            title: l10n.t(L10nKey.chatCompactedTitle),
            titleColor: theme.accentBrass,
            leading: const BistreIcon.accent(BistreUiIcon.document, size: 14),
          ),
          InkText.compact(
            text,
            color: theme.inkSecondary,
            textDirection: contentDirection(text),
          ),
        ], spacing: 8),
      ),
    );
  }
}

/// Shared keep-alive inline-edit state for message cards.
mixin InlineEditCardMixin<T extends StatefulWidget>
    on State<T>, AutomaticKeepAliveClientMixin<T> {
  final TextEditingController editCtrl = TextEditingController();
  final FocusNode editFocus = FocusNode();
  bool editing = false, saving = false;

  @override
  bool get wantKeepAlive => editing;

  void setEditing(bool value) {
    setState(() => editing = value);
    updateKeepAlive();
  }

  void beginEdit(String initial) {
    editCtrl.text = initial;
    setEditing(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) editFocus.requestFocus();
    });
  }

  Future<void> runSaveEdit(Future<bool> Function(String text) submit) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      if (await submit(editCtrl.text) && mounted) setEditing(false);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  void dispose() {
    editCtrl.dispose();
    editFocus.dispose();
    super.dispose();
  }
}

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
  // Hidden tool cards never hide a question: approvals always show.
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
          // Reserve desktop action-bar height (28 px) during streaming so settling
          // to PassageItem produces zero vertical layout shift.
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

/// Centers one feed item inside the reading measure while the scroll surface stays full width.
class ReadingColumn extends StatelessWidget {
  const ReadingColumn({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final readingWidth = BistreTheme.of(context).typography.readingWidthPx
        .clamp(BistreSpacing.readingWidthMin, BistreSpacing.readingWidthMax);
    final horizontalPad = isPhoneWidth(context)
        ? BistreSpacing.s12
        : BistreSpacing.s24;
    return BistreSpacing.sym(horizontalPad)
        .pad(child)
        .constrain(maxWidth: readingWidth)
        .centered;
  }
}

/// [name] cut in the middle to at most [max] characters, keeping the extension:
/// `quarterly-report-final-v2.pdf` reads `quarterly-re…v2.pdf`.
String middleEllipsis(String name, {int max = 28}) {
  final chars = name.characters;
  if (chars.length <= max) return name;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 && name.length - dot <= 8 ? name.substring(dot) : '';
  final room = max - ext.characters.length - 1;
  final stem = (ext.isEmpty ? name : name.substring(0, dot)).characters;
  final head = (room * 0.6).ceil();
  final tail = room - head;
  return '${stem.take(head)}…${tail > 0 ? stem.takeLast(tail) : ''}$ext';
}

const _kCodeExts = <String>{
  '.dart',
  '.rs',
  '.ts',
  '.tsx',
  '.js',
  '.jsx',
  '.py',
  '.sql',
  '.json',
  '.yaml',
  '.yml',
  '.toml',
  '.sh',
  '.go',
  '.java',
  '.kt',
  '.c',
  '.cpp',
  '.h',
};

/// The icon for a sent file's kind.
BistreUiIcon attachmentIconFor(String mimeType, String name) {
  final m = mimeType.toLowerCase(), n = name.toLowerCase();
  if (m.startsWith('audio/')) return BistreUiIcon.audioLines;
  if (m.contains('csv') || m.contains('spreadsheet') || n.endsWith('.xlsx')) {
    return BistreUiIcon.tableGrid;
  }
  final dot = n.lastIndexOf('.');
  final ext = dot >= 0 ? n.substring(dot) : '';
  if (m.contains('json') ||
      m.contains('javascript') ||
      (m.contains('x-') && m.startsWith('text/')) ||
      _kCodeExts.contains(ext)) {
    return BistreUiIcon.code;
  }
  return m.startsWith('image/') ? BistreUiIcon.eye : BistreUiIcon.document;
}

/// Stateless folded-branch summary banner projected from Stage 2 DAG `BranchFold` nodes.
class BranchFoldBannerCard extends StatelessWidget {
  const BranchFoldBannerCard({
    super.key,
    required this.fold,
    this.onUnfold,
    this.unfolding = false,
    this.reduceMotionOverride = false,
  });

  final EngineRenderBranchFold fold;
  final VoidCallback? onUnfold;
  final bool unfolding, reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final countLabel = fold.foldedCount > 0
        ? l10n.t(L10nKey.chatBranchFoldCount, <String, Object?>{
            'count': fold.foldedCount,
          })
        : null;
    final countMeta = countLabel == null
        ? null
        : InkText(
            countLabel,
            role: InkTextRole.sectionEyebrow,
            color: theme.inkMuted,
            tabularFigures: true,
          );
    final unfoldBtn = onUnfold == null
        ? null
        : EngravedButton(
            label: l10n.t(L10nKey.chatBranchFoldUnfold),
            trailing: VSyncDisclosureChevron(
              open: unfolding,
              vertical: true,
              size: 12,
              color: theme.inkSecondary,
              reduceMotionOverride: reduceMotionOverride,
            ),
            compact: true,
            onPressed: unfolding ? null : onUnfold,
          );
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final headerStart = bistreWrap(
      [
        bistreRow([
          BistreUiIcon.branchTree.glyph(13, railColor),
          Flexible(
            child: InkText.label(
              l10n.t(L10nKey.chatCompactedTitle),
              color: railColor,
              isHeader: true,
            ),
          ),
        ], spacing: 6),
        ?countMeta,
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      center: true,
    );
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final fill = theme.reducedEffects
        ? theme.bgSurface
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.58 : 0.54);
    return BistreSpacing.symV(8).pad(
      DecoratedBox(
        key: const ValueKey<String>('branch_fold_banner'),
        decoration: BoxDecoration(
          color: fill,
          border: BorderDirectional(
            start: BorderSide(color: railColor, width: 2.5),
            top: BorderSide(color: ruleColor),
            bottom: BorderSide(color: ruleColor),
          ),
        ),
        child: BistreSpacing.steb(14, 10, 12, 10).pad(
          bistreColumn([
            SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [headerStart, ?unfoldBtn],
                spacing: BistreSpacing.s8,
                runSpacing: BistreSpacing.s8,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            ),
            InkText.compact(
              fold.summary,
              color: theme.inkSecondary,
              textDirection: contentDirection(fold.summary),
            ),
          ], spacing: 6),
        ),
      ),
    );
  }
}

/// A work check core sent while the chat's goal was open: a quiet line, not a message.
class GoalCheckNote extends StatelessWidget {
  const GoalCheckNote({super.key});

  @override
  Widget build(BuildContext context) =>
      _feedSystemNote(context, BistreUiIcon.check, L10nKey.chatGoalCheckNote);
}

/// A reactive wakeup note core injected when a background shell task or subagent finished.
class BackgroundTaskWakeupNote extends StatelessWidget {
  const BackgroundTaskWakeupNote({super.key, this.node});

  final EngineNode? node;

  @override
  Widget build(BuildContext context) {
    final ctrl = node == null ? null : SubagentActionsScope.maybeOf(context);
    return (ctrl == null
            ? null
            : buildSubagentWakeupNote(context, ctrl, node!)) ??
        _feedSystemNote(
          context,
          BistreUiIcon.terminal,
          L10nKey.chatBgTaskWakeupNote,
        );
  }
}

Widget _feedSystemNote(
  BuildContext context,
  BistreUiIcon icon,
  L10nKey labelKey,
) => BistreSpacing.symV(BistreSpacing.s8).pad(
  bistreRow(
    [
      icon.glyph(12, BistreTheme.of(context).inkMuted),
      InkText.caption(BistreLocalizations.of(context).t(labelKey)).exp,
    ],
    spacing: BistreSpacing.s8,
    max: true,
  ),
);

/// Mutes ink and accents for excluded messages without allocating an `Opacity` `saveLayer`.
BistreThemeData excludedMutedTheme(BistreThemeData theme) => BistreThemeData(
  isDark: theme.isDark,
  bgCanvas: theme.bgCanvas,
  bgSurface: theme.bgSurface,
  bgElevated: theme.bgElevated,
  inkPrimary: theme.inkMuted,
  inkSecondary: theme.inkMuted,
  inkMuted: theme.inkMuted,
  accentWax: theme.inkMuted,
  onAccentWax: theme.onAccentWax,
  accentBrass: theme.inkMuted,
  statusOk: theme.statusOk,
  statusWarn: theme.statusWarn,
  statusErr: theme.statusErr,
  borderHairline: theme.borderHairline,
  selectionFill: theme.selectionFill,
  hoverTint: theme.hoverTint,
  scrim: theme.scrim,
  windowBorder: theme.windowBorder,
  typography: theme.typography,
  reducedEffects: theme.reducedEffects,
  syntaxThemeId: theme.syntaxThemeId,
);
