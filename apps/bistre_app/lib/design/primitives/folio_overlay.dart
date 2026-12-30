import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart' show CriticallyDampedSpringCurve;
import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';
import 'quill_input_helpers.dart';

/// 9. `FolioOverlay`: `OverlayPortal`-backed modal/popover with Escape dismissal. With a
/// [FolioOverlayController] it fades out on close.
class FolioOverlay extends StatelessWidget {
  const FolioOverlay({
    super.key,
    required this.controller,
    required this.overlayBuilder,
    required this.child,
    this.reduceMotionOverride = false,
    this.scaleChild = true,
  });

  final OverlayPortalController controller;
  final WidgetBuilder overlayBuilder;
  final Widget child;
  final bool reduceMotionOverride;
  final bool scaleChild;

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: controller,
    overlayChildBuilder: (ctx) => _buildFolioOverlayChild(
      ctx,
      controller,
      overlayBuilder,
      reduceMotionOverride: reduceMotionOverride,
      scaleChild: scaleChild,
    ),
    child: child,
  );
}

/// Overlay controller whose [hide] fades the overlay out over `BistreMotion.leaving` before
/// removing it (DESIGN §6: overlays never snap shut). [toggle] and Escape go through [hide];
/// [hideNow] removes it at once. Reduce motion removes it at once too.
class FolioOverlayController extends OverlayPortalController {
  FolioOverlayController({this.onHidden});

  /// Invoked after the overlay finishes fading out and is removed (or immediately
  /// under reduced motion / [hideNow]).
  final VoidCallback? onHidden;

  _FolioOverlayFadeState? _fade;
  final ValueNotifier<bool> _openNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _mountedNotifier = ValueNotifier<bool>(false);

  /// Emits whether this overlay is logically open (false as soon as [hide] starts).
  ValueListenable<bool> get openListenable => _openNotifier;

  /// Emits whether this overlay is mounted in the overlay tree (stays true during fade-out
  /// until the portal child is actually removed, so anchors never collapse mid-dismissal).
  ValueListenable<bool> get mountedListenable => _mountedNotifier;

  @override
  void show() {
    _fade?._resetVisible();
    _mountedNotifier.value = true;
    _openNotifier.value = true;
    super.show();
  }

  @override
  void hide() {
    _openNotifier.value = false;
    final fade = _fade;
    if (fade == null || !isShowing) {
      super.hide();
      _mountedNotifier.value = false;
      onHidden?.call();
      return;
    }
    fade._fadeOut(() {
      if (isShowing) super.hide();
      _mountedNotifier.value = false;
      onHidden?.call();
    });
  }

  @override
  void toggle() => (isShowing && !(_fade?._closing ?? false)) ? hide() : show();

  void hideNow() {
    _openNotifier.value = false;
    super.hide();
    _mountedNotifier.value = false;
    onHidden?.call();
  }

  /// Releases internal [ValueNotifier]s when the owning widget disposes.
  void dispose() {
    _fade = null;
    _openNotifier.dispose();
    _mountedNotifier.dispose();
  }
}

class _FolioOverlayMotionScope extends InheritedWidget {
  const _FolioOverlayMotionScope({
    required this.animation,
    required this.closing,
    required super.child,
  });

  final Animation<double> animation;
  final bool closing;

  @override
  bool updateShouldNotify(_FolioOverlayMotionScope oldWidget) =>
      oldWidget.animation != animation || oldWidget.closing != closing;
}

class FolioOverlayFade extends StatefulWidget {
  const FolioOverlayFade({
    super.key,
    required this.controller,
    required this.child,
    this.reduceMotionOverride = false,
    this.scaleChild = true,
  });

  final FolioOverlayController controller;
  final Widget child;
  final bool reduceMotionOverride;
  final bool scaleChild;

  /// Returns the parent [FolioOverlayFade]'s curved 0..1 progress animation so
  /// [BistreAnchoredPopover] can drive anchor-origin scale and slide from one
  /// shared VSYNC driver without nested fade layers.
  static Animation<double>? maybeAnimationOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_FolioOverlayMotionScope>()
      ?.animation;

  /// Whether the enclosing [FolioOverlayFade] is currently running its reverse fade-out.
  static bool isClosingOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_FolioOverlayMotionScope>()
          ?.closing ??
      false;

  @override
  State<FolioOverlayFade> createState() => _FolioOverlayFadeState();
}

