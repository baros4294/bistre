import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../primitives/bistre_live_status.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Shared inline two-press confirmation trigger for irreversible local disk actions.
/// Arms in `statusErr` styling on press 1, executes [onConfirmed] on press 2, and
/// disarms after [armTimeout] (5 s), on Escape, on focus loss, or on outside interaction.
class BistreTwoPressConfirmButton extends StatefulWidget {
  const BistreTwoPressConfirmButton.icon({
    super.key,
    this.icon = BistreUiIcon.trash,
    required this.semanticsLabel,
    required this.confirmLabel,
    required this.onConfirmed,
    this.onArmed,
    this.confirmSemanticsLabel,
    this.iconSize = 14,
    this.dimension = 28,
    this.armTimeout = defaultArmTimeout,
    this.enabled = true,
  }) : idleLabel = null,
       compact = true,
       dangerHint = false;

  const BistreTwoPressConfirmButton.labeled({
    super.key,
    required String label,
    required this.confirmLabel,
    required this.onConfirmed,
    this.onArmed,
    this.icon,
    this.semanticsLabel,
    this.confirmSemanticsLabel,
    this.iconSize = 12,
    this.compact = true,
    this.dangerHint = false,
    this.armTimeout = defaultArmTimeout,
    this.enabled = true,
  }) : idleLabel = label,
       dimension = 28;

  static const Duration defaultArmTimeout = Duration(seconds: 5);

  final BistreUiIcon? icon;
  final String? idleLabel, semanticsLabel, confirmSemanticsLabel;
  final String confirmLabel;
  final double iconSize, dimension;
  final bool compact, enabled, dangerHint;
  final Duration armTimeout;
  final VoidCallback onConfirmed;
  final VoidCallback? onArmed;

  @override
  State<BistreTwoPressConfirmButton> createState() =>
      _BistreTwoPressConfirmButtonState();
}

class _BistreTwoPressConfirmButtonState
    extends State<BistreTwoPressConfirmButton> {
  static VoidCallback? _activeDisarm;
  final _focusNode = FocusNode(debugLabel: 'bistre_two_press');
  final _buttonFocusNode = FocusNode(debugLabel: 'bistre_two_press_button');
  bool _armed = false, _listening = false, _pendingFocus = false;
  Timer? _armTimer;

  @override
  void didUpdateWidget(covariant BistreTwoPressConfirmButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _armed) _disarm();
  }

  @override
  void dispose() {
    _clearArm();
    _buttonFocusNode.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _setListeners(bool attach) {
    if (_listening == attach) return;
    _listening = attach;
    if (attach) {
      FocusManager.instance.addListener(_onPrimaryFocus);
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onGlobalPointer);
    } else {
      FocusManager.instance.removeListener(_onPrimaryFocus);
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onGlobalPointer);
    }
  }

  void _onGlobalPointer(PointerEvent event) {
    if (!_armed || event is! PointerDownEvent) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null ||
        !box.attached ||
        !box.hasSize ||
        !box.paintBounds
            .inflate(8)
            .contains(box.globalToLocal(event.position))) {
      _disarm();
    }
  }

  void _onPrimaryFocus() {
    if (_pendingFocus) return;
    final p = FocusManager.instance.primaryFocus;
    if (_armed &&
        (p == null ||
            (!identical(p, _focusNode) && !p.ancestors.contains(_focusNode)))) {
      _disarm();
    }
  }

  void _clearArm() {
    _armTimer?.cancel();
    _armTimer = null;
    _pendingFocus = false;
    _setListeners(false);
    if (_activeDisarm == _disarm) _activeDisarm = null;
  }

  void _disarm() {
    _clearArm();
    if (!_armed) return;
    _armed = false;
    if (mounted) setState(() {});
  }

  void _handlePress() {
    if (!widget.enabled) return;
    if (_armed) {
      _disarm();
      widget.onConfirmed();
      return;
    }
    widget.onArmed?.call();
    _activeDisarm?.call();
    _activeDisarm = _disarm;
    _armTimer?.cancel();
    _armTimer = Timer(widget.armTimeout, _disarm);
    _setListeners(true);
    setState(() => _armed = true);
    _pendingFocus = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingFocus = false;
      if (mounted && _armed) _buttonFocusNode.requestFocus();
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (!_armed || event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _disarm();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final onPressed = widget.enabled ? _handlePress : null;
    final trigger = !_armed && widget.idleLabel == null
        ? BistreIconButton(
            icon: widget.icon,
            size: widget.iconSize,
            dimension: widget.dimension,
            semanticsLabel: widget.semanticsLabel ?? widget.confirmLabel,
            focusNode: _buttonFocusNode,
            onPressed: onPressed,
          )
        : EngravedButton(
            label: _armed ? widget.confirmLabel : widget.idleLabel!,
            semanticsLabel: _armed
                ? widget.confirmSemanticsLabel
                : widget.semanticsLabel,
            compact: widget.compact,
            destructive: _armed,
            dangerHint: widget.dangerHint,
            focusNode: _buttonFocusNode,
            leading: widget.icon == null
                ? null
                : widget.icon!.glyph(
                    widget.iconSize,
                    _armed || widget.dangerHint
                        ? theme.statusErr
                        : theme.inkSecondary,
                  ),
            onPressed: onPressed,
          );
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Focus(
          focusNode: _focusNode,
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _handleKeyEvent,
          child: trigger,
        ),
        PositionedDirectional(
          start: 0,
          top: 0,
          width: 0,
          height: 0,
          child: BistreLiveStatus(
            announcement: _armed
                ? (widget.confirmSemanticsLabel ?? widget.confirmLabel)
                : '',
            child: const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }
}
