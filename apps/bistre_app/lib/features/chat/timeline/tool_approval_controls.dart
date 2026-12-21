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
    if (active) {
      HardwareKeyboard.instance.addHandler(_onKey);
    } else {
      HardwareKeyboard.instance.removeHandler(_onKey);
    }
    _keyAttached = active;
  }

  bool _blocked() {
    if (!mounted || _submitting || !widget.isActiveApproval) return true;
    if (ModalRoute.of(context)?.isCurrent == false) return true;
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null || !ctx.mounted) return false;
    return ctx.widget is EditableText ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null ||
        ctx.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>() != null;
  }

  FutureOr<void> Function(String)? _fallback(String decision) =>
      switch (decision) {
        'approve_once' => widget.onApproveOnce,
        'approve_for_thread' => widget.onApproveChat,
        'deny' => widget.onDeny,
        'stop' => widget.onStop,
        _ => null,
      };

  bool _can(String decision) =>
      widget.onToolApproval != null || _fallback(decision) != null;

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || _blocked()) return false;
    final kb = HardwareKeyboard.instance;
    if (kb.isControlPressed || kb.isAltPressed || kb.isMetaPressed) {
      return false;
    }
    final key = event.logicalKey;
    final enter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (enter && !kb.isShiftPressed && _can('approve_once')) {
      unawaited(_send('approve_once'));
    } else if (key == LogicalKeyboardKey.tab &&
        kb.isShiftPressed &&
        _can('approve_for_thread')) {
      unawaited(_send('approve_for_thread'));
    } else if (key == LogicalKeyboardKey.tab && !kb.isShiftPressed) {
      _toggleComment();
    } else if (key == LogicalKeyboardKey.escape && _can('deny')) {
      unawaited(_sendDeny());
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

  Future<void> _send(
    String decision, {
    String? feedback,
    bool saveAllowlist = false,
  }) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    decision == 'deny' || decision == 'stop'
        ? BistreHaptics.boundary()
        : BistreHaptics.confirm();
    try {
      final responder = widget.onToolApproval;
      if (responder != null) {
        await responder(
          widget.entry.id,
          decision,
          feedback: feedback,
          saveAllowlist: saveAllowlist,
        );
      } else {
        await _fallback(decision)?.call(widget.entry.id);
      }
    } catch (err, st) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: err,
          stack: st,
          library: 'bistre_app',
          context: ErrorDescription('while submitting tool approval'),
        ),
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _sendDeny() {
    final text = _feedbackCtrl.text.trim();
    return _send('deny', feedback: text.isEmpty ? null : text);
  }

  Widget _btn(
    BistreThemeData theme,
    String label,
    VoidCallback onPressed, {
    String? hint,
    bool primary = false,
    bool destructive = false,
  }) => EngravedButton(
    label: label,
    primary: primary,
    destructive: destructive,
    compact: true,
    trailing: hint == null
        ? null
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BistreRadius.chip,
              border: Border.all(color: theme.borderHairline, width: 0.75),
            ),
            child: InkText(
              hint,
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
    onPressed: _submitting ? null : onPressed,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final prefix = widget.entry.allowlistPrefix?.trim();
    final hints = widget.isActiveApproval;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (_can('approve_once'))
              _btn(
                theme,
                l10n.t(L10nKey.toolApproveOnce),
                () => unawaited(_send('approve_once')),
                hint: hints ? 'Enter' : null,
                primary: true,
              ),
            if (_can('approve_for_thread'))
              _btn(
                theme,
                l10n.t(L10nKey.toolApproveChat),
                () => unawaited(_send('approve_for_thread')),
                hint: hints ? 'Shift+Tab' : null,
              ),
            if (prefix != null &&
                prefix.isNotEmpty &&
                widget.onToolApproval != null)
              _btn(
                theme,
                l10n.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': prefix}),
                () => unawaited(_send('approve_once', saveAllowlist: true)),
              ),
            _btn(
              theme,
              l10n.t(L10nKey.toolComment),
              _toggleComment,
              hint: hints ? 'Tab' : null,
            ),
            if (_can('deny'))
              _btn(
                theme,
                l10n.t(L10nKey.toolDeny),
                () => unawaited(_sendDeny()),
                hint: hints ? 'Esc' : null,
              ),
            if (_can('stop'))
              _btn(
                theme,
                l10n.t(L10nKey.toolStop),
                () => unawaited(_send('stop')),
                destructive: true,
              ),
          ],
        ),
        if (_commentOpen) ...[
          const SizedBox(height: 8),
          QuillInput(
            controller: _feedbackCtrl,
            focusNode: _feedbackFocus,
            placeholder: l10n.t(L10nKey.toolFeedbackPlaceholder),
            semanticsLabel: l10n.t(L10nKey.toolFeedbackLabel),
            maxLines: 2,
            onSubmitted: () => unawaited(_sendDeny()),
          ),
        ],
      ],
    );
  }
}
