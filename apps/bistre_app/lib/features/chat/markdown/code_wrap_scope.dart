import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart'
    show BistreMultiChildRenderBox, MultiChildBoxParentData;
import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'svg_preview_painter.dart';
import 'syntax_specimen.dart';

/// Display math exactly as the model wrote it (math rendering off).
String typedMath(String latex) => '\$\$$latex\$\$';

/// Lines per independently built, laid-out, and painted code-fence chunk (Spec 08).
const int kCodeChunkLines = 8;

/// Completed chunks grouped per `RepaintBoundary` bucket (`8 * 8 = 64` lines) so
/// long fences keep `<= ~25` composited layers while never repainting frozen prefix buckets.
const int _kChunksPerRepaintBucket = 8;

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

enum CodeBodyAspect { label, lineCount, completed, tail, activeLine, svg }

/// Fine-grained `InheritedModel` isolating header label, line count, completed chunks,
/// pending/closed tail lines, active typing line, and SVG preview.
class CodeBodyScope extends InheritedModel<CodeBodyAspect> {
  const CodeBodyScope({
    super.key,
    required this.langLabel,
    this.lineCount = 1,
    required this.completedVersion,
    required this.resetVersion,
    required this.completedChunks,
    required this.tailVersion,
    required this.pendingLines,
    required this.tailWidget,
    required this.activeLineVersion,
    required this.activeLineWidget,
    required this.svgCode,
    required super.child,
  });

  final String langLabel, svgCode;
  final int lineCount,
      completedVersion,
      resetVersion,
      tailVersion,
      activeLineVersion;
  final List<Widget> completedChunks, pendingLines;
  final Widget? tailWidget, activeLineWidget;

  @override
  bool updateShouldNotify(CodeBodyScope oldWidget) =>
      langLabel != oldWidget.langLabel ||
      lineCount != oldWidget.lineCount ||
      completedVersion != oldWidget.completedVersion ||
      resetVersion != oldWidget.resetVersion ||
      tailVersion != oldWidget.tailVersion ||
      activeLineVersion != oldWidget.activeLineVersion ||
      svgCode != oldWidget.svgCode;

  @override
  bool updateShouldNotifyDependent(
    CodeBodyScope oldWidget,
    Set<CodeBodyAspect> dependencies,
  ) =>
      (dependencies.contains(CodeBodyAspect.label) &&
          langLabel != oldWidget.langLabel) ||
      (dependencies.contains(CodeBodyAspect.lineCount) &&
          lineCount != oldWidget.lineCount) ||
      (dependencies.contains(CodeBodyAspect.completed) &&
          (completedVersion != oldWidget.completedVersion ||
              resetVersion != oldWidget.resetVersion)) ||
      (dependencies.contains(CodeBodyAspect.tail) &&
          tailVersion != oldWidget.tailVersion) ||
      (dependencies.contains(CodeBodyAspect.activeLine) &&
          activeLineVersion != oldWidget.activeLineVersion) ||
      (dependencies.contains(CodeBodyAspect.svg) &&
          svgCode != oldWidget.svgCode);

  static CodeBodyScope of(BuildContext context, CodeBodyAspect aspect) =>
      InheritedModel.inheritFrom<CodeBodyScope>(context, aspect: aspect)!;
}

class CodeLangLabel extends StatelessWidget {
  const CodeLangLabel({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final label = CodeBodyScope.of(context, CodeBodyAspect.label).langLabel;
    return InkText.caption(
      label,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      singleLine: true,
      tabularFigures: true,
    );
  }
}

class CodeLineNumberGutterSlot extends StatelessWidget {
  const CodeLineNumberGutterSlot({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final lineCount = CodeBodyScope.of(
      context,
      CodeBodyAspect.lineCount,
    ).lineCount;
    return CodeLineNumberGutter(
      lineCount: lineCount,
      verticalPadding: 12,
      surfaceColor: theme.codeCardSurface,
    );
  }
}

class CodeChunkColumn extends StatelessWidget {
  const CodeChunkColumn({super.key});

  @override
  Widget build(BuildContext context) => LineSelection(
    appendOrder: true,
    child: bistreColumn([
      Semantics(
        container: true,
        child: const LineSelection(
          appendOrder: true,
          slotOrder: 0,
          child: _CompletedCodeChunks(),
        ),
      ),
      RepaintBoundary(
        child: Semantics(
          container: true,
          child: const LineSelection(
            appendOrder: true,
            slotOrder: 1,
            child: _LiveTailCodeChunk(),
          ),
        ),
      ),
      RepaintBoundary(
        child: Semantics(
          container: true,
          child: const LineSelection(slotOrder: 2, child: _ActiveCodeLine()),
        ),
      ),
    ], start: true),
  );
}

class _CompletedCodeChunks extends StatefulWidget {
  const _CompletedCodeChunks();

