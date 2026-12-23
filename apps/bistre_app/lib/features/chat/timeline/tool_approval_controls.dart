import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart';
import 'tool_timeline_view.dart';

/// Unified approval decision responder matching [FolioController.respondToolApproval].
typedef ToolApprovalResponder = FutureOr<void> Function(
  String callId,
  String decision, {
  String? feedback,
  bool saveAllowlist,
});

typedef _StrCb = FutureOr<void> Function(String);

/// Interactive action bar, collapsible steering comment box, and focus-scoped
/// modifier shortcuts (`Ctrl/Cmd+Enter`, `Ctrl/Cmd+Shift+Enter`) for a pending
/// tool approval card.
class ToolApprovalControls extends StatefulWidget {
  const ToolApprovalControls({
    super.key,
    required this.entry,
    this.isActiveApproval = true,
    this.onToolApproval,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
  });

  final ToolActivityEntry entry;
  final bool isActiveApproval;
  final ToolApprovalResponder? onToolApproval;
  final _StrCb? onApproveOnce, onApproveChat, onDeny, onStop;

  @override
  State<ToolApprovalControls> createState() => _ToolApprovalControlsState();
}

class _ToolApprovalControlsState extends State<ToolApprovalControls> {
  final _fbCtrl = TextEditingController();
  final _fbFocus = FocusNode();
  bool _commentOpen = false, _hasNote = false, _busy = false;

  @override
  void initState() {
    super.initState();
    _fbCtrl.addListener(_onFbChanged);
  }

  @override
  void didUpdateWidget(covariant ToolApprovalControls old) {
    super.didUpdateWidget(old);
    if (old.entry.id != widget.entry.id ||
        old.entry.status != widget.entry.status)
      _busy = false;
  }

  @override
  void dispose() {
    _fbCtrl
      ..removeListener(_onFbChanged)
      ..dispose();
    _fbFocus.dispose();
    super.dispose();
  }

  void _onFbChanged() {
    final has = _fbCtrl.text.trim().isNotEmpty;
    if (has != _hasNote && mounted) setState(() => _hasNote = has);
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
    BistreThemeData t,
    String lbl,
    VoidCallback tap, [
    String? hint,
    int st = 0,
    bool? exp,
  ]) => EngravedButton(
    label: lbl,
    primary: st == 1,
    destructive: st == 2,
    compact: true,
    expanded: exp,
    trailing: widget.isActiveApproval && hint != null
        ? ExcludeSemantics(
            child: bistrePanel(
              t.bgSurface,
              radius: BistreRadius.chip,
              border: t.borderHairline,
              borderWidth: 0.75,
              child: BistreSpacing.xy(
                4,
                1,
              ).pad(InkText.caption(hint, color: t.inkMuted)),
            ),
          )
        : null,
    onPressed: _busy ? null : tap,
  );

  Map<ShortcutActivator, VoidCallback> _scopedBindings() {
    const keys = [LogicalKeyboardKey.enter, LogicalKeyboardKey.numpadEnter];
    const decs = [('approve_once', false), ('approve_for_thread', true)];
    final active =
        widget.isActiveApproval && widget.entry.status == 'awaiting_approval';
    return {
      // Preserve reverse focus traversal across approval buttons when the shell
      // binds Shift+Tab (e.g. toggle_plan_mode).
      const SingleActivator(LogicalKeyboardKey.tab, shift: true): () =>
          FocusManager.instance.primaryFocus?.previousFocus(),
      if (active)
        for (final (d, sh) in decs)
          if (_can(d))
            for (final k in keys)
              for (final m in const [false, true])
                SingleActivator(k, control: !m, meta: m, shift: sh): () =>
                    unawaited(_send(d, _fbCtrl.text)),
    };
  }

