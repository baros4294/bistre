import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shell/settings_helpers.dart' show providerLabIcon;
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import '../timeline/live_run_status_bar.dart';
import '../timeline/tool_approval_controls.dart' show ToolApprovalResponder;
import '../timeline/tool_timeline_view.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';

export 'earlier_messages_button.dart'
    show PassageBranchPager, buildPassageMenuEntries;

class PinnedContextBanner extends StatelessWidget {
  const PinnedContextBanner({super.key, required this.onClear});

  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSpacing.only(t: 4, b: 6).pad(
      Row(
        children: [
          const Expanded(child: FolioDivider()),
          const SizedBox(width: 10),
          const BistreIcon.accent(BistreUiIcon.pinFilled, size: 12),
          const SizedBox(width: 5),
          InkText.caption(
            l10n.t(L10nKey.chatPinnedContextBanner),
            color: theme.accentBrass,
          ),
          const SizedBox(width: 6),
          bistreCloseButton(
            l10n.t(L10nKey.threadUnpin),
            onClear,
            size: 11,
            dimension: 24,
          ),
          const SizedBox(width: 10),
          const Expanded(child: FolioDivider()),
        ],
      ),
    );
  }
}

/// A summary standing in for earlier messages. The user can correct it (Edit) or bring the
/// full messages back (Undo); both wait while a reply is being written.
class CompactionSummaryCard extends StatefulWidget {
  const CompactionSummaryCard({
    super.key,
    required this.node,
    required this.ctrl,
  });

  final EngineNode node;
  final FolioController ctrl;

  @override
  State<CompactionSummaryCard> createState() => _CompactionSummaryCardState();
}

/// Shared keep-alive inline-edit state for message and compaction summary cards.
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

