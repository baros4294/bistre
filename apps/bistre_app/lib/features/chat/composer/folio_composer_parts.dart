import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_toolbar_layout.dart';
import 'composer_trigger_menu.dart';
import 'media_options_control.dart';
import 'thinking_control.dart';

final RegExp _kArgCommandRe = RegExp(
  r'^\s*/(compact|goal|btw|guide|draft)(?:\s+(\S[\s\S]*?))?\s*$',
);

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
    final seconds = _seconds;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        borderRadius: BistreRadius.surface,
        border: Border.all(color: theme.statusWarn.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          BistreSpacing.s12,
          6,
          6,
          6,
        ),
        child: Row(
          children: [
            BistreIcon(BistreUiIcon.refresh, size: 13, color: theme.statusWarn),
            const SizedBox(width: BistreSpacing.s8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkText(
                    widget.attempt == null
                        ? l10n.t(L10nKey.chatBackoffNotice, <String, Object?>{
                            'duration': l10n.formatDuration(seconds * 1000),
                          })
                        : l10n.t(
                            L10nKey.chatBackoffNoticeAttempt,
                            <String, Object?>{
                              'duration': l10n.formatDuration(seconds * 1000),
                              'attempt': widget.attempt,
                            },
                          ),
                    role: InkTextRole.captionMeta,
                    color: theme.inkSecondary,
                  ),
                  if (widget.reasonDetail != null &&
                      widget.reasonDetail!.trim().isNotEmpty)
                    InkText(
                      l10n.tRawKey(widget.reasonDetail!),
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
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
    case '/clear':
      unawaited(ctrl.createNewFolio());
    case '/rewind':
      unawaited(ctrl.rewindLastTurn());
    // These take the rest of the line: the command waits in the field for it.
    case '/goal' || '/btw' || '/guide' || '/draft':
      final typed = '$token ';
      textController.value = TextEditingValue(
        text: typed,
        selection: TextSelection.collapsed(offset: typed.length),
      );
    case '/continue':
      final lastAssistant = ctrl.visibleBranchNodes.reversed
          .where((n) => n.role == 'assistant')
          .firstOrNull;
      if (lastAssistant != null) {
        unawaited(ctrl.continueTurn(lastAssistant));
      } else {
        unawaited(ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage)));
      }
    case '/summarize':
      unawaited(ctrl.summarizeIntoNewChat());
    default:
      final skillName = token.substring(1);
      final skill = ctrl.discoveredSkills
          .where((s) => s.name == skillName)
          .firstOrNull;
      if (skill != null) {
        unawaited(() async {
          final body = await ctrl.loadSkillBody(skill.path);
          if (!isMounted() ||
              body.trim().isEmpty ||
              textController.text.isNotEmpty ||
              textController.value.composing.isValid) {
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

/// The commands that take the rest of the line: `/compact <what to keep>`, `/goal [goal]`
/// (alone it clears the goal), `/btw <question>`, `/guide <direction>` (regenerates the
/// last reply that way), and `/draft [note]` (writes your next message into the field).
/// Returns whether [text] was one.
Future<bool> runComposerArgumentCommand({
  required String text,
  required FolioController ctrl,
  required TextEditingController textController,
  required void Function(String sent) clearSentText,
  required bool Function() isMounted,
}) async {
  final trimmed = text.trim();
  if (trimmed == '/build' || trimmed == '/act') {
    clearSentText(text);
    await ctrl.setActiveThreadMode('act');
    return true;
  }
  if (trimmed == '/plan') {
    clearSentText(text);
    await ctrl.setActiveThreadMode('plan');
    return true;
  }
  final match = _kArgCommandRe.firstMatch(text);
  if (match == null) return false;
  final name = match.group(1)!;
  final rest = match.group(2)?.trim() ?? '';
  if (name != 'goal' && name != 'draft' && rest.isEmpty) return false;
  clearSentText(text);
  switch (name) {
    case 'compact':
      await ctrl.compactActiveThread(instructions: rest);
    case 'goal':
      await ctrl.setThreadGoal(rest);
    case 'guide':
      await ctrl.guideLastReply(rest);
    case 'draft':
      final drafted = await ctrl.draftNextMessage(rest);
      // The draft lands only in an untouched field: typing meanwhile wins.
      if (drafted != null &&
          isMounted() &&
          textController.text.isEmpty &&
          !textController.value.composing.isValid) {
        textController.value = TextEditingValue(
          text: drafted,
          selection: TextSelection.collapsed(offset: drafted.length),
        );
      }
    case _:
      await ctrl.askSideQuestion(rest);
  }
  return true;
}

/// Types the clipboard's text at the cursor, unless it became attachments.
Future<void> pasteIntoComposer({
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required TextEditingController textController,
  required bool Function() isMounted,
  required ValueChanged<String> onTextChanged,
}) async {
  final text = await ctrl.takeComposerPaste(
    textFileName: l10n.t(L10nKey.composerPastedTextName),
    imageFileName: l10n.t(L10nKey.composerPastedImageName),
  );
  if (!isMounted() || text == null || text.isEmpty) return;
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
  if (prefix == '/') {
    final items = <ComposerTriggerItem>[
      ComposerTriggerItem(
        token: '/plan',
        label: '/plan',
        description: l10n.t(L10nKey.composerSlashPlanDesc),
        icon: BistreUiIcon.document,
      ),
      ComposerTriggerItem(
        token: '/act',
        label: '/act',
        description: l10n.t(L10nKey.composerSlashBuildDesc),
        icon: BistreUiIcon.code,
      ),
      ComposerTriggerItem(
        token: '/compact',
        label: '/compact',
        description: l10n.t(L10nKey.composerSlashCompactDesc),
        icon: BistreUiIcon.think,
      ),
      ComposerTriggerItem(
        token: '/tree',
        label: '/tree',
        description: l10n.t(L10nKey.composerSlashTreeDesc),
        icon: BistreUiIcon.branchTree,
      ),
      ComposerTriggerItem(
        token: '/clear',
        label: '/clear',
        description: l10n.t(L10nKey.composerSlashClearDesc),
        icon: BistreUiIcon.newChat,
      ),
      if (!ctrl.isStreaming &&
          ctrl.visibleBranchNodes.any((n) => n.role == 'user'))
        ComposerTriggerItem(
          token: '/rewind',
          label: '/rewind',
          description: l10n.t(L10nKey.composerSlashRewindDesc),
          icon: BistreUiIcon.rewind,
        ),
      ComposerTriggerItem(
        token: '/goal',
        label: '/goal',
        description: l10n.t(L10nKey.composerSlashGoalDesc),
        icon: BistreUiIcon.check,
      ),
      ComposerTriggerItem(
        token: '/draft',
        label: '/draft',
        description: l10n.t(L10nKey.composerSlashDraftDesc),
        icon: BistreUiIcon.edit,
      ),
      if (ctrl.visibleBranchNodes.isNotEmpty) ...[
        ComposerTriggerItem(
          token: '/btw',
          label: '/btw',
          description: l10n.t(L10nKey.composerSlashBtwDesc),
          icon: BistreUiIcon.chat,
        ),
        if (!ctrl.isStreaming) ...[
          if (ctrl.visibleBranchNodes.last.role == 'assistant') ...[
            ComposerTriggerItem(
              token: '/continue',
              label: '/continue',
              description: l10n.t(L10nKey.composerSlashContinueDesc),
              icon: BistreUiIcon.reply,
            ),
            ComposerTriggerItem(
              token: '/guide',
              label: '/guide',
              description: l10n.t(L10nKey.composerSlashGuideDesc),
              icon: BistreUiIcon.refresh,
            ),
          ],
          ComposerTriggerItem(
            token: '/summarize',
            label: '/summarize',
            description: l10n.t(L10nKey.composerSlashSummarizeDesc),
            icon: BistreUiIcon.newChat,
          ),
        ],
      ],
      for (final skill in ctrl.discoveredSkills)
        ComposerTriggerItem(
          token: '/${skill.name}',
          label: '/${skill.name}',
          description: skill.description,
          icon: BistreUiIcon.think,
          badge: l10n.t(L10nKey.settingsTabMemory),
        ),
    ];
    if (q.isEmpty) return items;
    return items
        .where(
          (i) =>
              i.label.toLowerCase().contains(q) ||
              i.description.toLowerCase().contains(q),
        )
        .toList();
  }
  final items = <ComposerTriggerItem>[
    ComposerTriggerItem(
      token: '@mount',
      label: '@mount',
      description: l10n.t(L10nKey.composerMentionMountDesc),
      icon: BistreUiIcon.folder,
    ),
    ComposerTriggerItem(
      token: '@file ',
      label: '@file',
      description: l10n.t(L10nKey.composerMentionFileDesc),
      icon: BistreUiIcon.document,
    ),
    ComposerTriggerItem(
      token: '@diff ',
      label: '@diff',
      description: l10n.t(L10nKey.composerMentionDiffDesc),
      icon: BistreUiIcon.code,
    ),
    ComposerTriggerItem(
      token: '@memory ',
      label: '@memory',
      description: l10n.t(L10nKey.composerMentionMemoryDesc),
      icon: BistreUiIcon.memory,
    ),
    ComposerTriggerItem(
      token: '@thread ',
      label: '@thread',
      description: l10n.t(L10nKey.composerMentionThreadDesc),
      icon: BistreUiIcon.chat,
    ),
    ComposerTriggerItem(
      token: '@mcp ',
      label: '@mcp',
      description: l10n.t(L10nKey.composerMentionMcpDesc),
      icon: BistreUiIcon.server,
    ),
  ];
  final root = ctrl.workspaceRootPath.trim();
  for (final (name, isDir) in ctrl.workspaceEntries) {
    items.add(
      ComposerTriggerItem(
        token: '@file $name ',
        label: name,
        description: root,
        icon: isDir ? BistreUiIcon.folder : BistreUiIcon.document,
      ),
    );
  }
  if (q.isEmpty) return items;
  return items
      .where(
        (i) =>
            i.label.toLowerCase().contains(q) ||
            i.description.toLowerCase().contains(q),
      )
      .toList();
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