  Widget _buildActionBar(BistreThemeData t, BistreLocalizationController l) {
    final px = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) =>
        unawaited(_send(d, _fbCtrl.text, save));
    Widget b(String d, L10nKey k, [String? h, int s = 0]) =>
        _actionBtn(t, l.t(k), () => go(d), h, s);
    final kOk = _hasNote
        ? L10nKey.toolApproveWithNote
        : L10nKey.toolApproveOnce;
    final kNo = _hasNote ? L10nKey.toolDenyWithNote : L10nKey.toolDeny;
    final kSt = _hasNote ? L10nKey.toolStopWithNote : L10nKey.toolStop;
    return CallbackShortcuts(
      bindings: _scopedBindings(),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (_can('approve_once')) b('approve_once', kOk, 'Ctrl+Enter', 1),
          if (_can('approve_for_thread'))
            b(
              'approve_for_thread',
              L10nKey.toolApproveChat,
              'Ctrl+Shift+Enter',
            ),
          if (px.isNotEmpty && _can('approve_once'))
            _actionBtn(
              t,
              l.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': px}),
              () => go('approve_once', true),
            ),
          _actionBtn(
            t,
            l.t(L10nKey.toolComment),
            _toggleComment,
            null,
            0,
            _commentOpen,
          ),
          if (_can('deny')) b('deny', kNo),
          if (_can('stop')) b('stop', kSt, null, 2),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildActionBar(t, l),
        if (_commentOpen) ...[
          const SizedBox(height: 8),
          QuillInput(
            controller: _fbCtrl,
            focusNode: _fbFocus,
            placeholder: l.t(L10nKey.toolFeedbackPlaceholder),
            semanticsLabel: l.t(L10nKey.toolFeedbackLabel),
            minLines: 2,
            maxLines: 3,
            submitOnEnter: false,
            onSubmitted: () {},
          ),
          const SizedBox(height: 4),
          InkText.caption(l.t(L10nKey.toolFeedbackHint), color: t.inkMuted),
        ],
      ],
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
  });

  final ToolActivityEntry entry;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final d = resolveToolPreviewData(entry, l);
    if (d.diff case final diff? when diff.isNotEmpty)
      return ToolDiffViewer(
        diffText: diff,
        callId: entry.id,
        maxHeight: compact ? 140 : 210,
      );
    if (d.shellCmd.isNotEmpty)
      return toolShellCommandBox(
        t,
        l,
        d.shellCmd,
        maxHeight: compact ? 96 : 110,
      );
    final fb = d.args.isNotEmpty
        ? clipText(const JsonEncoder.withIndent('  ').convert(d.args), 1200)
        : clipText(entry.outputText.trim(), 1200);
    return fb.isNotEmpty
        ? toolMonoScrollBox(t, fb, maxHeight: compact ? 110 : 132)
        : const SizedBox.shrink();
  }
}

/// Compact monospace shell command preview with a copy-to-clipboard action.
Widget toolShellCommandBox(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String command, {
  double maxHeight = 110,
}) => toolMonoScrollBox(
  theme,
  command,
  maxHeight: maxHeight,
  color: theme.inkPrimary,
  padding: BistreSpacing.steb(10, 6, 4, 6),
  trailing: BistreIconButton(
    icon: BistreUiIcon.copy,
    size: 12,
    dimension: 26,
    semanticsLabel: l10n.t(L10nKey.chatCodeCopy),
    onPressed: () {
      BistreHaptics.confirm();
      unawaited(Clipboard.setData(ClipboardData(text: command)));
    },
  ),
);

/// Bounded scrollable monospace code box used for shell commands, arguments, and tool output.
Widget toolMonoScrollBox(
  BistreThemeData theme,
  String text, {
  double maxHeight = 132,
  Color? color,
  EdgeInsetsDirectional padding = const EdgeInsetsDirectional.all(8),
  Widget? trailing,
}) {
  final content = ScrollEdgeFade.singleChild(
    fadeColor: theme.bgCanvas,
    child: InkText(
      text,
      role: InkTextRole.codeBlock,
      color: color ?? theme.inkSecondary,
    ),
  ).constrain(maxHeight: maxHeight);
  return bistrePanel(
    theme.bgCanvas,
    radius: BistreRadius.chip,
    child: padding.pad(
      trailing == null
          ? content
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [content.exp, trailing],
            ),
    ),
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
