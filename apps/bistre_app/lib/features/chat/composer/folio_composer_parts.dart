import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart'
    show buildBannerIconBadge;
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show FolioProgressBar;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart'
    show setMcpToolEnabledFromContext;
import 'composer_slash_commands.dart';
import 'composer_toolbar_layout.dart';
import 'composer_trigger_menu.dart';
import 'context_gauge_ring.dart';
import 'media_options_control.dart';
import 'thinking_control.dart';

export 'composer_slash_commands.dart'
    show flushImeComposition, runComposerArgumentCommand;

/// Bottom composer controls, measured rather than guessed (any locale, any text size). The
/// first form that fits in one row wins:
/// 0. full labels and context ring numbers;
/// 1. full labels and the context ring without its numbers (they stay in its hover card);
/// 2. compact icon-only chips and the label-less ring, then two rows (or two rows on
///    phones while a reply streams: Stop / Queue / Steer).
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
  final List<Widget> Function(bool compact) leading;
  final List<Widget> Function(bool compact) trailing;
  final Widget Function(bool compact) gauge;

  @override
  State<ComposerToolbar> createState() => _ComposerToolbarState();
}

class _ComposerToolbarState extends State<ComposerToolbar> {
  /// Forms measured so far: full labels, then compact icon-only chips and label-less ring.
  static const int _measuredForms = 2;

  /// Bound on remembered states (text size x locale x replying), cleared when exceeded.
  static const int _maxKeys = 8;

  /// One-row width each form needs, per [ComposerToolbar.measureKey].
  final Map<Object, List<double?>> _needs = <Object, List<double?>>{};

  /// The toolbar's width at the last layout.
  double _width = double.infinity;
  bool? _cachedCompact;
  Widget? _cachedLeading;
  Widget? _cachedTrailing;

  @override
  void didUpdateWidget(covariant ComposerToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cachedCompact = null;
    _cachedLeading = null;
    _cachedTrailing = null;
  }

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
    final i = _need.indexWhere((w) => w == null || _width >= w);
    return i < 0 ? _measuredForms : i;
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
    final form = _form, compact = form >= 2;
    if (_cachedCompact != compact ||
        _cachedLeading == null ||
        _cachedTrailing == null) {
      Widget wrap(List<Widget> c, [WrapAlignment a = WrapAlignment.start]) =>
          bistreWrap(
            c,
            runSpacing: BistreSpacing.s4,
            alignment: a,
            center: true,
          );
      _cachedCompact = compact;
      _cachedLeading = wrap(widget.leading(compact));
      // Wraps (end-aligned) when even its own row is too narrow: Steer, Queue, and Stop
      // on a phone.
      _cachedTrailing = wrap(widget.trailing(compact), WrapAlignment.end);
    }
    return FocusTraversalGroup(
      child: ComposerToolbarLayout(
        onMeasured: _onMeasured,
        leading: _cachedLeading!,
        gauge: widget.gauge(form >= 1),
        trailing: _cachedTrailing!,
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
    this.reduceMotionOverride = false,
  });

  final DateTime retryAt;

  /// Which automatic try failed.
  final int? attempt;
  final VoidCallback onRetryNow;
  final String? reasonDetail;
  final bool reduceMotionOverride;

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

  /// Seconds left and initial wait length, counted down by the ticker.
  int _seconds = 0, _totalSeconds = 1;

