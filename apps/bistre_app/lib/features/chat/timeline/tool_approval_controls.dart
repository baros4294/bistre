import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/overlays/overlay_focus_trap.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'tool_timeline_view.dart';

/// Unified approval decision responder matching [FolioController.respondToolApproval].
typedef ToolApprovalResponder = FutureOr<void> Function(
  String callId,
  String decision, {
  String? feedback,
  bool saveAllowlist,
});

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
  final FutureOr<void> Function(String)? onApproveOnce,
      onApproveChat,
      onDeny,
      onStop;

  @override
  State<ToolApprovalControls> createState() => _ToolApprovalControlsState();
}

class _ToolApprovalControlsState extends State<ToolApprovalControls> {
  final _feedbackCtrl = TextEditingController();
  final _feedbackFocus = FocusNode();
  bool _commentOpen = false, _submitting = false, _keyAttached = false;

  @override
  void initState() {
    super.initState();
    _syncKeys();
  }

  @override
  void didUpdateWidget(covariant ToolApprovalControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id ||
        oldWidget.entry.status != widget.entry.status) {
      _submitting = false;
    }
    _syncKeys();
  }

  @override
  void dispose() {
    if (_keyAttached) HardwareKeyboard.instance.removeHandler(_onKey);
    _feedbackCtrl.dispose();
    _feedbackFocus.dispose();
    super.dispose();
  }

  void _syncKeys() {
    final active =
        widget.isActiveApproval && widget.entry.status == 'awaiting_approval';
    if (active == _keyAttached) return;
    (active
        ? HardwareKeyboard.instance.addHandler
        : HardwareKeyboard.instance.removeHandler)(_onKey);
    _keyAttached = active;
  }

  bool _blocked() {
    if (!mounted || _submitting || !widget.isActiveApproval) return true;
    if (ModalRoute.of(context)?.isCurrent == false) return true;
    final ctx = FocusManager.instance.primaryFocus?.context;
    return ctx != null &&
        ctx.mounted &&
        (ctx.widget is EditableText ||
            ctx.findAncestorWidgetOfExactType<EditableText>() != null ||
            ctx.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>() !=
                null);
  }

  FutureOr<void> Function(String)? _fallback(String d) => switch (d) {
    'approve_once' => widget.onApproveOnce,
    'approve_for_thread' => widget.onApproveChat,
    'deny' => widget.onDeny,
    'stop' => widget.onStop,
    _ => null,
  };

  bool _can(String d) => widget.onToolApproval != null || _fallback(d) != null;

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || _blocked()) return false;
    final kb = HardwareKeyboard.instance, k = event.logicalKey;
    if (kb.isControlPressed || kb.isAltPressed || kb.isMetaPressed) {
      return false;
    }
    final sh = kb.isShiftPressed;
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
    if (_submitting) return;
    setState(() => _commentOpen = !_commentOpen);
    if (_commentOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _commentOpen) _feedbackFocus.requestFocus();
      });
    }
  }

  Future<void> _send(String d, [String? feedback, bool save = false]) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    final fb = feedback?.trim();
    (d == 'deny' || d == 'stop'
        ? BistreHaptics.boundary
        : BistreHaptics.confirm)();
    try {
      final r = widget.onToolApproval;
      final clean = fb == null || fb.isEmpty ? null : fb;
      await (r != null
          ? r(widget.entry.id, d, feedback: clean, saveAllowlist: save)
          : _fallback(d)?.call(widget.entry.id));
    } catch (err, st) {
      FlutterError.reportError(FlutterErrorDetails(exception: err, stack: st));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _deny() => unawaited(_send('deny', _feedbackCtrl.text));

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final prefix = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) => unawaited(_send(d, null, save));
    Widget b(String label, VoidCallback tap, [String? hint, int style = 0]) =>
        EngravedButton(
          label: label,
          primary: style == 1,
          destructive: style == 2,
          compact: true,
          trailing: widget.isActiveApproval && hint != null
              ? Container(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: t.bgSurface,
                    borderRadius: BistreRadius.chip,
                    border: Border.all(color: t.borderHairline, width: 0.75),
                  ),
                  child: InkText(
                    hint,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                  ),
                )
              : null,
          onPressed: _submitting ? null : tap,
        );
    Widget k(L10nKey key, VoidCallback tap, [String? hint, int style = 0]) =>
        b(l.t(key), tap, hint, style);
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
            if (prefix.isNotEmpty && widget.onToolApproval != null)
              b(
                l.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': prefix}),
                () => go('approve_once', true),
              ),
            k(L10nKey.toolComment, _toggleComment, 'Tab'),
            if (_can('deny')) k(L10nKey.toolDeny, _deny, 'Esc'),
            if (_can('stop')) k(L10nKey.toolStop, () => go('stop'), null, 2),
          ],
        ),
        if (_commentOpen) ...[
          const SizedBox(height: 8),
          QuillInput(
            controller: _feedbackCtrl,
            focusNode: _feedbackFocus,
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
