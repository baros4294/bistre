import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Inline two-press confirmation control for destructive Settings actions.
///
/// The first press arms confirmation without executing [onConfirmed]; a second
/// press on the same control executes it. Escape, focus loss, tapping outside,
/// or changing [resetKey] disarms without deleting data.
class SettingsConfirmDelete extends StatefulWidget {
  const SettingsConfirmDelete.icon({
    super.key,
    required this.label,
    required this.confirmLabel,
    required this.onConfirmed,
    this.resetKey,
    this.size = 14,
  }) : _isIcon = true,
       icon = BistreUiIcon.trash,
       compact = false;

  const SettingsConfirmDelete.button({
    super.key,
    required this.label,
    required this.confirmLabel,
    required this.onConfirmed,
    this.resetKey,
    this.icon = BistreUiIcon.trash,
    this.compact = false,
  }) : _isIcon = false,
       size = 13;

  final bool _isIcon;
  final String label;
  final String confirmLabel;
  final VoidCallback? onConfirmed;
  final Object? resetKey;
  final BistreUiIcon icon;
  final double size;
  final bool compact;

  @override
  State<SettingsConfirmDelete> createState() => _SettingsConfirmDeleteState();
}

class _SettingsConfirmDeleteState extends State<SettingsConfirmDelete> {
  final FocusNode _focusNode = FocusNode();
  bool _armed = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant SettingsConfirmDelete oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.resetKey != widget.resetKey || widget.onConfirmed == null) &&
        _armed) {
      _setArmed(false, rebuild: false);
    }
  }

  @override
  void dispose() {
    _setArmed(false, rebuild: false);
    _focusNode
      ..removeListener(_onFocusChange)
      ..dispose();
    super.dispose();
  }

  void _setArmed(bool next, {bool rebuild = true}) {
    if (_armed == next) return;
    _armed = next;
    final router = GestureBinding.instance.pointerRouter;
    next
        ? router.addGlobalRoute(_handleGlobalPointer)
        : router.removeGlobalRoute(_handleGlobalPointer);
    if (rebuild && mounted) setState(() {});
  }

  void _handleGlobalPointer(PointerEvent event) {
    if (event is! PointerDownEvent || !_armed || !mounted) return;
    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      final box = ro.localToGlobal(Offset.zero) & ro.size;
      final pad = math.max(
        0.0,
        (minTapTarget - math.min(box.width, box.height)) / 2,
      );
      if (box.inflate(pad).contains(event.position)) return;
    }
    _setArmed(false);
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) _setArmed(false);
  }

  void _onPressed() {
    final cb = widget.onConfirmed;
    if (cb == null) return;
    if (!_armed) {
      _setArmed(true);
      if (!_focusNode.hasFocus) _focusNode.requestFocus();
      return;
    }
    _setArmed(false);
    cb();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (_armed &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _setArmed(false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final onPressed = widget.onConfirmed == null ? null : _onPressed;
    final text = _armed ? widget.confirmLabel : widget.label;
    final control = widget._isIcon
        ? BistreIconButton(
            icon: widget.icon,
            size: widget.size,
            dimension: 28,
            focusNode: _focusNode,
            active: _armed,
            color: _armed ? theme.statusErr : null,
            semanticsLabel: text,
            onPressed: onPressed,
          )
        : EngravedButton(
            label: text,
            compact: widget.compact,
            destructive: _armed,
            focusNode: _focusNode,
            leading: BistreIcon(
              widget.icon,
              size: widget.size,
              color: _armed || !widget.compact
                  ? theme.statusErr
                  : theme.inkMuted,
            ),
            onPressed: onPressed,
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleKey,
      child: control,
    );
  }
}
