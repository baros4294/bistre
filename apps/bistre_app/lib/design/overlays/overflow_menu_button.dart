import 'package:flutter/widgets.dart';

import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'popover_placement.dart';

/// Pixel-aligned three-dot overflow glyph with a subtle active/open optical morph.
class BistreOverflowDotsGlyph extends StatelessWidget {
  const BistreOverflowDotsGlyph({
    super.key,
    required this.color,
    this.scale = 1.0,
    this.large = true,
    this.open = false,
  });

  final Color color;
  final double scale;
  final bool large, open;

  @override
  Widget build(BuildContext context) {
    final dim = ((large ? 16.0 : 14.0) * scale).ceilToDouble();
    return SizedBox.square(
      dimension: dim,
      child: CustomPaint(
        size: Size.square(dim),
        painter: _OverflowDotsPainter(color, scale, large, open),
      ),
    );
  }
}

class _OverflowDotsPainter extends CustomPainter {
  const _OverflowDotsPainter(this.color, this.scale, this.large, this.open);

  static final Paint _dotPaint = Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.fill;

  final Color color;
  final double scale;
  final bool large, open;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    final r = (large ? 1.25 : 1.125) * scale;
    final pitch = ((large ? 5.0 : 4.4) - (open ? 0.65 : 0.0)) * scale;
    final cy = (size.height * 0.5).roundToDouble();
    final cx = (size.width * 0.5).roundToDouble();
    final paint = _dotPaint..color = color;
    canvas
      ..drawCircle(Offset((cx - pitch).roundToDouble(), cy), r, paint)
      ..drawCircle(Offset(cx, cy), r, paint)
      ..drawCircle(Offset((cx + pitch).roundToDouble(), cy), r, paint);
  }

  @override
  bool shouldRepaint(_OverflowDotsPainter old) =>
      old.color != color ||
      old.scale != scale ||
      old.large != large ||
      old.open != open;
}

/// Three-dot trigger opening a [BistreAnchoredPopover] with keyboard focus restoration.
class BistreOverflowMenuButton extends StatefulWidget {
  const BistreOverflowMenuButton({
    super.key,
    required this.semanticsLabel,
    required this.menuBuilder,
    this.tooltip,
    this.dimension = 24,
    this.preferredWidth = 224,
    this.idleColor,
    this.reduceMotionOverride = false,
    this.controller,
    this.focusNode,
    this.onDismiss,
    this.onOpenChanged,
  });

  final String semanticsLabel;
  final Widget Function(
    BuildContext context,
    void Function({bool immediate}) close,
  )
  menuBuilder;
  final String? tooltip;
  final double dimension, preferredWidth;
  final Color? idleColor;
  final bool reduceMotionOverride;
  final FolioOverlayController? controller;
  final FocusNode? focusNode;
  final VoidCallback? onDismiss;
  final ValueChanged<bool>? onOpenChanged;

  @override
  State<BistreOverflowMenuButton> createState() =>
      _BistreOverflowMenuButtonState();
}

class _BistreOverflowMenuButtonState extends State<BistreOverflowMenuButton> {
  final GlobalKey _triggerKey = GlobalKey();
  FolioOverlayController? _ownCtrl, _listenedCtrl;
  LayerLink? _link;

  FolioOverlayController? get _activeCtrl => widget.controller ?? _ownCtrl;

  void _syncListener() {
    final target = widget.onOpenChanged != null ? _activeCtrl : null;
    if (_listenedCtrl == target) return;
    _listenedCtrl?.openListenable.removeListener(_notifyOpenChanged);
    _listenedCtrl = target;
    _listenedCtrl?.openListenable.addListener(_notifyOpenChanged);
  }

  void _notifyOpenChanged() {
    if (_listenedCtrl case final ctrl?) {
      widget.onOpenChanged?.call(ctrl.openListenable.value);
    }
  }

  @override
  void initState() {
    super.initState();
    _syncListener();
  }

  @override
  void didUpdateWidget(BistreOverflowMenuButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncListener();
  }

  @override
  void dispose() {
    _listenedCtrl?.openListenable.removeListener(_notifyOpenChanged);
    super.dispose();
  }

  void _openLazy() {
    final ctrl = _ownCtrl ??= FolioOverlayController();
    _link ??= LayerLink();
    _syncListener();
    setState(() {});
    ctrl.show();
  }

  Widget _buildButton(
    BuildContext context, {
    required bool open,
    required VoidCallback onPressed,
  }) => BistreIconButton(
    key: _triggerKey,
    focusNode: widget.focusNode,
    semanticsLabel: widget.semanticsLabel,
    tooltip: widget.tooltip,
    dimension: widget.dimension,
    color: open ? null : widget.idleColor,
    active: open,
    expanded: open,
    onPressed: onPressed,
    iconBuilder: (fg) => BistreOverflowDotsGlyph(
      color: fg,
      scale: iconScaleOf(context),
      large: widget.dimension >= 30,
      open: open,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final ctrl = _activeCtrl;
    if (ctrl == null) {
      return _buildButton(context, open: false, onPressed: _openLazy);
    }
    final link = _link ??= LayerLink();
    return anchoredPopoverTrigger(
      controller: ctrl,
      link: link,
      overlayBuilder: (ctx) => BistreAnchoredPopover(
        anchorContext: context,
        link: link,
        onDismiss: () {
          widget.onDismiss?.call();
          ctrl.hide();
        },
        preferredWidth: widget.preferredWidth,
        preferredMaxHeight: 560,
        alignStart: false,
        preferBelow: true,
        reduceMotionOverride: widget.reduceMotionOverride,
        padding: const EdgeInsetsDirectional.all(4),
        borderRadius: BistreRadius.r10,
        child: ScrollEdgeFade(
          fadeColor: BistreTheme.of(ctx).bgElevated,
          child: widget.menuBuilder(
            ctx,
            ({bool immediate = false}) =>
                immediate ? ctrl.hideNow() : ctrl.hide(),
          ),
        ),
      ),
      builder: (ctx, open) =>
          _buildButton(ctx, open: open, onPressed: ctrl.toggle),
    );
  }
}
