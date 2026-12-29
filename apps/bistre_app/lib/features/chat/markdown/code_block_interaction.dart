import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/controls/bistre_scrollbar.dart' show BistreScrollbar;
import '../../../design/motion/scroll_edge_fade.dart'
    show paintHorizontalScrollEdgeFade;
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import '../../../design/theme/bistre_theme.dart';
import 'code_block_controller.dart';
import 'code_block_header_layout.dart' show CodeSurfaceChromeState;
import 'markdown_code_card.dart' show codeLanguageIcon;
import 'render_code_block_surface.dart' show RenderCodeBlockSurface;

/// Cached theme-derived chrome colors resolved once per theme change on
/// `CodeSurfaceChromeState` so paint frames perform zero contrast searches.
typedef CodeChromeColors = ({
  Color headerSurface,
  Color gutterBg,
  Color gutterInk,
  Color langIconColor,
  Color labelColor,
  Color restInk,
  Color prominentInk,
  Color copiedInk,
  Color svgToggleIconColor,
  Color svgToggleActiveIconColor,
});

/// Shared geometry constants matching `CodeBlockSurface` to sub-pixel precision.
abstract final class StreamingCodeMetrics {
  static const double padStart = 14.0;
  static const double padEnd = 8.0;
  static const double padV = 6.0;
  static const double iconBase = 13.0;
  static const double iconGap = 7.0;
  static const double actionBase = 26.0;
  static const double actionGap = 2.0;
  static const double dividerH = 1.0;
  static const double codeL = 16.0;
  static const double codeR = 20.0;
  static const double codeLUnwrapped = 14.0;
  static const double codeRUnwrapped = 18.0;
  static const double codeLWrapped = 16.0;
  static const double codeRWrapped = 16.0;
  static const double codeV = 12.0;
  static const double gutterPadL = 12.0;
  static const double gutterPadR = 10.0;
  static const double gutterBorderW = 1.0;
}

/// Async SVG `PictureInfo` cache for [RenderCodeBlockSurface] header icons.
final class CodeIconPictureCache {
  final Map<String, PictureInfo?> pictures = <String, PictureInfo?>{};
  final Set<String> _requested = <String>{};

  void ensure(
    BistreUiIcon icon, {
    required bool Function() isAlive,
    required VoidCallback onLoaded,
  }) {
    final path = icon.assetPath;
    final cached = EngravedIcon.cachedPicture(path);
    if (cached != null) {
      pictures[path] = cached;
      return;
    }
    if (!_requested.add(path)) return;
    unawaited(
      EngravedIcon.loadPicture(path).then((loaded) {
        if (!isAlive() || loaded == null) return;
        pictures[path] = loaded;
        onLoaded();
      }),
    );
  }

  void syncForSurface({
    required String language,
    required bool isOpen,
    required CodeSurfaceEnv env,
    required CodeSurfaceConfig config,
    required bool Function() isAlive,
    required VoidCallback onLoaded,
  }) {
    void load(BistreUiIcon icon) =>
        ensure(icon, isAlive: isAlive, onLoaded: onLoaded);
    load(codeLanguageIcon(language));
    if (isOpen) return;
    load(BistreUiIcon.chevronUp);
    load(config.copied ? BistreUiIcon.check : BistreUiIcon.copy);
    if (env.wrapOverrides != null) load(BistreUiIcon.wrap);
    if (config.hasSaveAction) load(BistreUiIcon.download);
    if (config.isSvg) {
      load(config.previewSvg ? BistreUiIcon.code : BistreUiIcon.diagram);
    }
  }
}

/// Pointer hover, wheel, and horizontal-drag scroll delegate for
/// [RenderCodeBlockSurface].
final class CodeHorizontalScrollDelegate {
  double scrollOffsetX = 0.0;
  double maxScrollExtentX = 0.0;
  CodeActionKind? hoveredAction;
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