class _FolioOverlayFadeState extends State<FolioOverlayFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _opacity = AnimationController(
    vsync: this,
    value: 0,
    duration: BistreMotion.arriving,
    reverseDuration: BistreMotion.leaving,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _opacity,
    curve: CriticallyDampedSpringCurve.open,
    reverseCurve: CriticallyDampedSpringCurve.close,
  );
  bool _closing = false, _started = false;
  int _overlayDepth = 0;
  VoidCallback? _pendingHideDone;

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  bool get _snap => _reduce || !TickerMode.valuesOf(context).enabled;

  @override
  void initState() {
    super.initState();
    widget.controller._fade = this;
    _overlayDepth = HoverHint.beginOverlay();
  }

  void _completePendingHide() {
    final done = _pendingHideDone;
    _pendingHideDone = null;
    _endOverlay();
    if (_closing && done != null) done();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_snap) {
      if (_opacity.isAnimating) _opacity.stop();
      _opacity.value = _closing ? 0 : 1;
      _started = true;
      if (_closing && _pendingHideDone != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _completePendingHide();
        });
      }
      return;
    }
    if (_started) return;
    _started = true;
    _opacity.forward().ignore();
  }

  @override
  void dispose() {
    _pendingHideDone = null;
    final ctrl = widget.controller;
    if (identical(ctrl._fade, this)) {
      ctrl._fade = null;
    }
    if (ctrl._mountedNotifier.value && !ctrl.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!ctrl.isShowing) ctrl._mountedNotifier.value = false;
      });
    }
    _endOverlay();
    _curved.dispose();
    _opacity.dispose();
    super.dispose();
  }

  void _resetVisible() {
    _pendingHideDone = null;
    final reopened = _overlayDepth == 0;
    if (reopened) _overlayDepth = HoverHint.beginOverlay();
    if ((_closing || reopened) && mounted) setState(() => _closing = false);
    if (mounted && _snap) {
      _opacity.value = 1;
    } else {
      _opacity.forward().ignore();
    }
  }

  void _endOverlay() {
    if (_overlayDepth == 0) return;
    _overlayDepth = 0;
    HoverHint.endOverlay();
  }

  void _fadeOut(VoidCallback done) {
    if (_closing) return;
    if (_snap) {
      _endOverlay();
      done();
      return;
    }
    _pendingHideDone = done;
    setState(() => _closing = true);
    _opacity.reverse().then((_) => _completePendingHide()).ignore();
  }

  @override
  Widget build(BuildContext context) {
    final progress = _reduce ? kAlwaysCompleteAnimation : _curved;
    Widget content = widget.child;
    if (!_reduce && widget.scaleChild) {
      content = AnimatedBuilder(
        animation: progress,
        child: content,
        builder: (_, child) {
          final s = 0.975 + 0.025 * progress.value;
          return Transform(
            alignment: Alignment.center,
            transform: s == 1.0
                ? Matrix4.identity()
                : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
            child: child,
          );
        },
      );
    }
    return IgnorePointer(
      ignoring: _closing,
      child: ExcludeFocus(
        excluding: _closing,
        child: ExcludeSemantics(
          excluding: _closing,
          child: HoverHint.overlayScope(
            depth: _overlayDepth,
            child: _FolioOverlayMotionScope(
              animation: progress,
              closing: _closing,
              child: _reduce
                  ? content
                  : FadeTransition(opacity: progress, child: content),
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds the Escape-dismissing focus/fade wrapper for [FolioOverlay].
Widget _buildFolioOverlayChild(
  BuildContext ctx,
  OverlayPortalController controller,
  WidgetBuilder overlayBuilder, {
  bool reduceMotionOverride = false,
  bool scaleChild = true,
}) {
  final guarded = Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape &&
          !isPrimaryFocusImeComposing()) {
        if (HoverHint.dismissActive()) return KeyEventResult.handled;
        controller.hide();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: overlayBuilder(ctx),
  );
  return switch (controller) {
    final FolioOverlayController c => FolioOverlayFade(
      controller: c,
      reduceMotionOverride: reduceMotionOverride,
      scaleChild: scaleChild,
      child: guarded,
    ),
    _ => guarded,
  };
}

/// Anchors a [FolioOverlay] trigger with [CompositedTransformTarget] and exposes live open state.
Widget anchoredPopoverTrigger({
  Key? key,
  Key? targetKey,
  required FolioOverlayController controller,
  required LayerLink link,
  required WidgetBuilder overlayBuilder,
  required Widget Function(BuildContext context, bool isOpen) builder,
  bool reduceMotionOverride = false,
}) => FolioOverlay(
  key: key,
  controller: controller,
  overlayBuilder: overlayBuilder,
  reduceMotionOverride: reduceMotionOverride,
  scaleChild: false,
  child: CompositedTransformTarget(
    key: targetKey,
    link: link,
    child: ValueListenableBuilder(
      valueListenable: controller.openListenable,
      builder: (context, isOpen, _) => builder(context, isOpen),
    ),
  ),
);
