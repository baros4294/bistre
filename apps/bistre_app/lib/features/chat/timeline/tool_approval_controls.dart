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
  final FutureOr<void> Function(String)? onApproveOnce;
  final FutureOr<void> Function(String)? onApproveChat;
  final FutureOr<void> Function(String)? onDeny;
  final FutureOr<void> Function(String)? onStop;

  @override
  State<ToolApprovalControls> createState() => _ToolApprovalControlsState();
}

class _ToolApprovalControlsState extends State<ToolApprovalControls> {
  final TextEditingController _feedbackCtrl = TextEditingController();
  final FocusNode _feedbackFocus = FocusNode();
  bool _commentOpen = false;
  bool _submitting = false;
  bool _keyAttached = false;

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
    if (active && !_keyAttached) {
      HardwareKeyboard.instance.addHandler(_onKey);
      _keyAttached = true;
    } else if (!active && _keyAttached) {
      HardwareKeyboard.instance.removeHandler(_onKey);
      _keyAttached = false;
    }
  }

  bool _blocked() {
    if (!mounted || _submitting || !widget.isActiveApproval) return true;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return true;
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null || !ctx.mounted) return false;
    return ctx.widget is EditableText ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null ||
        ctx.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>() != null;
  }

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
      return true;
    }
    if (key == LogicalKeyboardKey.tab &&
        kb.isShiftPressed &&
        _can('approve_for_thread')) {
      unawaited(_send('approve_for_thread'));
      return true;
    }
    if (key == LogicalKeyboardKey.tab && !kb.isShiftPressed) {
      _toggleComment();
      return true;
    }
    if (key == LogicalKeyboardKey.escape && _can('deny')) {
      unawaited(_sendDeny());
      return true;
    }
    return false;
  }

  bool _can(String decision) {
    if (widget.onToolApproval != null) return true;
    return switch (decision) {
      'approve_once' => widget.onApproveOnce != null,
      'approve_for_thread' => widget.onApproveChat != null,
      'deny' => widget.onDeny != null,
      'stop' => widget.onStop != null,
      _ => false,
    };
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
    if (decision == 'deny' || decision == 'stop') {
      BistreHaptics.boundary();
    } else {
      BistreHaptics.confirm();
    }
    final id = widget.entry.id;
    try {
      final responder = widget.onToolApproval;
      if (responder != null) {
        await responder(
          id,
          decision,
          feedback: feedback,
          saveAllowlist: saveAllowlist,
        );
      } else {
        final fallback = switch (decision) {
          'approve_once' => widget.onApproveOnce,
          'approve_for_thread' => widget.onApproveChat,
          'deny' => widget.onDeny,
          'stop' => widget.onStop,
          _ => null,
        };
        if (fallback != null) await fallback(id);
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
    BistreThemeData theme, {
    required String label,
    String? hint,
    bool primary = false,
    bool destructive = false,
    required VoidCallback onPressed,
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
    final showPrefix =
        prefix != null && prefix.isNotEmpty && widget.onToolApproval != null;
    final showHints = widget.isActiveApproval;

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
                label: l10n.t(L10nKey.toolApproveOnce),
                hint: showHints ? 'Enter' : null,
                primary: true,
                onPressed: () => unawaited(_send('approve_once')),
              ),
            if (_can('approve_for_thread'))
              _btn(
                theme,
                label: l10n.t(L10nKey.toolApproveChat),
                hint: showHints ? 'Shift+Tab' : null,
                onPressed: () => unawaited(_send('approve_for_thread')),
              ),
            if (showPrefix)
              _btn(
                theme,
                label: l10n.t(L10nKey.toolAlwaysAllowPrefix, {
                  'prefix': prefix,
                }),
                onPressed: () =>
                    unawaited(_send('approve_once', saveAllowlist: true)),
              ),
            _btn(
              theme,
              label: l10n.t(L10nKey.toolComment),
              hint: showHints ? 'Tab' : null,
              onPressed: _toggleComment,
            ),
            if (_can('deny'))
              _btn(
                theme,
                label: l10n.t(L10nKey.toolDeny),
                hint: showHints ? 'Esc' : null,
                onPressed: () => unawaited(_sendDeny()),
              ),
            if (_can('stop'))
              _btn(
                theme,
                label: l10n.t(L10nKey.toolStop),
                destructive: true,
                onPressed: () => unawaited(_send('stop')),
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
