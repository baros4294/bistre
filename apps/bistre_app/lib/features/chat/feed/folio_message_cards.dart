import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/live_turn_notifier.dart';
import '../markdown/markdown_folio_view.dart';
import '../timeline/live_run_status_bar.dart';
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
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 4, bottom: 6),
      child: Row(
        children: [
          const Expanded(child: FolioDivider()),
          const SizedBox(width: 10),
          BistreIcon(
            BistreUiIcon.pinFilled,
            size: 12,
            color: theme.accentBrass,
          ),
          const SizedBox(width: 5),
          InkText(
            l10n.t(L10nKey.chatPinnedContextBanner),
            role: InkTextRole.captionMeta,
            color: theme.accentBrass,
          ),
          const SizedBox(width: 6),
          BistreIconButton(
            icon: BistreUiIcon.close,
            size: 11,
            dimension: 20,
            semanticsLabel: l10n.t(L10nKey.threadUnpin),
            onPressed: onClear,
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

class _CompactionSummaryCardState extends State<CompactionSummaryCard>
    with AutomaticKeepAliveClientMixin<CompactionSummaryCard> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _editing = false;
  bool _saving = false;

  /// An open edit survives scrolling the card out of view.
  @override
  bool get wantKeepAlive => _editing;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onTextChanged);
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onTextChanged() => setState(() {});

  void _setEditing(bool editing) {
    setState(() => _editing = editing);
    updateKeepAlive();
  }

  void _startEdit() {
    _text.text = widget.node.content;
    _setEditing(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final ok = await widget.ctrl.rewriteCompactionSummary(
        widget.node.id,
        _text.text,
      );
      if (ok && mounted) _setEditing(false);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.ctrl;
    final idle = !ctrl.isStreaming;
    final canSave = idle && !_saving && _text.text.trim().isNotEmpty;
    final actions = _editing
        ? <Widget>[
            EngravedButton(
              label: l10n.t(L10nKey.threadCancel),
              compact: true,
              onPressed: () => _setEditing(false),
            ),
            EngravedButton(
              label: l10n.t(L10nKey.threadSave),
              primary: true,
              compact: true,
              onPressed: canSave ? () => unawaited(_save()) : null,
            ),
          ]
        : <Widget>[
            if (idle)
              EngravedButton(
                label: l10n.t(L10nKey.chatActionEdit),
                compact: true,
                onPressed: _startEdit,
              ),
            if (idle)
              EngravedButton(
                label: l10n.t(L10nKey.chatUndoCompaction),
                compact: true,
                onPressed: () => unawaited(ctrl.undoCompaction(widget.node.id)),
              ),
          ];
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(vertical: 10),
      child: FolioSurface(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                BistreIcon(
                  BistreUiIcon.document,
                  size: 14,
                  color: theme.accentBrass,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.chatCompactedTitle),
                    role: InkTextRole.labelStrong,
                    color: theme.accentBrass,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_editing)
              QuillInput(
                controller: _text,
                focusNode: _focus,
                placeholder: l10n.t(L10nKey.chatCompactedTitle),
                maxLines: 12,
                submitOnEnter: false,
                onSubmitted: () {
                  if (canSave) unawaited(_save());
                },
              )
            else
              InkText(
                widget.node.content,
                role: InkTextRole.bodyCompact,
                color: theme.inkSecondary,
              ),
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
    this.committedSteps = const <TurnTimelineStep>[],
    this.committedDurationMs = 0,
    this.hasSignature = false,
    this.toolActivities = const <ToolActivityEntry>[],
    required this.layoutMode,
    this.prefs = const UiDisplayPrefs(),
    required this.reduceMotionOverride,
    required this.onCopyCode,
    this.onQuoteThinking,
    this.onApproveToolOnce,
    this.onApproveToolChat,
    this.onDenyTool,
    this.onStopTool,
    this.onRewindCheckpoint,
  });

  final FolioController controller;
  final String assistantName;
  final EngineProvider? provider;
  final String modelId;
  final List<TurnTimelineStep> committedSteps;
  final int committedDurationMs;
  final bool hasSignature;
  final List<ToolActivityEntry> toolActivities;
  final FolioLayoutMode layoutMode;
  final UiDisplayPrefs prefs;
  final bool reduceMotionOverride;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuoteThinking;
  final ValueChanged<String>? onApproveToolOnce;
  final ValueChanged<String>? onApproveToolChat;
  final ValueChanged<String>? onDenyTool;
  final ValueChanged<String>? onStopTool;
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
      children: [
        LabIcon(
          iconSlug: provider?.iconSlug,
          customIconPath: provider?.customIconPath,
          dialect: provider?.dialect,
          providerName: provider?.name,
          modelId: modelId,
          size: 15,
        ),
        const SizedBox(width: BistreSpacing.s8),
        Flexible(
          child: InkText(
            assistantName,
            role: InkTextRole.labelStrong,
            color: theme.inkPrimary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: BistreSpacing.s8),
        FolioStreamingCursor(reduceMotionOverride: reduceMotionOverride),
      ],
    );
    final staticHeaderRow = Row(
      children: [
        Flexible(flex: 0, child: staticHeaderPrefix),
        const SizedBox(width: BistreSpacing.s12),
        Expanded(child: InlineLiveRunStatus(controller: controller)),
      ],
    );
    return ValueListenableBuilder<LiveTurn?>(
      valueListenable: controller.liveTurn,
      child: staticHeaderRow,
      builder: (context, turn, cachedHeaderRow) {
        final buffer = turn?.text ?? '';
        final liveThinking = prefs.showThinkingCards
            ? (turn?.thinking ?? '')
            : '';
        final hasActivity = combinedSteps.isNotEmpty || liveThinking.isNotEmpty;
        final startedAt = hasActivity
            ? (turn?.runStartedAtMs ?? turn?.thinkingStartedAtMs)
            : null;
        final rawElapsed = startedAt == null
            ? 0
            : (DateTime.now().millisecondsSinceEpoch - startedAt).clamp(
                0,
                86400000,
              );
        final headerRow = hasActivity
            ? Row(children: [Flexible(child: staticHeaderPrefix)])
            : cachedHeaderRow!;
        final contentChildren = <Widget>[
          if (hasActivity)
            UnifiedThinkingToolDrawer(
              steps: combinedSteps,
              liveThinking: liveThinking,
              totalDurationMs: rawElapsed > committedDurationMs
                  ? rawElapsed
                  : committedDurationMs,
              isStreaming: true,
              hasSignature: hasSignature,
              autoCollapse: prefs.autoCollapseThinking,
              renderMath: prefs.renderMathFormulas,
              foldCodeBlocks: prefs.autoCollapseCodeBlocks,
              reduceMotionOverride: reduceMotionOverride,
              liveStatusWidget: InlineLiveRunStatus(
                controller: controller,
                compactMetaOnly: true,
              ),
              peekFadeColor: layoutMode == FolioLayoutMode.bubbles
                  ? theme.bgElevated
                  : theme.bgCanvas,
              onCopyCode: onCopyCode,
              onQuoteThinking: onQuoteThinking,
              onApproveOnce: onApproveToolOnce,
              onApproveChat: onApproveToolChat,
              onDeny: onDenyTool,
              onStop: onStopTool,
              onRewindCheckpoint: onRewindCheckpoint,
              onOpenLink: controller.openLink,
              onOpenAttachment: controller.openSentAttachment,
              attachmentPathResolver: controller.sentAttachmentPath,
            ),
          if (buffer.isNotEmpty) ...[
            if (hasActivity) const SizedBox(height: 8),
            MarkdownFolioView(
              markdown: buffer,
              onCopyCode: onCopyCode,
              onOpenLink: controller.openLink,
              renderMath: prefs.renderMathFormulas,
              foldCodeBlocks: prefs.autoCollapseCodeBlocks,
              isStreaming: true,
            ),
          ],
        ];
        final isBubbles = layoutMode == FolioLayoutMode.bubbles;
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
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: contentChildren,
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: contentChildren,
              );
        return Padding(
          padding: EdgeInsetsDirectional.symmetric(
            vertical: isBubbles ? BistreSpacing.s8 : BistreSpacing.s12,
          ),
          child: Column(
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
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: readingWidth),
        child: Padding(
          padding: EdgeInsetsDirectional.symmetric(horizontal: horizontalPad),
          child: child,
        ),
      ),
    );
  }
}

