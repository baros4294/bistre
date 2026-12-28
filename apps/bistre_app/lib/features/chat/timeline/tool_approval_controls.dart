import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart';
import 'tool_approval_split_button.dart';
import 'tool_timeline_view.dart';

/// Unified approval decision responder matching [FolioController.respondToolApproval].
typedef ToolApprovalResponder = FutureOr<void> Function(
  String callId,
  String decision, {
  String? feedback,
  bool saveAllowlist,
});

typedef _StrCb = FutureOr<void> Function(String);

enum _ApprovalButtonTone { secondary, primary, destructive }

/// Closed risk classification for pending tool approval previews and banners.
enum ToolApprovalRiskLevel { destructive, workspaceWrite, standard }

/// Pure risk classifier shared by main-chat and subagent approval surfaces.
ToolApprovalRiskLevel classifyToolApprovalRisk(ToolActivityEntry entry) {
  final lower = entry.toolName.toLowerCase();
  if (entry.riskTier == 'tier2_destructive' ||
      lower == 'fs_delete' ||
      isShellTool(lower)) {
    return ToolApprovalRiskLevel.destructive;
  }
  if (entry.riskTier == 'tier1_workspace_write' || isEditTool(lower)) {
    return ToolApprovalRiskLevel.workspaceWrite;
  }
  return ToolApprovalRiskLevel.standard;
}

/// Resolves the raw semantic risk accent (before High Contrast promotion).
Color resolveToolApprovalRiskAccent(
  BistreThemeData theme,
  ToolActivityEntry entry, {
  Color? standardColor,
}) => switch (classifyToolApprovalRisk(entry)) {
  ToolApprovalRiskLevel.destructive => theme.statusErr,
  ToolApprovalRiskLevel.workspaceWrite => theme.statusWarn,
  ToolApprovalRiskLevel.standard => standardColor ?? theme.accentBrass,
};

/// Resolves the directional start-edge rail color for a pending tool approval.
Color resolveToolApprovalRiskRailColor(
  BistreThemeData theme,
  ToolActivityEntry entry, {
  Color? standardColor,
}) => theme.reducedEffects
    ? theme.borderControl
    : resolveToolApprovalRiskAccent(theme, entry, standardColor: standardColor);

/// Interactive action bar, collapsible steering comment box, and focus-scoped
/// modifier shortcuts (`Ctrl/Cmd+Enter`, `Ctrl/Cmd+Shift+Enter`) for a pending
/// tool approval card.
class ToolApprovalControls extends StatefulWidget {
  const ToolApprovalControls({
    super.key,
    required this.entry,
    this.isActiveApproval = true,
    this.reduceMotionOverride = false,
    this.onToolApproval,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
  });

  final ToolActivityEntry entry;
  final bool isActiveApproval, reduceMotionOverride;
  final ToolApprovalResponder? onToolApproval;
  final _StrCb? onApproveOnce, onApproveChat, onDeny, onStop;

  @override
  State<ToolApprovalControls> createState() => _ToolApprovalControlsState();
}

class _ToolApprovalControlsState extends State<ToolApprovalControls> {
  final _fbCtrl = TextEditingController();
  final _fbFocus = FocusNode();
  bool _commentOpen = false, _busy = false;

  @override
  void didUpdateWidget(covariant ToolApprovalControls old) {
    super.didUpdateWidget(old);
    if (old.entry.id != widget.entry.id ||
        old.entry.status != widget.entry.status)
      _busy = false;
  }

  @override
  void dispose() {
    _fbCtrl.dispose();
    _fbFocus.dispose();
    super.dispose();
  }

  _StrCb? _fb(String d) => switch (d) {
    'approve_once' => widget.onApproveOnce,
    'approve_for_thread' => widget.onApproveChat,
    'deny' => widget.onDeny,
    'stop' => widget.onStop,
    _ => null,
  };

  bool _can(String d) => widget.onToolApproval != null || _fb(d) != null;

