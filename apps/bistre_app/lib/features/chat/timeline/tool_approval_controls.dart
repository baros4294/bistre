import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/overlays/overlay_focus_trap.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'tool_args_cache.dart' show ScopedToolApprovalCallback;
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
    this.onApproveScoped,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
  });

  final ToolActivityEntry entry;
  final bool isActiveApproval;
  final ToolApprovalResponder? onToolApproval;
  final ScopedToolApprovalCallback? onApproveScoped;
  final _StrCb? onApproveOnce, onApproveChat, onDeny, onStop;

  @override
  State<ToolApprovalControls> createState() => _ToolApprovalControlsState();
}

class _ToolApprovalControlsState extends State<ToolApprovalControls> {
  final _fbCtrl = TextEditingController();
  final _fbFocus = FocusNode();
  bool _commentOpen = false, _busy = false, _keys = false;

  @override
  void initState() {
    super.initState();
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
    _fbCtrl.dispose();
    _fbFocus.dispose();
    super.dispose();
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

  bool _can(String d) =>
      widget.onToolApproval != null ||
      widget.onApproveScoped != null ||
      _fb(d) != null;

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
      unawaited(_send('approve_once'));
    } else if (k == LogicalKeyboardKey.tab &&
        sh &&
        _can('approve_for_thread')) {
      unawaited(_send('approve_for_thread'));
    } else if (k == LogicalKeyboardKey.tab && !sh) {
      _toggleComment();
    } else if (k == LogicalKeyboardKey.escape && _can('deny')) {
      _deny();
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
      final scoped = widget.onApproveScoped;
      final clean = t == null || t.isEmpty ? null : t;
      await (r != null
          ? r(widget.entry.id, d, feedback: clean, saveAllowlist: save)
          : scoped != null
          ? scoped(
              widget.entry.threadId,
              widget.entry.runId,
              widget.entry.id,
              d,
            )
          : _fb(d)?.call(widget.entry.id));
    } catch (err, st) {
      FlutterError.reportError(FlutterErrorDetails(exception: err, stack: st));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _deny() => unawaited(_send('deny', _fbCtrl.text));

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final px = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) => unawaited(_send(d, null, save));
    Widget b(
      String lbl,
      VoidCallback tap, [
      String? h,
      int st = 0,
      bool? exp,
    ]) => EngravedButton(
      label: lbl,
      primary: st == 1,
      destructive: st == 2,
      compact: true,
      expanded: exp,
      trailing: widget.isActiveApproval && h != null
          ? DecoratedBox(
              decoration: BoxDecoration(
                color: t.bgSurface,
                borderRadius: BistreRadius.chip,
                border: Border.all(color: t.borderHairline, width: 0.75),
              ),
              child: BistreSpacing.xy(
                4,
                1,
              ).pad(InkText.caption(h, color: t.inkMuted)),
            )
          : null,
      onPressed: _busy ? null : tap,
    );
    Widget k(L10nKey key, VoidCallback tap, [String? h, int s = 0]) =>
        b(l.t(key), tap, h, s);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (_can('approve_once'))
              k(L10nKey.toolApproveOnce, () => go('approve_once'), 'Enter', 1),
            if (_can('approve_for_thread'))
              k(
                L10nKey.toolApproveChat,
                () => go('approve_for_thread'),
                'Shift+Tab',
              ),
            if (px.isNotEmpty && widget.onToolApproval != null)
              b(
                l.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': px}),
                () => go('approve_once', true),
              ),
            b(l.t(L10nKey.toolComment), _toggleComment, 'Tab', 0, _commentOpen),
            if (_can('deny')) k(L10nKey.toolDeny, _deny, 'Esc'),
            if (_can('stop')) k(L10nKey.toolStop, () => go('stop'), null, 2),
          ],
        ),
        if (_commentOpen) ...[
          const SizedBox(height: 8),
          QuillInput(
            controller: _fbCtrl,
            focusNode: _fbFocus,
            placeholder: l.t(L10nKey.toolFeedbackPlaceholder),
            semanticsLabel: l.t(L10nKey.toolFeedbackLabel),
            maxLines: 2,
            onSubmitted: _deny,
          ),
        ],
      ],
    );
  }
}
