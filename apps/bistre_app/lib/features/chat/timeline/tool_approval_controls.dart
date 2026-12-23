import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/overlay_focus_trap.dart';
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

/// Interactive action bar, collapsible steering comment box, and scoped keyboard shortcuts
/// (`Enter`, `Shift+Tab`, `Tab`, `Esc`) for a pending tool approval card.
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
  bool _commentOpen = false, _hasNote = false, _busy = false, _keys = false;

  @override
  void initState() {
    super.initState();
    _fbCtrl.addListener(_onFbChanged);
    _syncKeys();
  }

  @override
  void didUpdateWidget(covariant ToolApprovalControls old) {
    super.didUpdateWidget(old);
    if (old.entry.id != widget.entry.id ||
        old.entry.status != widget.entry.status)
      _busy = false;
    _syncKeys();
  }

  @override
  void dispose() {
    if (_keys) HardwareKeyboard.instance.removeHandler(_onKey);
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

  void _syncKeys() {
    final on =
        widget.isActiveApproval && widget.entry.status == 'awaiting_approval';
    if (on == _keys) return;
    final kb = HardwareKeyboard.instance;
    on ? kb.addHandler(_onKey) : kb.removeHandler(_onKey);
    _keys = on;
  }

  bool _blocked() {
    if (!mounted || _busy || !widget.isActiveApproval) return true;
    if (ModalRoute.of(context)?.isCurrent == false) return true;
    final c = FocusManager.instance.primaryFocus?.context;
    return c != null &&
        c.mounted &&
        (c.widget is EditableText ||
            c.findAncestorWidgetOfExactType<EditableText>() != null ||
            c.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>() != null);
  }

  _StrCb? _fb(String d) => switch (d) {
    'approve_once' => widget.onApproveOnce,
    'approve_for_thread' => widget.onApproveChat,
    'deny' => widget.onDeny,
    'stop' => widget.onStop,
    _ => null,
  };

  bool _can(String d) => widget.onToolApproval != null || _fb(d) != null;

  bool _onKey(KeyEvent e) {
    final kb = HardwareKeyboard.instance;
    if (e is! KeyDownEvent ||
        _blocked() ||
        kb.isControlPressed ||
        kb.isAltPressed ||
        kb.isMetaPressed)
      return false;
    final k = e.logicalKey, sh = kb.isShiftPressed;
    final enter =
        k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter;
    if (enter && !sh && _can('approve_once')) {
      unawaited(_send('approve_once', _fbCtrl.text));
    } else if (k == LogicalKeyboardKey.tab &&
        sh &&
        _can('approve_for_thread')) {
      unawaited(_send('approve_for_thread', _fbCtrl.text));
    } else if (k == LogicalKeyboardKey.tab && !sh) {
      _toggleComment();
    } else if (k == LogicalKeyboardKey.escape && _can('deny')) {
      unawaited(_send('deny', _fbCtrl.text));
    } else {
      return false;
    }
    return true;
  }

  void _toggleComment() {
    if (_busy) return;
    setState(() => _commentOpen = !_commentOpen);
    if (_commentOpen) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => mounted && _commentOpen ? _fbFocus.requestFocus() : null,
      );
    }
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
        ? bistrePanel(
            t.bgSurface,
            radius: BistreRadius.chip,
            border: t.borderHairline,
            child: BistreSpacing.xy(
              4,
              1,
            ).pad(InkText.caption(hint, color: t.inkMuted)),
          )
        : null,
    onPressed: _busy ? null : tap,
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final px = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) =>
        unawaited(_send(d, _fbCtrl.text, save));
    List<Widget> decisionBtns(List<(String, L10nKey, String?, int)> items) => [
      for (final (d, key, hint, st) in items)
        if (_can(d)) _actionBtn(t, l.t(key), () => go(d), hint, st),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            ...decisionBtns([
              (
                'approve_once',
                _hasNote
                    ? L10nKey.toolApproveWithNote
                    : L10nKey.toolApproveOnce,
                'Enter',
                1,
              ),
              ('approve_for_thread', L10nKey.toolApproveChat, 'Shift+Tab', 0),
            ]),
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
              'Tab',
              0,
              _commentOpen,
            ),
            ...decisionBtns([
              (
                'deny',
                _hasNote ? L10nKey.toolDenyWithNote : L10nKey.toolDeny,
                'Esc',
                0,
              ),
              (
                'stop',
                _hasNote ? L10nKey.toolStopWithNote : L10nKey.toolStop,
                null,
                2,
              ),
            ]),
          ],
        ),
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
    final raw = entry.argumentsJson.trim().isNotEmpty
        ? entry.argumentsJson
        : entry.outputText;
    final args = memoizedDecodeToolArgs(entry.id, raw);
    final rawDiff = entry.diffText?.trim() ?? '';
    final diff = rawDiff.isNotEmpty
        ? rawDiff
        : synthesizePendingEditDiff(entry.toolName, args, l);
    if (diff != null && diff.isNotEmpty) {
      return ToolDiffViewer(
        diffText: diff,
        callId: entry.id,
        maxHeight: compact ? 140 : 210,
      );
    }
    final cmd = isShellTool(entry.toolName.toLowerCase())
        ? (args['command'] as String? ?? args['cmd'] as String? ?? '').trim()
        : '';
    if (cmd.isNotEmpty)
      return toolShellCommandBox(t, l, cmd, maxHeight: compact ? 96 : 110);
    final fb = args.isNotEmpty
        ? clipText(const JsonEncoder.withIndent('  ').convert(args), 1200)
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
  if (path.isNotEmpty)
    buf
      ..writeln('--- $path')
      ..writeln('+++ $path');
  void emit(String p, String s) {
    final lines = s.split('\n');
    for (final line in lines.take(80)) buf.writeln('$p$line');
    if (lines.length > 80) {
      buf.writeln(
        l10n.t(L10nKey.chatActivityDiffMoreLines, {'count': lines.length - 80}),
      );
    }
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
    for (var i = 0; i < edits.length; i++) {
      if (edits[i] case final Map<String, Object?> item) {
        buf.writeln('@@ edit ${i + 1} @@');
        writePair(item);
      }
    }
    return buf.toString().trimRight();
  }
  return writePair(args, content: true) ? buf.toString().trimRight() : null;
}
