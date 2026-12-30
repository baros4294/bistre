import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_scrollbar.dart' show BistreScrollbar;
import '../../../design/motion/scroll_edge_fade.dart'
    show paintHorizontalScrollEdgeFade;
import '../../../design/theme/bistre_theme.dart';
import 'code_block_controller.dart';
import 'render_code_block_surface.dart' show RenderCodeBlockSurface;

/// Shared geometry constants for [RenderCodeBlockSurface] body and gutter layout.
abstract final class StreamingCodeMetrics {
  static const double codeLUnwrapped = 14.0;
  static const double codeRUnwrapped = 18.0;
  static const double codeLWrapped = 16.0;
  static const double codeRWrapped = 16.0;
  static const double codeV = 12.0;
  static const double gutterPadL = 12.0;
  static const double gutterPadR = 10.0;
  static const double gutterBorderW = 1.0;
}

/// Pointer wheel and horizontal-drag scroll delegate for [RenderCodeBlockSurface].
final class CodeHorizontalScrollDelegate {
  double scrollOffsetX = 0.0;
  double maxScrollExtentX = 0.0;
  Offset? _dragStart;
  double _dragStartScrollX = 0.0;
  bool _draggingHorizontal = false;

  void resetExtent() => maxScrollExtentX = scrollOffsetX = 0.0;

  void clampOffset() {
    if (scrollOffsetX > maxScrollExtentX) scrollOffsetX = maxScrollExtentX;
  }

  bool scrollBy(double dx) {
    if (maxScrollExtentX <= 0.5) return false;
    final next = (scrollOffsetX + dx).clamp(0.0, maxScrollExtentX);
    if ((next - scrollOffsetX).abs() < 0.5) return false;
    scrollOffsetX = next;
    return true;
  }

  bool scrollToEdge({required bool start}) {
    if (maxScrollExtentX <= 0.5) return false;
    final next = start ? 0.0 : maxScrollExtentX;
    if ((next - scrollOffsetX).abs() < 0.5) return false;
    scrollOffsetX = next;
    return true;
  }

  void handleEvent(PointerEvent event, {required VoidCallback onNeedsPaint}) {
    if (event is PointerScrollEvent && maxScrollExtentX > 0.5) {
      if (event.scrollDelta.dx != 0.0 && scrollBy(event.scrollDelta.dx)) {
        onNeedsPaint();
      }
    } else if (event is PointerDownEvent &&
        event.buttons == kPrimaryButton &&
        maxScrollExtentX > 0.5) {
      _dragStart = event.localPosition;
      _dragStartScrollX = scrollOffsetX;
      _draggingHorizontal = false;
    } else if (event is PointerMoveEvent && _dragStart != null) {
      final delta = event.localPosition - _dragStart!;
      if (!_draggingHorizontal &&
          delta.dx.abs() > 8.0 &&
          delta.dx.abs() > delta.dy.abs() * 1.5) {
        _draggingHorizontal = true;
      }
      if (!_draggingHorizontal) return;
      final next = (_dragStartScrollX - delta.dx).clamp(0.0, maxScrollExtentX);
      if ((next - scrollOffsetX).abs() >= 0.5) {
        scrollOffsetX = next;
        onNeedsPaint();
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _dragStart = null;
      _draggingHorizontal = false;
    }
  }
}

final class _CodeHScrollIntent extends Intent {
  const _CodeHScrollIntent(this.delta);
  final double delta;
}

const Map<ShortcutActivator, Intent> _kCodeHScrollShortcuts = {
  SingleActivator(LogicalKeyboardKey.arrowLeft): _CodeHScrollIntent(-1),
  SingleActivator(LogicalKeyboardKey.arrowRight): _CodeHScrollIntent(1),
  SingleActivator(LogicalKeyboardKey.home): _CodeHScrollIntent(
    double.negativeInfinity,
  ),
  SingleActivator(LogicalKeyboardKey.end): _CodeHScrollIntent(double.infinity),
};

/// Wraps a horizontally scrollable code surface with keyboard arrow/Home/End shortcuts.
Widget buildCodeHScrollDetector({
  required FocusNode focusNode,
  required ValueChanged<double> onScroll,
  required Widget child,
}) => FocusableActionDetector(
  focusNode: focusNode,
  shortcuts: _kCodeHScrollShortcuts,
  actions: <Type, Action<Intent>>{
    _CodeHScrollIntent: CallbackAction<_CodeHScrollIntent>(
      onInvoke: (i) {
        onScroll(i.delta);
        return null;
      },
    ),
  },
  child: child,
);

/// Paints the horizontal scroll thumb and edge-fade gradients for an unwrapped code body.
void paintCodeHorizontalScrollChrome(
  Canvas canvas, {
  required double left,
  required double top,
  required double viewportW,
  required double height,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required double textScale,
  required BistreThemeData theme,
  required Color fadeColor,
  required Paint fillPaint,
}) {
  final totalW = viewportW + maxScrollExtentX;
  final trackW = math.max(0.0, viewportW - 8.0);
  if (trackW > 0.0 && totalW > 0.0) {
    final thickness = theme.reducedEffects ? 5.0 : 4.0;
    final thumbW = (viewportW / totalW * trackW)
        .clamp(math.min(32.0, trackW), trackW)
        .toDouble();
    final frac = (scrollOffsetX / maxScrollExtentX).clamp(0.0, 1.0);
    final thumbX = left + 4.0 + frac * (trackW - thumbW);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          thumbX,
          top + height - 2.0 - thickness,
          thumbW,
          thickness,
        ),
        Radius.circular(thickness / 2.0),
      ),
      fillPaint..color = BistreScrollbar.resolveThumbColor(theme),
    );
  }
  paintHorizontalScrollEdgeFade(
    canvas,
    left: left,
    top: top,
    viewportWidth: viewportW,
    height: height,
    scrollOffsetX: scrollOffsetX,
    maxScrollExtentX: maxScrollExtentX,
    textScale: textScale,
    fadeColor: fadeColor,
  );
}

/// Leaf render widget backing [CodeBlockSurface]'s virtualized code body.
class CodeBlockRenderSurface extends LeafRenderObjectWidget {
  const CodeBlockRenderSurface({
    super.key,
    required this.controller,
    required this.config,
  });

  final CodeBlockController controller;
  final CodeSurfaceConfig config;

  @override
  RenderCodeBlockSurface createRenderObject(BuildContext context) =>
      RenderCodeBlockSurface(controller: controller, config: config);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderCodeBlockSurface renderObject,
  ) => renderObject.updateConfig(controller: controller, config: config);
}
