import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/agent/mcp_permission_helpers.dart'
    show setMcpToolEnabledFromContext;
import '../../shell/controller/folio_controller.dart';
import 'composer_asides.dart' show buildComposerAttachmentChip;
import 'composer_slash_commands.dart';
import 'composer_toolbar_layout.dart';
import 'composer_trigger_menu.dart';
import 'context_gauge_ring.dart';
import 'media_options_control.dart';
import 'prompt_library_ops.dart';
import 'prompt_template_variables.dart';
import 'thinking_control.dart';

export 'composer_slash_commands.dart'
    show flushImeComposition, runComposerArgumentCommand;

/// Bottom composer controls, measured rather than guessed (any locale, any text size). The
/// first form that fits in one row wins:
/// 0. full labels;
/// 1. the context ring without its numbers (they stay in its hover card);
/// 2. icon-only Tools and Live;
/// 3. the short thinking label too;
/// then two rows, or two rows on phones while a reply streams (Stop / Queue / Steer).
/// Each form's width is measured whenever it is on screen and remembered for the current
/// text size, locale, and reply state, so widening the window brings the fuller form back.
class ComposerToolbar extends StatefulWidget {
  const ComposerToolbar({
    super.key,
    required this.measureKey,
    required this.leading,
    required this.trailing,
    required this.gauge,
  });

  /// Anything that changes the controls' widths (text size, locale, streaming, which
  /// chips the model shows).
  final Object measureKey;
  final List<Widget> Function(bool compact, bool shortThinking) leading;
  final List<Widget> Function(bool compact) trailing;
  final Widget Function(bool compact) gauge;

  @override
  State<ComposerToolbar> createState() => _ComposerToolbarState();
}

class _ComposerToolbarState extends State<ComposerToolbar> {
  /// Forms measured so far: full labels, the ring without numbers, icon-only Tools and Live.
  static const int _measuredForms = 3;

  /// Bound on remembered states (text size x locale x replying), cleared when exceeded.
  static const int _maxKeys = 8;

  /// One-row width each form needs, per [ComposerToolbar.measureKey].
  final Map<Object, List<double?>> _needs = <Object, List<double?>>{};

  /// The toolbar's width at the last layout.
  double _width = double.infinity;

  List<double?> get _need {
    if (_needs.length >= _maxKeys && !_needs.containsKey(widget.measureKey)) {
      _needs.clear();
    }
    return _needs.putIfAbsent(
      widget.measureKey,
      () => List<double?>.filled(_measuredForms, null),
    );
  }

  int get _form {
    final need = _need;
    for (var form = 0; form < need.length; form++) {
      final w = need[form];
      if (w == null || _width >= w) return form;
    }
    return need.length;
  }

  /// After each layout: remember the width this form needs and the toolbar width; rebuild
  /// only when that changes the form. No `LayoutBuilder`, so streaming never lays the shell
  /// out again.
  void _onMeasured(double need, double width) {
    final form = _form;
    _width = width;
    if (form < _measuredForms) _need[form] = need;
    if (_form == form) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final form = _form;
    final compact = form >= 2;
    return ComposerToolbarLayout(
      onMeasured: _onMeasured,
      leading: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: BistreSpacing.s4,
        children: widget.leading(compact, form >= 3),
      ),
      gauge: widget.gauge(form >= 1),
      // Wraps (end-aligned) when even its own row is too narrow: Steer, Queue, and Stop
      // on a phone.
      trailing: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: BistreSpacing.s4,
        children: widget.trailing(compact),
      ),
    );
  }
}

/// Backoff notice with countdown, plain reason, and an inline trailing `Retry now`.
/// The 1 s ticker runs only while a retry is pending (never idle polling).
class ComposerBackoffNotice extends StatefulWidget {
  const ComposerBackoffNotice({
    super.key,
    required this.retryAt,
    required this.onRetryNow,
    this.attempt,
    this.reasonDetail,
  });

  final DateTime retryAt;

  /// Which automatic try failed.
  final int? attempt;
  final VoidCallback onRetryNow;
  final String? reasonDetail;

  @override
  State<ComposerBackoffNotice> createState() => _ComposerBackoffNoticeState();
}

