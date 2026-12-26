import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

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
  });

  final OverlayPortalController controller;
  final WidgetBuilder overlayBuilder;
  final Widget child;

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: controller,
    overlayChildBuilder: (ctx) =>
        _buildFolioOverlayChild(ctx, controller, overlayBuilder),
    child: child,
  );
}

/// Overlay controller whose [hide] fades the overlay out over `BistreMotion.leaving` before
/// removing it (DESIGN §6: overlays never snap shut). [toggle] and Escape go through [hide];
/// [hideNow] removes it at once. Reduce motion removes it at once too.
class FolioOverlayController extends OverlayPortalController {
  _FolioOverlayFadeState? _fade;
  final ValueNotifier<bool> _openNotifier = ValueNotifier<bool>(false);

  /// Emits whether this overlay is currently open (false as soon as [hide] starts).
  ValueListenable<bool> get openListenable => _openNotifier;

  @override
  void show() {
    _fade?._resetVisible();
    _openNotifier.value = true;
    super.show();
  }

  @override
  void hide() {
    _openNotifier.value = false;
    final fade = _fade;
    if (fade == null || !isShowing) {
      super.hide();
      return;
    }
    fade._fadeOut(() {
      if (isShowing) super.hide();
    });
  }

  @override
  void toggle() => (isShowing && !(_fade?._closing ?? false)) ? hide() : show();

  void hideNow() {
    _openNotifier.value = false;
    super.hide();
  }
}

class FolioOverlayFade extends StatefulWidget {
  const FolioOverlayFade({
    super.key,
    required this.controller,
    required this.child,
  });

  final FolioOverlayController controller;
  final Widget child;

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
  late final Animation<double> _curved = CurvedAnimation(
    parent: _opacity,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  late final Animation<double> _scale = Tween<double>(
    begin: 0.97,
    end: 1.0,
  ).animate(_curved);
  bool _closing = false, _started = false;
  int _overlayDepth = 0;

  @override
  void initState() {
    super.initState();
    widget.controller._fade = this;
    _overlayDepth = HoverHint.beginOverlay();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(context)) {
      if (_opacity.isAnimating) _opacity.stop();
      _opacity.value = _closing ? 0 : 1;
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    _opacity.forward().ignore();
  }

  @override
  void dispose() {
    if (identical(widget.controller._fade, this)) {
      widget.controller._fade = null;
    }
    _endOverlay();
    _opacity.dispose();
    super.dispose();
  }

  void _resetVisible() {
    final reopened = _overlayDepth == 0;
    if (reopened) _overlayDepth = HoverHint.beginOverlay();
    if ((_closing || reopened) && mounted) setState(() => _closing = false);
    if (mounted && BistreMotion.shouldReduceMotion(context)) {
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
    if (BistreMotion.shouldReduceMotion(context)) {
      _endOverlay();
      done();
      return;
    }
    setState(() => _closing = true);
    _opacity.reverse().then((_) {
      _endOverlay();
      if (_closing) done();
    }).ignore();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: _closing,
    child: HoverHint.overlayScope(
      depth: _overlayDepth,
      child: FadeTransition(
        opacity: _curved,
        child: AnimatedBuilder(
          animation: _scale,
          child: widget.child,
          builder: (_, child) {
            final s = _scale.value;
            return Transform(
              alignment: Alignment.center,
              transform: s == 1.0
                  ? Matrix4.identity()
                  : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
              child: child,
            );
          },
        ),
      ),
    ),
  );
}

/// Builds the Escape-dismissing focus/fade wrapper for [FolioOverlay].
Widget _buildFolioOverlayChild(
  BuildContext ctx,
  OverlayPortalController controller,
  WidgetBuilder overlayBuilder,
) => Focus(
  autofocus: true,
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
  child: switch (controller) {
    final FolioOverlayController c => FolioOverlayFade(
      controller: c,
      child: overlayBuilder(ctx),
    ),
    _ => overlayBuilder(ctx),
  },
);