  void _startTicker() {
    _ticker?.cancel();
    final ms = widget.retryAt.difference(DateTime.now()).inMilliseconds;
    _seconds = ms <= 0 ? 0 : (ms + 999) ~/ 1000;
    _totalSeconds = math.max(1, _seconds);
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
    final rawDur = l10n.formatDuration(_seconds * 1000);
    final dur = Directionality.of(context) == TextDirection.rtl
        ? l10n.isolateLtr(rawDur)
        : rawDur;
    final detail = widget.reasonDetail?.trim() ?? '';
    final progress = (_seconds / _totalSeconds).clamp(0.0, 1.0);
    final bg = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.statusWarn.withValues(alpha: theme.isDark ? 0.08 : 0.045),
            theme.bgCanvas,
          );
    final accent = BistreAccentOption.readableInk(
      theme.statusWarn,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final railColor = theme.reducedEffects ? theme.borderControl : accent;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        border: BorderDirectional(
          top: BorderSide(color: hairline),
          bottom: BorderSide(color: hairline),
          end: BorderSide(color: hairline),
        ),
      ),
      child: Stack(
        children: [
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: 2,
            child: ColoredBox(
              key: const Key('backoff_notice_accent_bar'),
              color: railColor,
            ),
          ),
          bistreColumn([
            BistreSpacing.steb(14, 7, 8, 7).pad(
              bistreRow(
                [
                  buildBannerIconBadge(
                    theme,
                    icon: BistreUiIcon.refresh,
                    color: accent,
                  ),
                  LabelControlLayout(
                    gap: BistreSpacing.s8,
                    label: Semantics(
                      liveRegion: true,
                      child: bistreColumn([
                        InkText.caption(
                          l10n.t(
                            widget.attempt == null
                                ? L10nKey.chatBackoffNotice
                                : L10nKey.chatBackoffNoticeAttempt,
                            {'duration': dur, 'attempt': ?widget.attempt},
                          ),
                          color: theme.inkPrimary,
                          fontWeight: FontWeight.w500,
                          tabularFigures: true,
                        ),
                        if (detail.isNotEmpty)
                          InkText.caption(
                            l10n.tRawKey(detail),
                            color: theme.inkSecondary,
                            singleLine: true,
                          ),
                      ], start: true),
                    ),
                    control: EngravedButton(
                      label: l10n.t(L10nKey.chatActionRetryNow),
                      primary: true,
                      compact: true,
                      onPressed: widget.onRetryNow,
                    ),
                  ).exp,
                ],
                spacing: 10,
                max: true,
              ),
            ),
            FolioProgressBar(
              progress: progress,
              color: accent,
              height: 2,
              borderless: true,
              reduceMotionOverride: widget.reduceMotionOverride,
            ),
          ]),
        ],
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
  if (const {'/btw', '/guide', '/draft'}.contains(token)) {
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
Future<void> pasteIntoComposer(
  FolioController ctrl,
  BistreLocalizationController l10n,
  TextEditingController textController,
  bool Function() isMounted,
  ValueChanged<String> onTextChanged,
) async {
  final targetThreadId = ctrl.activeThread?.id, targetEpoch = ctrl.draftEpoch;
  final text = await ctrl.attachmentController.takeComposerPaste(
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
      ))
    return;
  textController.setTextCollapsed(text, atCursor: true);
  onTextChanged(textController.text);
}

const _continueSpecs = [
  ('/continue', L10nKey.composerSlashContinueDesc, BistreUiIcon.reply),
  ('/guide', L10nKey.composerSlashGuideDesc, BistreUiIcon.refresh),
];
const _idleSpecs = [
  ('/fork', L10nKey.chatActionBranchNewChat, BistreUiIcon.branchTree),
];

/// The slash and mention suggestions the composer offers, ranked by the unified Rust action stream.
List<ComposerTriggerItem> buildComposerTriggerItems(
  String prefix,
  String query,
  BistreLocalizationController l10n,
  FolioController ctrl,
) => buildComposerTriggerResult(prefix, query, l10n, ctrl).items;

/// Ranked slash/mention suggestions paired with the unfiltered candidate count for tabular readouts.
({List<ComposerTriggerItem> items, int totalCount}) buildComposerTriggerResult(
  String prefix,
  String query,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final slashGroup = l10n.t(L10nKey.composerSlashTitle);
  final skillsGroup = l10n.t(L10nKey.skillsHubTitle);
  final mentionGroup = l10n.t(L10nKey.composerMentionTitle);
  final filesGroup = l10n.t(L10nKey.studioTabFiles);
  final chatsGroup = l10n.t(L10nKey.sidebarTabChat);
  final mcpGroup = l10n.t(L10nKey.chatContextMcpPageTitle);
  ComposerTriggerItem entry(
    String t,
    L10nKey d,
    BistreUiIcon i, {
    String? group,
  }) => ComposerTriggerItem(
    token: t,
    label: t.trimRight(),
    description: l10n.t(d),
    icon: i,
    group: group,
  );
  final nodes = ctrl.visibleBranchNodes, idle = !ctrl.isStreaming;
  final isSlash = prefix == '/';
  final candidates = isSlash
      ? <ComposerTriggerItem>[
          for (final (t, d, i) in [
            (
              '/compare',
              L10nKey.composerSlashCompareDesc,
              BistreUiIcon.branchTree,
            ),
            ('/diff', L10nKey.composerSlashDiffDesc, BistreUiIcon.code),
            ('/clear', L10nKey.composerSlashClearDesc, BistreUiIcon.newChat),
            if (idle && nodes.any((n) => n.role == 'user'))
              ('/rewind', L10nKey.composerSlashRewindDesc, BistreUiIcon.rewind),
            ('/draft', L10nKey.composerSlashDraftDesc, BistreUiIcon.edit),
            if (nodes.isNotEmpty) ...[
              ('/btw', L10nKey.composerSlashBtwDesc, BistreUiIcon.chat),
              if (idle && nodes.last.role == 'assistant') ..._continueSpecs,
              if (idle) ..._idleSpecs,
            ],
          ])
            entry(t, d, i, group: slashGroup),
          for (final s in ctrl.catalog.enabledInvokableSkills)
            ComposerTriggerItem(
              token: '/${s.name}',
              label: '/${s.name}',
              description: s.description,
              icon: BistreUiIcon.think,
              badge: skillsGroup,
              group: skillsGroup,
            ),
        ]
      : <ComposerTriggerItem>[
          ComposerTriggerItem(
            token: '@file:',
            label: '@file',
            description: l10n.t(L10nKey.composerMentionFileDesc),
            icon: BistreUiIcon.document,
            badge: 'file',
            group: mentionGroup,
          ),
          ComposerTriggerItem(
            token: '@diff ',
            label: '@diff',
            description: l10n.t(L10nKey.composerMentionDiffDesc),
            icon: BistreUiIcon.code,
            badge: 'diff',
            group: mentionGroup,
          ),
          ComposerTriggerItem(
            token: '@memory ',
            label: '@memory',
            description: l10n.t(L10nKey.composerMentionMemoryDesc),
            icon: BistreUiIcon.bookOpen,
            badge: 'memory',
            group: mentionGroup,
          ),
          ComposerTriggerItem(
            token: '@thread:',
            label: '@thread',
            description: l10n.t(L10nKey.composerMentionThreadDesc),
            icon: BistreUiIcon.chat,
            badge: 'thread',
            group: mentionGroup,
          ),
          ComposerTriggerItem(
            token: '@mcp:',
            label: '@mcp',
            description: l10n.t(L10nKey.composerMentionMcpDesc),
            icon: BistreUiIcon.server,
            badge: 'mcp',
            group: mentionGroup,
          ),
          entry(
            '@mount',
            L10nKey.composerMentionMountDesc,
            BistreUiIcon.folder,
            group: mentionGroup,
          ),
          for (final (name, isDir)
              in ctrl.threadWorkspaceController.workspaceEntries)
            ComposerTriggerItem(
              token: isDir ? '@file:$name/' : '@file:$name ',
              label: '@file:$name',
              description: ctrl.workspaceRootPath.trim(),
              icon: isDir ? BistreUiIcon.folder : BistreUiIcon.document,
              group: filesGroup,
              descriptionDirection: TextDirection.ltr,
            ),
          for (final t
              in ctrl.threads
                  .where((t) => t.id != ctrl.activeThread?.id)
                  .take(5))
            ComposerTriggerItem(
              token: '@thread:${t.id} ',
              label: '@thread:${t.title}',
              description: t.id,
              icon: BistreUiIcon.chat,
              badge: 'thread',
              group: chatsGroup,
            ),
          for (final srv in ctrl.mcpServers.where((s) => s.enabled))
            ComposerTriggerItem(
              token: '@mcp:${srv.id} ',
              label: '@mcp:${srv.name}',
              description: srv.id,
              icon: BistreUiIcon.server,
              badge: 'mcp',
              group: mcpGroup,
            ),
        ];

  final byId = <String, ComposerTriggerItem>{};
  final inputs = <ActionItemInput>[];
  for (var i = 0; i < candidates.length; i++) {
    final c = candidates[i];
    final id = 'c:$i';
    byId[id] = c;
    inputs.add(
      ActionItemInput(
        id: id,
        trigger: isSlash ? ActionTriggerKind.slash : ActionTriggerKind.mention,
        source: isSlash
            ? (c.group == skillsGroup
                  ? ActionSourceKind.skill
                  : ActionSourceKind.slashCommand)
            : (c.badge != null
                  ? ActionSourceKind.mentionKind
                  : ActionSourceKind.workspaceFile),
        token: c.token,
        label: c.label,
        description: c.description,
        badge: c.badge ?? '',
      ),
    );
  }
  final proj = queryActionStream(
    trigger: isSlash ? ActionTriggerKind.slash : ActionTriggerKind.mention,
    query: query,
    items: inputs,
  );
  return (
    items: <ComposerTriggerItem>[
      for (final item in proj.items)
        if (byId[item.id] case final candidate?) candidate,
    ],
    totalCount: candidates.length,
  );
}

/// Builds the Thinking depth control when the active model supports text reasoning.
Widget? buildComposerThinkingControl(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) => info == null || (info.writesText && info.reasoning != false)
    ? ThinkingControl(
        compact: compact,
        value: ctrl.settings.reasoningEffort,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        disabledLevels: ctrl.disabledThinkingLevels,
        onChanged: (v) => unawaited(ctrl.setReasoningEffort(v)),
      )
    : null;

/// Builds the Media format control when the active model exposes media options.
Widget? buildComposerMediaControl(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) => info != null && info.hasMediaChoices
    ? MediaOptionsControl(
        compact: compact,
        info: info,
        value: ctrl.mediaOptions,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => unawaited(ctrl.setMediaOptions(v)),
      )
    : null;

/// The composer chips the active model's catalog entry calls for. Each shows for what the
/// model does: a model that thinks and draws shows both; an unknown model keeps Thinking.
List<Widget> buildComposerModelControls(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) {
  final thinking = buildComposerThinkingControl(ctrl, info, compact: compact);
  final media = buildComposerMediaControl(ctrl, info, compact: compact);
  return <Widget>[
    ?thinking,
    if (media != null) ...[
      if (thinking != null) const SizedBox(width: 2),
      media,
    ],
  ];
}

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
    loadWithDraft: () =>
        ctrl.threadBranchController.contextBreakdownWithDraft(draftText()),
    onShorten: () =>
        unawaited(ctrl.threadBranchController.compactActiveThread()),
    onOpenPrices: () => ctrl.openSettings(SettingsTab.trust),
    skillsState: ctrl.memoryCronController.skillsState,
    onToggleMcpTool: (s, t, e) => setMcpToolEnabledFromContext(ctrl, s, t, e),
  ),
);
