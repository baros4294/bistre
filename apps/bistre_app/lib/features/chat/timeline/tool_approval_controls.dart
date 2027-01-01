import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'tool_approval_split_button.dart';
import 'tool_timeline_view.dart';

export 'tool_approval_preview.dart';

/// Unified approval decision responder matching [FolioController.respondToolApproval].
typedef ToolApprovalResponder = FutureOr<void> Function(
  String callId,
  String decision, {
  String? feedback,
  bool saveAllowlist,
});

typedef _StrCb = FutureOr<void> Function(String);

enum _ApprovalButtonTone { secondary, primary, destructive }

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

  bool _can(String d) => widget.onToolApproval != null || _fb(d) != null;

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
    String label,
    VoidCallback onTap, {
    String? hint,
    _ApprovalButtonTone tone = _ApprovalButtonTone.secondary,
    bool? expanded,
    BistreUiIcon? icon,
  }) {
    final (primary, destructive) = switch (tone) {
      _ApprovalButtonTone.primary => (true, false),
      _ApprovalButtonTone.destructive => (false, true),
      _ApprovalButtonTone.secondary => (false, false),
    };
    final btn = AdaptiveTapTarget(
      compact: true,
      child: EngravedButton(
        label: label,
        icon: icon,
        primary: primary,
        destructive: destructive,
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
    final secondaryActions = <Widget>[
      _actionBtn(
        l.t(L10nKey.toolComment),
        _toggleComment,
        expanded: _commentOpen,
        icon: BistreUiIcon.edit,
      ),
      if (_can('deny')) decisionBtn('deny', denyKey, icon: BistreUiIcon.close),
      if (_can('stop'))
        decisionBtn(
          'stop',
          stopKey,
          tone: _ApprovalButtonTone.destructive,
          icon: BistreUiIcon.stop,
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
        ...secondaryActions,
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
        const FolioDivider(),
        BistreSpacing.only(t: 8).pad(
          ValueListenableBuilder(
            valueListenable: _fbCtrl,
            builder: (_, v, _) =>
                _buildActionBar(t, l, v.text.trim().isNotEmpty),
          ),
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