class ProviderSetupBanner extends StatelessWidget {
  const ProviderSetupBanner({super.key, required this.onOpenProviders});

  final VoidCallback onOpenProviders;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    return ClipRRect(
      borderRadius: BistreRadius.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BistreRadius.surface,
          border: Border.all(color: theme.borderHairline),
          boxShadow: theme.cardShadow,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(20, 18, 20, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  BistreIcon(
                    BistreUiIcon.key,
                    size: 16,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: InkText(
                      l10n.t(L10nKey.providerSetupTitle),
                      role: InkTextRole.titleMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              InkText(
                l10n.t(L10nKey.providerSetupBody),
                role: InkTextRole.bodyCompact,
                color: theme.inkSecondary,
              ),
              const SizedBox(height: 14),
              EngravedButton(
                label: l10n.t(L10nKey.providerSetupCta),
                primary: true,
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.key,
                  size: 13,
                  color: theme.onAccentWax,
                ),
                onPressed: onOpenProviders,
              ),
            ],
          ),
        ),
      ),
    );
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
  Widget build(BuildContext context) => const _FeedSystemNote(
    icon: BistreUiIcon.check,
    labelKey: L10nKey.chatGoalCheckNote,
  );
}

/// A reactive wakeup note core injected when a background shell task or subagent finished.
class BackgroundTaskWakeupNote extends StatelessWidget {
  const BackgroundTaskWakeupNote({super.key});

  @override
  Widget build(BuildContext context) => const _FeedSystemNote(
    icon: BistreUiIcon.terminal,
    labelKey: L10nKey.chatBgTaskWakeupNote,
  );
}

class _FeedSystemNote extends StatelessWidget {
  const _FeedSystemNote({required this.icon, required this.labelKey});

  final BistreUiIcon icon;
  final L10nKey labelKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        vertical: BistreSpacing.s8,
      ),
      child: Row(
        children: [
          BistreIcon(icon, size: 12, color: theme.inkMuted),
          const SizedBox(width: BistreSpacing.s8),
          Expanded(
            child: InkText(
              l10n.t(labelKey),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
        ],
      ),
    );
  }
}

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
