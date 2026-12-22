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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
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
                  widget.attempt == null
                      ? l10n.t(L10nKey.chatBackoffNotice, {
                          'duration': l10n.formatDuration(_seconds * 1000),
                        })
                      : l10n.t(L10nKey.chatBackoffNoticeAttempt, {
                          'duration': l10n.formatDuration(_seconds * 1000),
                          'attempt': widget.attempt,
                        }),
                  color: theme.inkSecondary,
                ),
                if (widget.reasonDetail != null &&
                    widget.reasonDetail!.trim().isNotEmpty)
                  InkText.caption(
                    l10n.tRawKey(widget.reasonDetail!),
                    singleLine: true,
                  ),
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
  textController.clear();
  switch (token) {
    case '/plan':
      unawaited(ctrl.setActiveThreadMode('plan'));
    case '/act' || '/build':
      unawaited(ctrl.setActiveThreadMode('act'));
    case '/compact':
      unawaited(ctrl.compactActiveThread());
    case '/tree':
      ctrl.openSessionTree();
    case '/diff':
      ctrl.openStudioDiff();
    case '/clear':
      unawaited(ctrl.createNewFolio());
    case '/rewind':
      ctrl.openRewindMenu();
    // These take the rest of the line: the command waits in the field for it.
    case '/goal' || '/btw' || '/guide' || '/draft':
      final typed = '$token ';
      textController.value = TextEditingValue(
        text: typed,
        selection: TextSelection.collapsed(offset: typed.length),
      );
    case '/continue':
      final lastAssistant = ctrl.lastVisibleByRole('assistant');
      unawaited(
        lastAssistant != null
            ? ctrl.continueTurn(lastAssistant)
            : ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage)),
      );
    case '/summarize':
      unawaited(ctrl.summarizeIntoNewChat());
    default:
      final skillName = token.substring(1);
      final skill = ctrl.discoveredSkills
          .where((s) => s.name == skillName)
          .firstOrNull;
      if (skill != null) {
        final targetThreadId = ctrl.activeThread?.id;
        final targetEpoch = ctrl.draftEpoch;
        unawaited(() async {
          final body = await ctrl.loadSkillBody(skill.path);
          if (body.trim().isEmpty ||
              !canApplyAsyncComposerInsert(
                ctrl,
                textController,
                isMounted,
                targetThreadId,
                targetEpoch,
              )) {
            return;
          }
          final inserted = '$body\n';
          textController.value = TextEditingValue(
            text: inserted,
            selection: TextSelection.collapsed(offset: inserted.length),
          );
        }());
      }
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
  final value = textController.value;
  final at = value.selection.isValid
      ? value.selection
      : TextSelection.collapsed(offset: value.text.length);
  final next = value.replaced(at, text);
  textController.value = next;
  onTextChanged(next.text);
}

/// The slash and mention suggestions the composer offers for the text typed so far.
List<ComposerTriggerItem> buildComposerTriggerItems({
  required String prefix,
  required String query,
  required BistreLocalizationController l10n,
  required FolioController ctrl,
}) {
  final q = query.toLowerCase();
  ComposerTriggerItem entry(
    String token,
    L10nKey desc,
    BistreUiIcon icon, {
    String? label,
  }) => ComposerTriggerItem(
    token: token,
    label: label ?? token,
    description: l10n.t(desc),
    icon: icon,
  );
  final items = prefix == '/'
      ? <ComposerTriggerItem>[
          entry('/plan', L10nKey.composerSlashPlanDesc, BistreUiIcon.document),
          entry('/act', L10nKey.composerSlashBuildDesc, BistreUiIcon.code),
          entry(
            '/compact',
            L10nKey.composerSlashCompactDesc,
            BistreUiIcon.think,
          ),
          entry(
            '/tree',
            L10nKey.composerSlashTreeDesc,
            BistreUiIcon.branchTree,
          ),
          entry('/diff', L10nKey.composerSlashDiffDesc, BistreUiIcon.code),
          entry('/clear', L10nKey.composerSlashClearDesc, BistreUiIcon.newChat),
          if (!ctrl.isStreaming &&
              ctrl.visibleBranchNodes.any((n) => n.role == 'user'))
            entry(
              '/rewind',
              L10nKey.composerSlashRewindDesc,
              BistreUiIcon.rewind,
            ),
          entry('/goal', L10nKey.composerSlashGoalDesc, BistreUiIcon.check),
          entry('/draft', L10nKey.composerSlashDraftDesc, BistreUiIcon.edit),
          if (ctrl.visibleBranchNodes.isNotEmpty) ...[
            entry('/btw', L10nKey.composerSlashBtwDesc, BistreUiIcon.chat),
            if (!ctrl.isStreaming) ...[
              if (ctrl.visibleBranchNodes.last.role == 'assistant') ...[
                entry(
                  '/continue',
                  L10nKey.composerSlashContinueDesc,
                  BistreUiIcon.reply,
                ),
                entry(
                  '/guide',
                  L10nKey.composerSlashGuideDesc,
                  BistreUiIcon.refresh,
                ),
              ],
              entry(
                '/summarize',
                L10nKey.composerSlashSummarizeDesc,
                BistreUiIcon.newChat,
              ),
            ],
          ],
          for (final skill in ctrl.discoveredSkills)
            if (ctrl.catalog.isSkillEnabled(skill.name))
              ComposerTriggerItem(
                token: '/${skill.name}',
                label: '/${skill.name}',
                description: skill.description,
                icon: BistreUiIcon.think,
                badge: l10n.t(L10nKey.settingsTabMemory),
              ),
        ]
      : <ComposerTriggerItem>[
          entry(
            '@mount',
            L10nKey.composerMentionMountDesc,
            BistreUiIcon.folder,
          ),
          entry(
            '@file ',
            L10nKey.composerMentionFileDesc,
            BistreUiIcon.document,
            label: '@file',
          ),
          entry(
            '@diff ',
            L10nKey.composerMentionDiffDesc,
            BistreUiIcon.code,
            label: '@diff',
          ),
          entry(
            '@memory ',
            L10nKey.composerMentionMemoryDesc,
            BistreUiIcon.memory,
            label: '@memory',
          ),
          entry(
            '@thread ',
            L10nKey.composerMentionThreadDesc,
            BistreUiIcon.chat,
            label: '@thread',
          ),
          entry(
            '@mcp ',
            L10nKey.composerMentionMcpDesc,
            BistreUiIcon.server,
            label: '@mcp',
          ),
          for (final (name, isDir) in ctrl.workspaceEntries)
            ComposerTriggerItem(
              token: '@file $name ',
              label: name,
              description: ctrl.workspaceRootPath.trim(),
              icon: isDir ? BistreUiIcon.folder : BistreUiIcon.document,
            ),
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
    final exactToken = '/$q';
    filtered.sort((a, b) {
      final aExact = a.token.toLowerCase() == exactToken ? 0 : 1;
      final bExact = b.token.toLowerCase() == exactToken ? 0 : 1;
      return aExact.compareTo(bExact);
    });
  }
  final promptItems = buildPromptTriggerItems(
    query: query,
    l10n: l10n,
    prompts: ctrl.userPromptTemplates,
  );
  return <ComposerTriggerItem>[...filtered, ...promptItems];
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