  @override
  State<_CompletedCodeChunks> createState() => _CompletedCodeChunksState();
}

class _CompletedCodeChunksState extends State<_CompletedCodeChunks> {
  final List<Widget> _frozenBuckets = [];
  List<Widget>? _lastCompletedRef;
  int _lastCompletedLen = 0, _lastResetVersion = -1;
  TextScaler? _lastScaler;

  @override
  Widget build(BuildContext context) {
    final scope = CodeBodyScope.of(context, CodeBodyAspect.completed);
    final completed = scope.completedChunks;
    final scaler = MediaQuery.textScalerOf(context);
    if (completed.isEmpty ||
        !identical(_lastCompletedRef, completed) ||
        completed.length < _lastCompletedLen ||
        scope.resetVersion != _lastResetVersion ||
        scaler != _lastScaler) {
      _frozenBuckets.clear();
    }
    _lastCompletedRef = completed;
    _lastCompletedLen = completed.length;
    _lastResetVersion = scope.resetVersion;
    _lastScaler = scaler;
    if (completed.isEmpty) return const SizedBox.shrink();

    final fullBuckets = completed.length ~/ _kChunksPerRepaintBucket;
    while (_frozenBuckets.length < fullBuckets) {
      final start = _frozenBuckets.length * _kChunksPerRepaintBucket;
      _frozenBuckets.add(
        _buildBucket(
          _frozenBuckets.length,
          completed.sublist(start, start + _kChunksPerRepaintBucket),
          scaler,
        ),
      );
    }
    final remStart = fullBuckets * _kChunksPerRepaintBucket;
    return _CodeChunkStack(
      completedCount: _frozenBuckets.length,
      textScaler: scaler,
      children: [
        ..._frozenBuckets,
        if (remStart < completed.length)
          _buildBucket(fullBuckets, completed.sublist(remStart), scaler),
      ],
    );
  }

  Widget _buildBucket(int index, List<Widget> chunks, TextScaler scaler) =>
      RepaintBoundary(
        key: ValueKey<int>(index),
        child: Semantics(
          container: true,
          child: LineSelection(
            appendOrder: true,
            child: _CodeChunkStack(
              completedCount: chunks.length,
              textScaler: scaler,
              children: chunks,
            ),
          ),
        ),
      );
}

class _LiveTailCodeChunk extends StatelessWidget {
  const _LiveTailCodeChunk();

  @override
  Widget build(BuildContext context) {
    final scope = CodeBodyScope.of(context, CodeBodyAspect.tail);
    if (scope.pendingLines.isNotEmpty) {
      return _CodeChunkStack(
        completedCount: scope.pendingLines.length,
        batchVersion: scope.completedVersion,
        textScaler: MediaQuery.textScalerOf(context),
        children: List<Widget>.of(scope.pendingLines, growable: false),
      );
    }
    return scope.tailWidget ?? const SizedBox.shrink();
  }
}

class _ActiveCodeLine extends StatelessWidget {
  const _ActiveCodeLine();

  @override
  Widget build(BuildContext context) =>
      CodeBodyScope.of(context, CodeBodyAspect.activeLine).activeLineWidget ??
      const SizedBox.shrink();
}

class _CodeChunkStack extends MultiChildRenderObjectWidget {
  const _CodeChunkStack({
    required this.completedCount,
    this.batchVersion = 0,
    required this.textScaler,
    required super.children,
  });

  final int completedCount;
  final int batchVersion;
  final TextScaler textScaler;

  @override
  _RenderCodeChunkStack createRenderObject(BuildContext context) =>
      _RenderCodeChunkStack(
        completedCount: completedCount,
        batchVersion: batchVersion,
        textScaler: textScaler,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCodeChunkStack renderObject,
  ) => renderObject.update(completedCount, batchVersion, textScaler);
}

/// Vertical code-chunk stack that caches prefix geometry across monotonically appended
/// completed chunks, reducing steady-state streaming `performLayout` from O(chunks) to O(1).
class _RenderCodeChunkStack extends BistreMultiChildRenderBox {
  _RenderCodeChunkStack({
    required int completedCount,
    required int batchVersion,
    required TextScaler textScaler,
  }) : _completedCount = completedCount,
       _batchVersion = batchVersion,
       _textScaler = textScaler;