  void handleEvent(
    PointerEvent event, {
    required CodeSurfaceChromeState chrome,
    required ValueChanged<CodeActionKind> onAction,
    required VoidCallback onNeedsPaint,
  }) {
    if (event is PointerHoverEvent) {
      final hit = chrome.hitAction(event.localPosition)?.kind;
      if (hit != hoveredAction) {
        hoveredAction = hit;
        onNeedsPaint();
      }
    } else if (event is PointerExitEvent && hoveredAction != null) {
      hoveredAction = null;
      onNeedsPaint();
    } else if (event is PointerScrollEvent && maxScrollExtentX > 0.5) {
      if (event.scrollDelta.dx != 0.0 && scrollBy(event.scrollDelta.dx)) {
        onNeedsPaint();
      }
    } else if (event is PointerDownEvent && event.buttons == kPrimaryButton) {
      final hit = chrome.hitAction(event.localPosition);
      if (hit != null) {
        onAction(hit.kind);
      } else if (maxScrollExtentX > 0.5 &&
          event.localPosition.dy > chrome.headerHeight) {
        _dragStart = event.localPosition;
        _dragStartScrollX = scrollOffsetX;
        _draggingHorizontal = false;
      }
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

/// Builds context menu entries from shared [CodeActionSpec] items.
List<ContextMenuEntry> buildCodeContextMenuEntries(
  List<CodeActionSpec> specs, {
  required bool folded,
  required ValueChanged<CodeActionKind> onAction,
}) {
  const order = <CodeActionKind>[
    CodeActionKind.copy,
    CodeActionKind.wrap,
    CodeActionKind.fold,
    CodeActionKind.save,
  ];
  final byKind = <CodeActionKind, CodeActionSpec>{
    for (final s in specs)
      if (s.kind != CodeActionKind.svgToggle) s.kind: s,
  };
  return <ContextMenuEntry>[
    for (final kind in order)
      if (byKind[kind] case final spec?)
        ContextMenuEntry(
          label: spec.label,
          icon: kind == CodeActionKind.fold && folded
              ? BistreUiIcon.chevronDown
              : spec.icon,
          onSelected: () => onAction(kind),
        ),
  ];
}

/// Builds the semantics and tap-target overlay aligned to [RenderCodeBlockSurface]
/// header action slots.
Widget buildCodeActionSemanticsOverlay({
  required CodeSurfaceEnv env,
  required List<CodeActionSpec> specs,
  required ValueChanged<CodeActionKind> onAction,
}) {
  final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
  final headerHeight = CodeSurfaceChromeState.measureHeaderHeight(env);
  final children = <Widget>[];
  for (var i = 0; i < specs.length; i++) {
    if (i > 0) {
      children.add(const SizedBox(width: StreamingCodeMetrics.actionGap));
    }
    final s = specs[i];
    final width = s.kind == CodeActionKind.svgToggle && s.text != null
        ? CodeSurfaceChromeState.measureSvgToggleWidth(env, s.text!)
        : actionDim;
    children.add(
      Semantics(
        button: true,
        enabled: true,
        label: s.label,
        expanded: s.expanded,
        toggled: s.toggled,
        onTap: () => onAction(s.kind),
        child: AdaptiveTapTarget(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onAction(s.kind),
            child: SizedBox(
              width: width,
              height: actionDim,
              child: s.text == null
                  ? null
                  : ExcludeSemantics(
                      child: Center(
                        child: Text(
                          s.text!,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.clip,
                          style: const TextStyle(
                            color: Color(0x00000000),
                            fontSize: 1,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
  return PositionedDirectional(
    top: (headerHeight - actionDim) / 2.0,
    end: StreamingCodeMetrics.padEnd,
    child: Row(mainAxisSize: MainAxisSize.min, children: children),
  );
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

/// Wraps a horizontally scrollable code surface with keyboard arrow/Home/End
/// scroll shortcuts.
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

/// Paints the horizontal scroll thumb and edge-fade gradients for an unwrapped
/// code block viewport.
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

/// Leaf render widget backing [CodeBlockSurface].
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