class _ComposerBackoffNoticeState extends State<ComposerBackoffNotice> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _startTicker();
  }

  /// A new wait (a later try) restarts the countdown; the ticker of a wait that ran
  /// out has stopped, which froze the next one.
  @override
  void didUpdateWidget(ComposerBackoffNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.retryAt != widget.retryAt) _startTicker();
  }

  /// Seconds left, counted down by the ticker from the wait's length when it started.
  int _seconds = 0;

  void _startTicker() {
    _ticker?.cancel();
    final ms = widget.retryAt.difference(DateTime.now()).inMilliseconds;
    _seconds = ms <= 0 ? 0 : (ms + 999) ~/ 1000;
    if (_seconds <= 0) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _seconds = _seconds > 0 ? _seconds - 1 : 0);
      if (_seconds == 0) _ticker?.cancel();
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final dur = l10n.formatDuration(_seconds * 1000);
    final detail = widget.reasonDetail?.trim() ?? '';
    return bistrePanel(
      theme.bgElevated,
      radius: BistreRadius.surface,
      border: theme.statusWarn.withValues(alpha: 0.5),
      child: BistreSpacing.steb(BistreSpacing.s12, 6, 6, 6).pad(
        Row(
          children: [
            BistreUiIcon.refresh.glyph(13, theme.statusWarn),
            const SizedBox(width: BistreSpacing.s8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                InkText.caption(
                  l10n.t(
                    widget.attempt == null
                        ? L10nKey.chatBackoffNotice
                        : L10nKey.chatBackoffNoticeAttempt,
                    {'duration': dur, 'attempt': ?widget.attempt},
                  ),
                  color: theme.inkSecondary,
                ),
                if (detail.isNotEmpty)
                  InkText.caption(l10n.tRawKey(detail), singleLine: true),
              ],
            ).exp,
            EngravedButton(
              label: l10n.t(L10nKey.chatActionRetryNow),
              compact: true,
              onPressed: widget.onRetryNow,
            ),
          ],
        ),
      ),
    );
  }
}

/// Runs the slash command [token] (or inserts the skill it names).
void runComposerSlashCommand({
  required String token,
  required FolioController ctrl,
  required TextEditingController textController,
  required FocusNode focusNode,
  required BistreLocalizationController l10n,
  required bool Function() isMounted,
}) {
  // These take the rest of the line: the command waits in the field for it.
  if (const {'/goal', '/btw', '/guide', '/draft'}.contains(token)) {
    textController.setTextCollapsed('$token ');
  } else {
    unawaited(
      runComposerArgumentCommand(
        text: token,
        ctrl: ctrl,
        textController: textController,
        l10n: l10n,
        clearSentText: (_) => textController.clear(),
        isMounted: isMounted,
      ),
    );
  }
  focusNode.requestFocus();
}

/// Types the clipboard's text at the cursor, unless it became attachments.
Future<void> pasteIntoComposer({
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required TextEditingController textController,
  required bool Function() isMounted,
  required ValueChanged<String> onTextChanged,
}) async {
  final targetThreadId = ctrl.activeThread?.id;
  final targetEpoch = ctrl.draftEpoch;
  final text = await ctrl.takeComposerPaste(
    textFileName: l10n.t(L10nKey.composerPastedTextName),
    imageFileName: l10n.t(L10nKey.composerPastedImageName),
  );
  if (text == null ||
      text.isEmpty ||
      !canApplyAsyncComposerInsert(
        ctrl,
        textController,
        isMounted,
        targetThreadId,
        targetEpoch,
        requireEmpty: false,
      )) {
    return;
  }
  textController.setTextCollapsed(text, atCursor: true);
  onTextChanged(textController.text);
}

