import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import 'markdown_inline_parser.dart' show MdLinkDef;
import 'svg_preview_painter.dart';

/// Display math exactly as the model wrote it (math rendering off).
String typedMath(String latex) => '\$\$$latex\$\$';

/// Display settings shared by every block of one `MarkdownFolioView`.
class MdDisplay extends InheritedWidget {
  const MdDisplay({
    super.key,
    required this.renderMath,
    required this.refs,
    this.onOpenLink,
    required super.child,
  });

  final bool renderMath;
  final Map<String, MdLinkDef> refs;
  final ValueChanged<String>? onOpenLink;

  static bool rendersMath(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MdDisplay>()?.renderMath ??
      true;

  static ValueChanged<String>? linkOpener(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MdDisplay>()?.onOpenLink;

  static Map<String, MdLinkDef> refsOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MdDisplay>()?.refs ??
      const <String, MdLinkDef>{};

  @override
  bool updateShouldNotify(MdDisplay oldWidget) =>
      renderMath != oldWidget.renderMath ||
      onOpenLink != oldWidget.onOpenLink ||
      !identical(refs, oldWidget.refs);
}

/// Lines per independently built, laid-out, and painted code-fence chunk (Spec 08).
const int kCodeChunkLines = 8;

/// SVG diagram preview widget rendered when a fenced `svg` block toggles preview on.
class CodeSvgPreview extends StatelessWidget {
  const CodeSvgPreview({super.key, required this.svgSource});

  final String svgSource;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.all(14),
      child: SizedBox(
        height: 220,
        child: CustomPaint(
          painter: SafeSvgPreviewPainter(
            svgSource: svgSource,
            fallbackStroke: theme.inkPrimary,
            fallbackFill: theme.accentBrass,
          ),
          size: const Size(double.infinity, 220),
        ),
      ),
    );
  }
}

/// Per-fence wrap toggles that survive list virtualization (cards scrolled out of view are
/// disposed, so the choice lives here, keyed by the fence's content hash).
class CodeWrapOverrides extends ChangeNotifier {
  final Map<int, bool> _byFence = <int, bool>{};

  bool? overrideFor(int fenceKey) => _byFence[fenceKey];

  void set(int fenceKey, bool wrap) {
    if (_byFence[fenceKey] == wrap) return;
    _byFence[fenceKey] = wrap;
    notifyListeners();
  }

  void clear() {
    if (_byFence.isEmpty) return;
    _byFence.clear();
    notifyListeners();
  }
}

/// Provides the effective default wrap (preference + viewport width) and the per-fence
/// overrides to every code block below it.
class CodeWrapScope extends InheritedNotifier<CodeWrapOverrides> {
  const CodeWrapScope({
    super.key,
    required this.wrapByDefault,
    required CodeWrapOverrides overrides,
    required super.child,
  }) : super(notifier: overrides);

  final bool wrapByDefault;

  static CodeWrapScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CodeWrapScope>();

  /// Effective wrap for one fence (its own toggle wins over the default).
  static bool wrapFor(BuildContext context, int fenceKey) {
    final scope = maybeOf(context);
    if (scope == null) return false;
    return scope.notifier?.overrideFor(fenceKey) ?? scope.wrapByDefault;
  }

  @override
  bool updateShouldNotify(CodeWrapScope oldWidget) =>
      oldWidget.wrapByDefault != wrapByDefault ||
      super.updateShouldNotify(oldWidget);
}