class _CompactionSummaryCardState extends State<CompactionSummaryCard>
    with
        AutomaticKeepAliveClientMixin<CompactionSummaryCard>,
        InlineEditCardMixin<CompactionSummaryCard> {
  @override
  void initState() {
    super.initState();
    editCtrl.addListener(_onTextChanged);
  }

  void _onTextChanged() => setState(() {});

  Future<void> _save() => runSaveEdit(
    (text) => widget.ctrl.rewriteCompactionSummary(widget.node.id, text),
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.ctrl;
    final idle = !ctrl.isStreaming;
    final canSave = idle && !saving && editCtrl.text.trim().isNotEmpty;
    Widget btn(L10nKey key, VoidCallback? onTap, {bool primary = false}) =>
        EngravedButton(
          label: l10n.t(key),
          primary: primary,
          compact: true,
          onPressed: onTap,
        );
    final actions = editing
        ? <Widget>[
            btn(L10nKey.threadCancel, () => setEditing(false)),
            btn(
              L10nKey.threadSave,
              canSave ? () => unawaited(_save()) : null,
              primary: true,
            ),
          ]
        : <Widget>[
            if (idle)
              btn(L10nKey.chatActionEdit, () => beginEdit(widget.node.content)),
            if (idle)
              btn(
                L10nKey.chatUndoCompaction,
                () => unawaited(ctrl.undoCompaction(widget.node.id)),
              ),
          ];
    return BistreSpacing.symV(10).pad(
      FolioSurface(
        padding: BistreSpacing.steb(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const BistreIcon.accent(BistreUiIcon.document, size: 14),
                const SizedBox(width: 8),
                InkText.label(
                  l10n.t(L10nKey.chatCompactedTitle),
                  color: theme.accentBrass,
                ).exp,
              ],
            ),
            const SizedBox(height: 8),
            if (editing)
              QuillInput(
                controller: editCtrl,
                focusNode: editFocus,
                placeholder: l10n.t(L10nKey.chatCompactedTitle),
                semanticsLabel: l10n.t(L10nKey.chatCompactedTitle),
                maxLines: 12,
                submitOnEnter: false,
                onSubmitted: canSave ? () => unawaited(_save()) : () {},
              )
            else
              InkText.compact(widget.node.content, color: theme.inkSecondary),
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: actions,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class StreamingPassageCard extends StatelessWidget {
  const StreamingPassageCard({
    super.key,
    required this.controller,
    required this.assistantName,
    required this.provider,
    required this.modelId,
    this.committedSteps = const [],
    this.committedDurationMs = 0,
    this.hasSignature = false,
    this.toolActivities = const [],
    required this.layoutMode,
    this.prefs = const UiDisplayPrefs(),
    required this.reduceMotionOverride,
    required this.onCopyCode,
    this.onOpenLink,
    this.onQuoteThinking,
    this.onToolApproval,
    this.onApproveScoped,
    this.onApproveToolOnce,
    this.onApproveToolChat,
    this.onDenyTool,
    this.onStopTool,
    this.onRewindCheckpoint,
  });

  final FolioController controller;
  final String assistantName, modelId;
  final EngineProvider? provider;
  final List<TurnTimelineStep> committedSteps;
  final int committedDurationMs;
  final bool hasSignature, reduceMotionOverride;
  final List<ToolActivityEntry> toolActivities;
  final FolioLayoutMode layoutMode;
  final UiDisplayPrefs prefs;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onOpenLink, onQuoteThinking;
  final ToolApprovalResponder? onToolApproval;
  final ScopedToolApprovalCallback? onApproveScoped;
  final FutureOr<void> Function(String)? onApproveToolOnce,
      onApproveToolChat,
      onDenyTool,
      onStopTool;
  final ValueChanged<String>? onRewindCheckpoint;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    // Hidden tool cards never hide a question: approvals always show.
    final combinedSteps = <TurnTimelineStep>[
      ...committedSteps,
      for (final e in toolActivities)
        if (prefs.showToolCards || e.status == 'awaiting_approval')
          ToolTimelineStep(entry: e),
    ];
    final phone = isPhoneWidth(context);
    final staticHeaderPrefix = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: BistreSpacing.s8,
      children: [
        providerLabIcon(provider, modelId: modelId, size: 15),
        InkText.label(
          assistantName,
          color: theme.inkPrimary,
          singleLine: true,
        ).flexible,
        FolioStreamingCursor(reduceMotionOverride: reduceMotionOverride),
      ],
    );
    final staticHeaderRow = Row(
      children: [
        Flexible(flex: 0, child: staticHeaderPrefix),
        const SizedBox(width: BistreSpacing.s12),
        InlineLiveRunStatus(controller: controller).exp,
      ],
    );
    final liveStatusWidget = InlineLiveRunStatus(
      controller: controller,
      compactMetaOnly: true,
    );
    return ValueListenableBuilder(
      valueListenable: controller.liveTurn,
      child: staticHeaderRow,
      builder: (context, turn, cachedHeaderRow) {
        final hasText = turn?.hasText ?? false;
        final hasLiveThinking =
            prefs.showThinkingCards && (turn?.hasThinking ?? false);
        final liveThinkingRope = hasLiveThinking ? turn!.thinkingRope : null;
        final liveThinking = hasLiveThinking && liveThinkingRope == null
            ? turn!.thinking
            : '';
        final hasActivity = combinedSteps.isNotEmpty || hasLiveThinking;
        final headerRow = hasActivity
            ? Row(children: [staticHeaderPrefix.flexible])
            : cachedHeaderRow!;
        final contentChildren = <Widget>[
          if (hasActivity)
            UnifiedThinkingToolDrawer(
              steps: combinedSteps,
              liveThinking: liveThinking,
              liveThinkingRope: liveThinkingRope,
              liveThinkingVersion: hasLiveThinking
                  ? (turn?.thinkingVersion ?? 0)
                  : 0,
              liveThinkingStreamId: hasLiveThinking ? turn?.nodeId : null,
              totalDurationMs: committedDurationMs,
              isStreaming: true,
              hasSignature: hasSignature,
              autoCollapse: prefs.autoCollapseThinking,
              renderMath: prefs.renderMathFormulas,
              foldCodeBlocks: prefs.autoCollapseCodeBlocks,
              reduceMotionOverride: reduceMotionOverride,
              liveStatusWidget: liveStatusWidget,
              peekFadeColor: layoutMode == FolioLayoutMode.bubbles
                  ? theme.bgElevated
                  : theme.bgCanvas,
              onCopyCode: onCopyCode,
              onQuoteThinking: onQuoteThinking,
              onToolApproval: onToolApproval,
              onApproveScoped: onApproveScoped,
              onApproveOnce: onApproveToolOnce,
              onApproveChat: onApproveToolChat,
              onDeny: onDenyTool,
              onStop: onStopTool,
              onRewindCheckpoint: onRewindCheckpoint,
              onOpenLink: onOpenLink ?? controller.openLink,
              onOpenAttachment: controller.openSentAttachment,
              attachmentPathResolver: controller.sentAttachmentPath,
            ),
          if (hasText) ...[
            if (hasActivity) const SizedBox(height: 8),
            MarkdownFolioView(
              markdown: turn?.textRope == null ? (turn?.text ?? '') : '',
              streamRope: turn?.textRope,
              streamId: turn?.nodeId,
              streamVersion: turn?.textVersion ?? 0,
              onCopyCode: onCopyCode,
              onOpenLink: onOpenLink ?? controller.openLink,
              renderMath: prefs.renderMathFormulas,
              foldCodeBlocks: prefs.autoCollapseCodeBlocks,
              isStreaming: true,
            ),
          ],
        ];
        final isBubbles = layoutMode == FolioLayoutMode.bubbles;
        final contentCol = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: contentChildren,
        );
        final body = contentChildren.isEmpty
            ? null
            : isBubbles
            ? FolioSurface(
                tone: FolioTone.elevated,
                padding: EdgeInsetsDirectional.all(
                  phone ? BistreSpacing.s12 : BistreSpacing.s16,
                ),
                borderRadius: 14,
                boxShadow: theme.cardShadow,
                child: contentCol,
              )
            : contentCol;
        return BistreSpacing.symV(
          isBubbles ? BistreSpacing.s8 : BistreSpacing.s12,
        ).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              headerRow,
              if (body != null)
                SizedBox(height: isBubbles ? BistreSpacing.s8 : 10),
              if (body != null) body,
            ],
          ),
        );
      },
    );
  }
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

