import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diagram_viewer_stage.dart';
import 'svg_preview_painter.dart';

/// Display math exactly as the model wrote it (math rendering off).
String typedMath(String latex) => '\$\$$latex\$\$';

/// Lines per code-fence band budget constant.
const int kCodeChunkLines = 8;

final RegExp _kSvgLabelRe = RegExp(
  r'<(title|desc)\b[^>]*>([\s\S]*?)</\1>',
  caseSensitive: false,
);
final RegExp _kXmlTagRe = RegExp(r'<[^>]*>');
final RegExp _kWhitespaceRe = RegExp(r'\s+');

/// Extracts a concise accessible label from `<title>` or `<desc>` in [svgSource],
/// falling back to [fallback] when neither contains visible text.
String extractSvgAccessibleLabel(String svgSource, String fallback) {
  String? desc;
  for (final match in _kSvgLabelRe.allMatches(svgSource)) {
    final text = (match.group(2) ?? '')
        .replaceAll(_kXmlTagRe, ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll(_kWhitespaceRe, ' ')
        .trim();
    if (text.isEmpty) continue;
    final clipped = text.length > 160
        ? text.substring(0, 160).trimRight()
        : text;
    if (match.group(1)!.toLowerCase() == 'title') return clipped;
    desc ??= clipped;
  }
  return desc ?? fallback;
}

/// Per-fence wrap toggles that survive list virtualization (cards scrolled out of view are
/// disposed, so the choice lives here, keyed by the fence's content hash).
class CodeWrapOverrides extends ChangeNotifier {
  final Map<int, bool> _byFence = {};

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

/// Interactive SVG preview stage mounted inside `CodeBlockSurface` when previewing SVG code.
class CodeSvgPreviewSlot extends StatelessWidget {
  const CodeSvgPreviewSlot({super.key, required this.svgSource});

  final String svgSource;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = extractSvgAccessibleLabel(
      svgSource,
      l10n.t(L10nKey.chatSvgA11yFallback),
    );
    final canvasBg = theme.reducedEffects
        ? theme.bgCanvas
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.34 : 0.38),
            theme.codeCardSurface,
          );
    final fallbackFill = BistreAccentOption.readableInk(theme.accentBrass, [
      canvasBg,
    ], theme.inkPrimary);
    return DiagramViewerStage(
      title: label,
      canvasBg: canvasBg,
      framed: false,
      showHeader: false,
      canvasBuilder: (_, fullscreen) => Padding(
        padding: const EdgeInsetsDirectional.all(14),
        child: SizedBox(
          width: fullscreen ? 520 : double.infinity,
          height: fullscreen ? 420 : 220,
          child: Semantics(
            container: true,
            image: true,
            label: label,
            child: CustomPaint(
              painter: SafeSvgPreviewPainter(
                svgSource: svgSource,
                fallbackStroke: theme.inkPrimary,
                fallbackFill: fallbackFill,
              ),
              size: Size(
                fullscreen ? 520 : double.infinity,
                fullscreen ? 420 : 220,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
