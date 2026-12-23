import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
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

/// Interactive action bar, collapsible steering comment box, and focus-scoped
/// modifier shortcuts (`Ctrl/Cmd+Enter`, `Ctrl/Cmd+Shift+Enter`) for a pending
/// tool approval card.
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
  bool _commentOpen = false, _busy = false;

  @override
  void didUpdateWidget(covariant ToolApprovalControls old) {
    super.didUpdateWidget(old);
    if (old.entry.id != widget.entry.id ||
        old.entry.status != widget.entry.status) {
      _busy = false;
    }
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

  bool _can(String d) =>
      widget.onToolApproval != null ||
      widget.onApproveScoped != null ||
      _fb(d) != null;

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

  Map<ShortcutActivator, VoidCallback> _scopedBindings() => {
    // Preserve reverse focus traversal across approval buttons when the shell
    // binds Shift+Tab (e.g. toggle_plan_mode).
    const SingleActivator(LogicalKeyboardKey.tab, shift: true): () =>
        FocusManager.instance.primaryFocus?.previousFocus(),
    if (widget.isActiveApproval && widget.entry.status == 'awaiting_approval')
      for (final (d, sh) in const [
        ('approve_once', false),
        ('approve_for_thread', true),
      ])
        if (_can(d))
          for (final k in const [
            LogicalKeyboardKey.enter,
            LogicalKeyboardKey.numpadEnter,
          ])
            for (final meta in const [false, true])
              SingleActivator(k, control: !meta, meta: meta, shift: sh): () =>
                  unawaited(_send(d)),
  };

  Widget _actionButton(
    BistreThemeData t,
    String label,
    VoidCallback onTap, {
    String? hint,
    int style = 0,
    bool? expanded,
  }) => EngravedButton(
    label: label,
    primary: style == 1,
    destructive: style == 2,
    compact: true,
    expanded: expanded,
    trailing: widget.isActiveApproval && hint != null
        ? ExcludeSemantics(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: t.bgSurface,
                borderRadius: BistreRadius.chip,
                border: Border.all(color: t.borderHairline, width: 0.75),
              ),
              child: BistreSpacing.xy(
                4,
                1,
              ).pad(InkText.caption(hint, color: t.inkMuted)),
            ),
          )
        : null,
    onPressed: _busy ? null : onTap,
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final px = widget.entry.allowlistPrefix?.trim() ?? '';
    void go(String d, [bool save = false]) => unawaited(_send(d, null, save));
    Widget b(L10nKey k, VoidCallback tap, [String? h, int s = 0, bool? exp]) =>
        _actionButton(t, l.t(k), tap, hint: h, style: s, expanded: exp);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        CallbackShortcuts(
          bindings: _scopedBindings(),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (_can('approve_once'))
                b(
                  L10nKey.toolApproveOnce,
                  () => go('approve_once'),
                  'Ctrl+Enter',
                  1,
                ),
              if (_can('approve_for_thread'))
                b(
                  L10nKey.toolApproveChat,
                  () => go('approve_for_thread'),
                  'Ctrl+Shift+Enter',
                ),
              if (px.isNotEmpty && widget.onToolApproval != null)
                _actionButton(
                  t,
                  l.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': px}),
                  () => go('approve_once', true),
                ),
              b(L10nKey.toolComment, _toggleComment, null, 0, _commentOpen),
              if (_can('deny')) b(L10nKey.toolDeny, _deny),
              if (_can('stop')) b(L10nKey.toolStop, () => go('stop'), null, 2),
            ],
          ),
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