  void _toggleComment() {
    if (_busy) return;
    setState(() => _commentOpen = !_commentOpen);
    if (_commentOpen)
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => mounted && _commentOpen ? _fbFocus.requestFocus() : null,
      );
  }

  Future<void> _send(String d, [String? fb, bool save = false]) async {
    if (_busy) return;
    setState(() => _busy = true);
    final t = fb?.trim();
    (d == 'deny' || d == 'stop'
        ? BistreHaptics.boundary
        : BistreHaptics.confirm)();
    try {
      final r = widget.onToolApproval;
      final clean = t == null || t.isEmpty ? null : t;
      await (r != null
          ? r(widget.entry.id, d, feedback: clean, saveAllowlist: save)
          : _fb(d)?.call(widget.entry.id));
    } catch (err, st) {
      FlutterError.reportError(FlutterErrorDetails(exception: err, stack: st));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _actionBtn(
    String label,
    VoidCallback onTap, {
    String? hint,
    _ApprovalButtonTone tone = _ApprovalButtonTone.secondary,
    bool? expanded,
    BistreUiIcon? icon,
  }) {
    final (primary, destructive, borderless) = switch (tone) {
      _ApprovalButtonTone.primary => (true, false, false),
      _ApprovalButtonTone.destructive => (false, true, true),
      _ApprovalButtonTone.secondary => (false, false, true),
    };
    final btn = AdaptiveTapTarget(
      compact: true,
      child: EngravedButton(
        label: label,
        icon: icon,
        primary: primary,
        destructive: destructive,
        borderless: borderless,
        compact: true,
        expanded: expanded,
        onPressed: _busy ? null : onTap,
      ),
    );
    if (!widget.isActiveApproval || hint == null) return btn;
    return HoverHint(message: label, shortcut: hint, child: btn);
  }

  Map<ShortcutActivator, VoidCallback> _scopedBindings() {
    const keys = [LogicalKeyboardKey.enter, LogicalKeyboardKey.numpadEnter];
    const decs = [('approve_once', false), ('approve_for_thread', true)];
    if (!widget.isActiveApproval ||
        widget.entry.status != 'awaiting_approval') {
      return const {};
    }
    return {
      for (final (d, sh) in decs)
        if (_can(d))
          for (final k in keys)
            for (final m in const [false, true])
              SingleActivator(k, control: !m, meta: m, shift: sh): () =>
                  unawaited(_send(d, _fbCtrl.text)),
    };
  }

  Widget _buildActionBar(
    BistreThemeData t,
    BistreLocalizationController l,
    bool hasNote,
  ) {
    final px = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) =>
        unawaited(_send(d, _fbCtrl.text, save));
    Widget decisionBtn(
      String decision,
      L10nKey key, {
      String? hint,
      _ApprovalButtonTone tone = _ApprovalButtonTone.secondary,
      BistreUiIcon? icon,
    }) => _actionBtn(
      l.t(key),
      () => go(decision),
      hint: hint,
      tone: tone,
      icon: icon,
    );
    final approveKey = hasNote
        ? L10nKey.toolApproveWithNote
        : L10nKey.toolApproveOnce;
    final denyKey = hasNote ? L10nKey.toolDenyWithNote : L10nKey.toolDeny;
    final stopKey = hasNote ? L10nKey.toolStopWithNote : L10nKey.toolStop;
    final scopeItems = <ApproveScopeItem>[
      if (_can('approve_for_thread'))
        ApproveScopeItem(
          key: const Key('tool_approval_scope_chat'),
          label: l.t(L10nKey.toolApproveChat),
          icon: BistreUiIcon.chat,
          shortcutHint: 'Ctrl+Shift+Enter',
          onSelect: () => go('approve_for_thread'),
        ),
      if (px.isNotEmpty && _can('approve_once'))
        ApproveScopeItem(
          key: const Key('tool_approval_scope_prefix'),
          label: l.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': px}),
          icon: BistreUiIcon.shield,
          onSelect: () => go('approve_once', true),
        ),
    ];
    return bistreWrap(
      [
        if (_can('approve_once'))
          AdaptiveTapTarget(
            compact: true,
            child: ApproveSplitButton(
              label: l.t(approveKey),
              hint: widget.isActiveApproval ? 'Ctrl+Enter' : null,
              scopeMenuLabel: l.t(L10nKey.toolApproveOptions),
              busy: _busy,
              reduceMotionOverride: widget.reduceMotionOverride,
              scopeItems: scopeItems,
              onPrimary: () => go('approve_once'),
            ),
          )
        else if (_can('approve_for_thread'))
          decisionBtn(
            'approve_for_thread',
            L10nKey.toolApproveChat,
            hint: 'Ctrl+Shift+Enter',
            tone: _ApprovalButtonTone.primary,
            icon: BistreUiIcon.check,
          ),
        _actionBtn(
          l.t(L10nKey.toolComment),
          _toggleComment,
          expanded: _commentOpen,
          icon: BistreUiIcon.edit,
        ),
        if (_can('deny'))
          decisionBtn('deny', denyKey, icon: BistreUiIcon.close),
        if (_can('stop'))
          decisionBtn(
            'stop',
            stopKey,
            tone: _ApprovalButtonTone.destructive,
            icon: BistreUiIcon.stop,
          ),
      ],
      spacing: 8,
      runSpacing: 8,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    return CallbackShortcuts(
      bindings: _scopedBindings(),
      child: bistreColumn([
        ValueListenableBuilder(
          valueListenable: _fbCtrl,
          builder: (_, v, _) => _buildActionBar(t, l, v.text.trim().isNotEmpty),
        ),
        DisclosureReveal(
          open: _commentOpen,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: BistreSpacing.only(t: 8).pad(
            bistreColumn([
              QuillInput(
                controller: _fbCtrl,
                focusNode: _fbFocus,
                placeholder: l.t(L10nKey.toolFeedbackPlaceholder),
                semanticsLabel: l.t(L10nKey.toolFeedbackLabel),
                minLines: 2,
                maxLines: 3,
                submitOnEnter: false,
                onSubmitted: () {
                  if (widget.isActiveApproval &&
                      widget.entry.status == 'awaiting_approval' &&
                      _can('approve_once')) {
                    unawaited(_send('approve_once', _fbCtrl.text));
                  }
                },
              ),
              const SizedBox(height: 4),
              InkText.caption(l.t(L10nKey.toolFeedbackHint), color: t.inkMuted),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Resolves decoded args, effective diff, and shell command for a tool entry.
({Map<String, Object?> args, String? diff, String shellCmd})
resolveToolPreviewData(
  ToolActivityEntry e,
  BistreLocalizationController l, {
  bool synthesizeDiff = true,
}) {
  final raw = e.argumentsJson.trim().isNotEmpty
      ? e.argumentsJson
      : (synthesizeDiff ? e.outputText : '');
  final args = memoizedDecodeToolArgs(e.id, raw),
      rawDiff = e.diffText?.trim() ?? '';
  final diff = rawDiff.isNotEmpty
      ? rawDiff
      : (synthesizeDiff
            ? synthesizePendingEditDiff(e.toolName, args, l)
            : null);
  final cmd = isShellTool(e.toolName.toLowerCase())
      ? (args['command'] as String? ?? args['cmd'] as String? ?? '').trim()
      : '';
  return (args: args, diff: diff, shellCmd: cmd);
}

/// Shared bounded payload preview for pending main-chat and subagent tool approvals.
class ToolApprovalPreview extends StatelessWidget {
  const ToolApprovalPreview({
    super.key,
    required this.entry,
    this.compact = false,
    this.frameless = false,
    this.reduceMotionOverride = false,
  });

  final ToolActivityEntry entry;
  final bool compact, frameless, reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final d = resolveToolPreviewData(entry, l);
    final riskRail = resolveToolApprovalRiskRailColor(t, entry);
    final riskInk = BistreAccentOption.readableInk(
      riskRail,
      <Color>[t.bgCanvas, t.bgSurface],
      t.inkPrimary,
      minRatio: t.reducedEffects ? 7.0 : 4.5,
    );
    if (d.diff case final diff? when diff.isNotEmpty) {
      final path = (d.args['path'] ?? d.args['from'] ?? '').toString().trim();
      return ToolDiffViewer(
        diffText: diff,
        callId: entry.id,
        filePath: path.isNotEmpty ? path : null,
        maxHeight: compact ? 140 : 210,
        frameless: frameless,
      );
    }
    if (d.shellCmd.isNotEmpty) {
      return toolShellCommandBox(
        t,
        l,
        d.shellCmd,
        maxHeight: compact ? 96 : 110,
        frameless: frameless,
        reduceMotionOverride: reduceMotionOverride,
        startRailColor: riskRail,
        headerColor: riskInk,
      );
    }
    final fb = d.args.isNotEmpty
        ? clipText(const JsonEncoder.withIndent('  ').convert(d.args), 1200)
        : clipText(entry.outputText.trim(), 1200);
    return fb.isNotEmpty
        ? toolMonoScrollBox(
            t,
            fb,
            maxHeight: compact ? 110 : 132,
            frameless: frameless,
            headerLabel: l.t(L10nKey.studioTelemetryPayload),
            headerColor: riskInk,
            copySemanticsLabel: l.t(L10nKey.chatCodeCopy),
            copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
            reduceMotionOverride: reduceMotionOverride,
            startRailColor: riskRail,
            onCopy: () {
              BistreHaptics.confirm();
              unawaited(Clipboard.setData(ClipboardData(text: fb)));
            },
          )
        : const SizedBox.shrink();
  }
}

/// Compact monospace shell command preview with a copy-to-clipboard action.
Widget toolShellCommandBox(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String command, {
  double maxHeight = 110,
  bool frameless = false,
  bool reduceMotionOverride = false,
  Color? startRailColor,
  Color? headerColor,
}) => toolMonoScrollBox(
  theme,
  command,
  maxHeight: maxHeight,
  frameless: frameless,
  color: theme.inkPrimary,
  headerLabel: l10n.t(L10nKey.toolNameShell),
  headerColor: headerColor,
  copySemanticsLabel: l10n.t(L10nKey.chatCodeCopy),
  copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
  reduceMotionOverride: reduceMotionOverride,
  startRailColor: startRailColor ?? theme.accentBrass,
  onCopy: () {
    BistreHaptics.confirm();
    unawaited(Clipboard.setData(ClipboardData(text: command)));
  },
);

/// Bounded scrollable monospace code box for shell commands, payloads, and tool output.
Widget toolMonoScrollBox(
  BistreThemeData theme,
  String text, {
  double maxHeight = 132,
  bool frameless = false,
  Color? color,
  EdgeInsetsDirectional padding = const EdgeInsetsDirectional.all(8),
  Widget? trailing,
  String? headerLabel,
  Color? headerColor,
  String? copySemanticsLabel,
  String? copiedSemanticsLabel,
  VoidCallback? onCopy,
  bool reduceMotionOverride = false,
  Color? startRailColor,
}) {
  final div = theme.reducedEffects ? theme.borderControl : theme.borderHairline;
  final bg = frameless
      ? theme.surfaceWash(theme.bgCanvas, darkAlpha: 0.65, lightAlpha: 0.55)
      : theme.surfaceWash(theme.bgSurface, darkAlpha: 0.50, lightAlpha: 0.45);
  final resolvedInk = theme.reducedEffects
      ? BistreAccentOption.readableInk(
          color ?? theme.inkPrimary,
          <Color>[bg],
          theme.inkPrimary,
          minRatio: 7.0,
        )
      : (color ?? theme.inkSecondary);
  final resolvedHeader = theme.reducedEffects
      ? BistreAccentOption.readableInk(
          headerColor ?? theme.inkPrimary,
          <Color>[bg],
          theme.inkPrimary,
          minRatio: 7.0,
        )
      : headerColor;
  final mono = Directionality(
    textDirection: TextDirection.ltr,
    child: FocusableHorizontalScroller(
      fadeColor: bg,
      child: InkText(
        text,
        role: InkTextRole.codeBlock,
        color: resolvedInk,
        textDirection: TextDirection.ltr,
      ),
    ),
  );
  final body = padding.pad(
    ScrollEdgeFade.singleChild(
      fadeColor: bg,
      child: mono,
    ).constrain(maxHeight: maxHeight),
  );
  final content = _buildMonoBoxContent(
    theme,
    div: div,
    body: body,
    trailing: trailing,
    headerLabel: headerLabel,
    headerColor: resolvedHeader,
    copySemanticsLabel: copySemanticsLabel,
    copiedSemanticsLabel: copiedSemanticsLabel,
    onCopy: onCopy,
    reduceMotionOverride: reduceMotionOverride,
  );
  return DecoratedBox(
    decoration: BoxDecoration(
      color: bg,
      border: BorderDirectional(
        start: startRailColor == null
            ? BorderSide.none
            : BorderSide(
                color: theme.reducedEffects
                    ? theme.borderControl
                    : startRailColor,
                width: 2.5,
              ),
        top: BorderSide(color: div),
        bottom: BorderSide(color: div),
      ),
    ),
    child: content,
  );
}

Widget _buildMonoBoxContent(
  BistreThemeData theme, {
  required Color div,
  required Widget body,
  Widget? trailing,
  String? headerLabel,
  Color? headerColor,
  String? copySemanticsLabel,
  String? copiedSemanticsLabel,
  VoidCallback? onCopy,
  bool reduceMotionOverride = false,
}) {
  if (headerLabel == null && onCopy == null) {
    if (trailing == null) return body;
    return bistreRow(
      [body.exp, trailing],
      max: true,
      crossAxisAlignment: CrossAxisAlignment.start,
    );
  }
  return BistreActionRow(
    builder: (ctx, hovered, focused) => bistreColumn([
      BistreSpacing.steb(8, 3, 4, 3).pad(
        bistreRow([
          InkText(
            headerLabel ?? '',
            role: InkTextRole.sectionEyebrow,
            color: headerColor ?? theme.inkMuted,
            singleLine: true,
          ).exp,
          if (onCopy != null)
            RestAccessibleActions(
              visible: hovered || focused || isTouchViewport(ctx),
              collapseWhenHidden: false,
              reduceMotionOverride: reduceMotionOverride,
              child: AdaptiveTapTarget(
                compact: true,
                child: BistreCopyIconButton(
                  size: 12,
                  dimension: 26,
                  semanticsLabel: copySemanticsLabel ?? '',
                  copiedSemanticsLabel: copiedSemanticsLabel,
                  onCopy: onCopy,
                ),
              ),
            ),
        ], max: true),
      ),
      FolioDivider(color: div),
      body,
    ], max: true),
  );
}

/// Synthesizes a clean unified diff preview for a pending `awaiting_approval` edit or write
/// tool call when core has not emitted `diffText` yet (prevents raw JSON dumps on approval).
String? synthesizePendingEditDiff(
  String toolName,
  Map<String, Object?> args,
  BistreLocalizationController l10n,
) {
  if (!isEditTool(toolName.toLowerCase())) return null;
  final path = (args['path'] as String? ?? '').trim();
  final buf = StringBuffer();
  if (path.isNotEmpty) buf.writeln('--- $path\n+++ $path');
  void emit(String p, String s) {
    final lines = s.split('\n');
    for (final line in lines.take(80)) buf.writeln('$p$line');
    if (lines.length > 80)
      buf.writeln(
        l10n.t(L10nKey.chatActivityDiffMoreLines, {'count': lines.length - 80}),
      );
  }

  bool writePair(Map<String, Object?> m, {bool content = false}) {
    final oldStr = '${m['old_string'] ?? m['old_text'] ?? m['old'] ?? ''}';
    final newStr =
        '${m['new_string'] ?? m['new_text'] ?? m['new'] ?? (content ? m['content'] : null) ?? ''}';
    if (oldStr.isNotEmpty) emit('-', oldStr);
    if (newStr.isNotEmpty) emit('+', newStr);
    return oldStr.isNotEmpty || newStr.isNotEmpty;
  }

  if (args['edits'] case final List<Object?> edits when edits.isNotEmpty) {
    for (var i = 0; i < edits.length; i++)
      if (edits[i] case final Map<String, Object?> item) {
        buf.writeln('@@ edit ${i + 1} @@');
        writePair(item);
      }
    return buf.toString().trimRight();
  }
  return writePair(args, content: true) ? buf.toString().trimRight() : null;
}
