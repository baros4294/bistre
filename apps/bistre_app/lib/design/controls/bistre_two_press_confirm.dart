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
    required this.icon,
    required this.semanticsLabel,
    required this.confirmLabel,
    required this.onConfirmed,
    this.confirmSemanticsLabel,
    this.iconSize = 14,
    this.dimension = 28,
    this.armTimeout = defaultArmTimeout,
    this.enabled = true,
  }) : idleLabel = null,
       compact = true;

  const BistreTwoPressConfirmButton.labeled({
    super.key,
    required String label,
    required this.confirmLabel,
    required this.onConfirmed,
    this.icon,
    this.semanticsLabel,
    this.confirmSemanticsLabel,
    this.iconSize = 12,
    this.compact = true,
    this.armTimeout = defaultArmTimeout,
    this.enabled = true,
  }) : idleLabel = label,
       dimension = 28;

  static const Duration defaultArmTimeout = Duration(seconds: 5);

  final BistreUiIcon? icon;
  final String? idleLabel;
  final String confirmLabel;
  final String? semanticsLabel;
  final String? confirmSemanticsLabel;
  final double iconSize;
  final double dimension;
  final bool compact;
  final Duration armTimeout;
  final bool enabled;
  final VoidCallback onConfirmed;

  @override
  State<BistreTwoPressConfirmButton> createState() =>
      _BistreTwoPressConfirmButtonState();
}

class _BistreTwoPressConfirmButtonState
    extends State<BistreTwoPressConfirmButton> {
  static VoidCallback? _activeDisarm;
  final _focusNode = FocusNode(debugLabel: 'bistre_two_press');
  bool _armed = false;
  bool _listening = false;
  Timer? _armTimer;

  @override
  void didUpdateWidget(covariant BistreTwoPressConfirmButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _armed) _disarm();
  }

  @override
  void dispose() {
    _clearArm();
    _focusNode.dispose();
    super.dispose();
  }

  void _setListeners(bool attach) {
    if (_listening == attach) return;
    _listening = attach;
    if (attach) {
      HardwareKeyboard.instance.addHandler(_onKey);
      FocusManager.instance.addListener(_onPrimaryFocus);
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onGlobalPointer);
    } else {
      HardwareKeyboard.instance.removeHandler(_onKey);
      FocusManager.instance.removeListener(_onPrimaryFocus);
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onGlobalPointer);
    }
  }

  void _onGlobalPointer(PointerEvent event) {
    if (!_armed || event is! PointerDownEvent) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) {
      _disarm();
      return;
    }
    final local = box.globalToLocal(event.position);
    if (!box.paintBounds.inflate(8).contains(local)) {
      _disarm();
    }
  }

  void _onPrimaryFocus() {
    final p = FocusManager.instance.primaryFocus;
    if (_armed &&
        (p == null ||
            (!identical(p, _focusNode) && !p.ancestors.contains(_focusNode)))) {
      _disarm();
    }
  }

  bool _onKey(KeyEvent event) {
    if (_armed &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _disarm();
      return true;
    }
    return false;
  }

  void _clearArm() {
    _armTimer?.cancel();
    _armTimer = null;
    _setListeners(false);
    if (_activeDisarm == _disarm) _activeDisarm = null;
  }

  void _disarm() {
    _clearArm();
    if (!_armed) return;
    if (mounted) {
      setState(() => _armed = false);
    } else {
      _armed = false;
    }
  }

  void _handlePress() {
    if (!widget.enabled) return;
    if (_armed) {
      _disarm();
      widget.onConfirmed();
      return;
    }
    _activeDisarm?.call();
    _activeDisarm = _disarm;
    _armTimer?.cancel();
    _armTimer = Timer(widget.armTimeout, _disarm);
    _setListeners(true);
    setState(() => _armed = true);
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final onPressed = widget.enabled ? _handlePress : null;
    final trigger = !_armed && widget.idleLabel == null
        ? BistreIconButton(
            icon: widget.icon!,
            size: widget.iconSize,
            dimension: widget.dimension,
            semanticsLabel: widget.semanticsLabel ?? widget.confirmLabel,
            onPressed: onPressed,
          )
        : EngravedButton(
            label: _armed ? widget.confirmLabel : widget.idleLabel!,
            semanticsLabel: _armed
                ? (widget.confirmSemanticsLabel ?? widget.confirmLabel)
                : widget.semanticsLabel,
            compact: widget.compact,
            destructive: _armed,
            leading: widget.icon == null
                ? null
                : BistreIcon(
                    widget.icon!,
                    size: widget.iconSize,
                    color: _armed ? theme.statusErr : theme.inkSecondary,
                  ),
            onPressed: onPressed,
          );
    return Stack(
      fit: StackFit.passthrough,
      children: <Widget>[
        Focus(
          focusNode: _focusNode,
          skipTraversal: true,
          onKeyEvent: (node, event) {
            if (_armed &&
                event is KeyDownEvent &&
                node.hasPrimaryFocus &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.space)) {
              _handlePress();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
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