  int _completedCount;
  int _batchVersion;
  TextScaler _textScaler;
  BoxConstraints? _lastConstraints;
  int _cachedPrefixCount = 0;
  RenderBox? _lastPrefixChild;
  double _cachedPrefixHeight = 0, _cachedPrefixMaxWidth = 0;

  void update(int completedCount, int batchVersion, TextScaler textScaler) {
    if (_completedCount == completedCount &&
        _batchVersion == batchVersion &&
        _textScaler == textScaler) {
      return;
    }
    if (completedCount < _cachedPrefixCount ||
        _batchVersion != batchVersion ||
        _textScaler != textScaler) {
      _invalidatePrefix();
    }
    _completedCount = completedCount;
    _batchVersion = batchVersion;
    _textScaler = textScaler;
    markNeedsLayout();
  }

  void _invalidatePrefix() {
    _cachedPrefixCount = 0;
    _lastPrefixChild = null;
    _cachedPrefixHeight = _cachedPrefixMaxWidth = 0;
  }

  @override
  void remove(RenderBox child) {
    _invalidatePrefix();
    super.remove(child);
  }

  @override
  void move(RenderBox child, {RenderBox? after}) {
    _invalidatePrefix();
    super.move(child, after: after);
  }

  @override
  void performLayout() {
    final childConstraints = BoxConstraints(maxWidth: constraints.maxWidth);
    final canResume =
        _lastConstraints == childConstraints &&
        _cachedPrefixCount > 0 &&
        _cachedPrefixCount <= _completedCount &&
        _lastPrefixChild != null &&
        _lastPrefixChild!.parent == this;
    if (!canResume) _invalidatePrefix();
    var child = canResume ? childAfter(_lastPrefixChild!) : firstChild;
    var index = _cachedPrefixCount;
    var y = _cachedPrefixHeight;
    var maxW = _cachedPrefixMaxWidth;
    while (child != null) {
      child.layout(childConstraints, parentUsesSize: true);
      (child.parentData! as MultiChildBoxParentData).offset = Offset(0, y);
      y += child.size.height;
      maxW = math.max(maxW, child.size.width);
      index++;
      if (index == _completedCount) {
        _cachedPrefixCount = index;
        _lastPrefixChild = child;
        _cachedPrefixHeight = y;
        _cachedPrefixMaxWidth = maxW;
      }
      child = childAfter(child);
    }
    _lastConstraints = childConstraints;
    size = constraints.constrain(Size(maxW, y));
  }
}

class CodeSvgPreviewSlot extends StatelessWidget {
  const CodeSvgPreviewSlot({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final svgSource = CodeBodyScope.of(context, CodeBodyAspect.svg).svgCode;
    return const EdgeInsetsDirectional.all(14).pad(
      SizedBox(
        height: 220,
        child: Semantics(
          container: true,
          image: true,
          label: extractSvgAccessibleLabel(
            svgSource,
            BistreLocalizations.of(context).t(L10nKey.chatSvgA11yFallback),
          ),
          child: CustomPaint(
            painter: SafeSvgPreviewPainter(
              svgSource: svgSource,
              fallbackStroke: theme.inkPrimary,
              fallbackFill: theme.accentBrass,
            ),
            size: const Size(double.infinity, 220),
          ),
        ),
      ),
    );
  }
}

/// Direct `RichText` code chunk preserving `Text` identity, style inheritance, and selection.
class CodeChunkRichText extends Text {
  const CodeChunkRichText({
    super.key,
    required this.span,
    required bool super.softWrap,
  }) : super.rich(span, textDirection: TextDirection.ltr);

  final TextSpan span;

  @override
  Widget build(BuildContext context) {
    final d = DefaultTextStyle.of(context);
    final reg = SelectionContainer.maybeOf(context);
    return RichText(
      text: TextSpan(
        style: MediaQuery.boldTextOf(context)
            ? d.style.merge(const TextStyle(fontWeight: FontWeight.bold))
            : d.style,
        children: [span],
      ),
      textAlign: d.textAlign ?? TextAlign.start,
      textDirection: TextDirection.ltr,
      softWrap: softWrap ?? d.softWrap,
      overflow: d.overflow,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: d.maxLines,
      textWidthBasis: d.textWidthBasis,
      textHeightBehavior:
          d.textHeightBehavior ?? DefaultTextHeightBehavior.maybeOf(context),
      selectionRegistrar: reg,
      selectionColor: reg == null
          ? null
          : DefaultSelectionStyle.of(context).selectionColor ??
                DefaultSelectionStyle.defaultColor,
    );
  }
}