/// The icon for a sent file's kind.
BistreUiIcon attachmentIconFor(String mimeType, String name) {
  final m = mimeType.toLowerCase();
  final n = name.toLowerCase();
  if (m.startsWith('audio/')) return BistreUiIcon.audioLines;
  if (m.contains('csv') || m.contains('spreadsheet') || n.endsWith('.xlsx')) {
    return BistreUiIcon.tableGrid;
  }
  if (m.contains('json') ||
      m.contains('javascript') ||
      m.contains('x-') && m.startsWith('text/')) {
    return BistreUiIcon.code;
  }
  if (m.startsWith('image/')) return BistreUiIcon.eye;
  return BistreUiIcon.document;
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
  const BackgroundTaskWakeupNote({super.key});

  @override
  Widget build(BuildContext context) => _feedSystemNote(
    context,
    BistreUiIcon.terminal,
    L10nKey.chatBgTaskWakeupNote,
  );
}

Widget _feedSystemNote(
  BuildContext context,
  BistreUiIcon icon,
  L10nKey labelKey,
) => BistreSpacing.symV(BistreSpacing.s8).pad(
  Row(
    spacing: BistreSpacing.s8,
    children: [
      icon.glyph(12, BistreTheme.of(context).inkMuted),
      InkText.caption(BistreLocalizations.of(context).t(labelKey)).exp,
    ],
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