/// The slash and mention suggestions the composer offers for the text typed so far.
List<ComposerTriggerItem> buildComposerTriggerItems({
  required String prefix,
  required String query,
  required BistreLocalizationController l10n,
  required FolioController ctrl,
}) {
  final q = query.toLowerCase();
  ComposerTriggerItem entry(String token, L10nKey desc, BistreUiIcon icon) =>
      ComposerTriggerItem(
        token: token,
        label: token.trimRight(),
        description: l10n.t(desc),
        icon: icon,
      );
  final vis = ctrl.visibleBranchNodes, idle = !ctrl.isStreaming;
  final slashSpecs = [
    ('/plan', L10nKey.composerSlashPlanDesc, BistreUiIcon.document),
    ('/act', L10nKey.composerSlashBuildDesc, BistreUiIcon.code),
    ('/compact', L10nKey.composerSlashCompactDesc, BistreUiIcon.think),
    ('/tree', L10nKey.composerSlashTreeDesc, BistreUiIcon.branchTree),
    ('/diff', L10nKey.composerSlashDiffDesc, BistreUiIcon.code),
    ('/clear', L10nKey.composerSlashClearDesc, BistreUiIcon.newChat),
    if (idle && vis.any((n) => n.role == 'user'))
      ('/rewind', L10nKey.composerSlashRewindDesc, BistreUiIcon.rewind),
    ('/goal', L10nKey.composerSlashGoalDesc, BistreUiIcon.check),
    ('/draft', L10nKey.composerSlashDraftDesc, BistreUiIcon.edit),
    if (vis.isNotEmpty) ...[
      ('/btw', L10nKey.composerSlashBtwDesc, BistreUiIcon.chat),
      if (idle) ...[
        if (vis.last.role == 'assistant') ...[
          ('/continue', L10nKey.composerSlashContinueDesc, BistreUiIcon.reply),
          ('/guide', L10nKey.composerSlashGuideDesc, BistreUiIcon.refresh),
        ],
        (
          '/summarize',
          L10nKey.composerSlashSummarizeDesc,
          BistreUiIcon.newChat,
        ),
        ('/fork', L10nKey.chatActionBranchNewChat, BistreUiIcon.branchTree),
      ],
    ],
  ];
  final items = <ComposerTriggerItem>[
    if (prefix == '/') ...[
      for (final (tok, desc, icon) in slashSpecs) entry(tok, desc, icon),
      for (final s in ctrl.discoveredSkills)
        if (ctrl.catalog.isSkillEnabled(s.name))
          ComposerTriggerItem(
            token: '/${s.name}',
            label: '/${s.name}',
            description: s.description,
            icon: BistreUiIcon.think,
            badge: l10n.t(L10nKey.settingsTabMemory),
          ),
    ] else ...[
      for (final (tok, desc, icon) in [
        ('@mount', L10nKey.composerMentionMountDesc, BistreUiIcon.folder),
        ('@file ', L10nKey.composerMentionFileDesc, BistreUiIcon.document),
        ('@diff ', L10nKey.composerMentionDiffDesc, BistreUiIcon.code),
        ('@memory ', L10nKey.composerMentionMemoryDesc, BistreUiIcon.memory),
        ('@thread ', L10nKey.composerMentionThreadDesc, BistreUiIcon.chat),
        ('@mcp ', L10nKey.composerMentionMcpDesc, BistreUiIcon.server),
      ])
        entry(tok, desc, icon),
      for (final (name, isDir) in ctrl.workspaceEntries)
        ComposerTriggerItem(
          token: '@file $name ',
          label: name,
          description: ctrl.workspaceRootPath.trim(),
          icon: isDir ? BistreUiIcon.folder : BistreUiIcon.document,
          descriptionDirection: TextDirection.ltr,
        ),
    ],
  ];
  final filtered = q.isEmpty
      ? items
      : items
            .where(
              (i) =>
                  i.label.toLowerCase().contains(q) ||
                  i.description.toLowerCase().contains(q),
            )
            .toList();
  if (prefix != '/') return filtered;
  if (q.isNotEmpty) {
    final exact = '/$q';
    int rank(ComposerTriggerItem i) => i.token.toLowerCase() == exact ? 0 : 1;
    filtered.sort((a, b) => rank(a).compareTo(rank(b)));
  }
  return [
    ...filtered,
    ...buildPromptTriggerItems(
      query: query,
      l10n: l10n,
      prompts: ctrl.userPromptTemplates,
    ),
  ];
}

/// The composer chips the active model's catalog entry calls for. Each shows for what the
/// model does: a model that thinks and draws shows both; an unknown model keeps Thinking.
List<Widget> buildComposerModelControls(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) => <Widget>[
  if (info == null || (info.writesText && info.reasoning != false))
    ThinkingControl(
      compact: compact,
      value: ctrl.settings.reasoningEffort,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      disabledLevels: ctrl.disabledThinkingLevels,
      onChanged: (v) => unawaited(ctrl.setReasoningEffort(v)),
    ),
  if (info != null && info.hasMediaChoices) ...[
    const SizedBox(width: 4),
    MediaOptionsControl(
      compact: compact,
      info: info,
      value: ctrl.mediaOptions,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (v) => unawaited(ctrl.setMediaOptions(v)),
    ),
  ],
];

/// Builds the composer's [ContextGaugeRing] wired to live breakdown updates and MCP toggles.
Widget buildComposerContextGauge(
  FolioController ctrl, {
  required bool compact,
  required bool overLimit,
  required String Function() draftText,
}) => ValueListenableBuilder<EngineContextBreakdown>(
  valueListenable: ctrl.contextBreakdown,
  builder: (context, usage, _) => ContextGaugeRing(
    usage: usage,
    limitTokens: ctrl.activeContextLimitOrFetch,
    sessionSpendMicros: ctrl.activeThreadSpendMicros,
    uploadedFilesCount: ctrl.attachments.length,
    showLabel: !compact,
    overLimit: overLimit,
    loadWithDraft: () => ctrl.contextBreakdownWithDraft(draftText()),
    onShorten: () => unawaited(ctrl.compactActiveThread()),
    onOpenPrices: () => ctrl.openSettings(SettingsTab.trust),
    skillsState: ctrl.skillsState,
    onToggleMcpTool: (s, t, e) => setMcpToolEnabledFromContext(ctrl, s, t, e),
  ),
);

/// Builds the composer's staged attachment strip above the text field.
Widget buildComposerAttachments(BuildContext context, FolioController ctrl) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  final maxW = (MediaQuery.sizeOf(context).width - 64).clamp(120.0, 280.0);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      BistreSpacing.steb(BistreSpacing.s12, 8, BistreSpacing.s12, 6).pad(
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final att in ctrl.attachments)
              buildComposerAttachmentChip(
                theme,
                l10n,
                ctrl,
                att,
              ).constrain(maxWidth: maxW),
          ],
        ),
      ),
      const FolioDivider(),
    ],
  );
}
