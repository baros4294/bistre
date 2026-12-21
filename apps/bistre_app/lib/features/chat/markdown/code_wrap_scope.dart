import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_inline_parser.dart' show MdInline, MdLinkDef, MdText;
import 'svg_preview_painter.dart';

/// Display math exactly as the model wrote it (math rendering off).
String typedMath(String latex) => '\$\$$latex\$\$';

final RegExp _kLtrTokenRe = RegExp(
  r'^(?:https?://|mailto:|file://|/\S+$|[A-Za-z]:[\\/])',
);

const String _kBidiLri = '\u2066';
const String _kBidiFsi = '\u2068';
const String _kBidiPdi = '\u2069';

/// Wraps inline Markdown link spans in LRI (bare URLs/paths) or FSI (arbitrary labels) under RTL.
InlineSpan isolateMarkdownLink(
  List<MdInline> children,
  List<InlineSpan> spans,
  TextStyle style,
) {
  final isLtr =
      children.length == 1 &&
      children.first is MdText &&
      _kLtrTokenRe.hasMatch((children.first as MdText).text.trim());
  return TextSpan(
    text: isLtr ? _kBidiLri : _kBidiFsi,
    style: style,
    children: <InlineSpan>[
      ...spans,
      TextSpan(text: _kBidiPdi, style: style),
    ],
  );
}

/// Formats an inline Markdown image alt/URL label with FSI (alt prose) or LRI (bare URL) under RTL.
String isolateMarkdownImageLabel(
  String alt,
  String url, {
  required bool isRtl,
}) {
  final trimmed = alt.trim();
  final raw = trimmed.isEmpty ? url : trimmed;
  if (!isRtl) return raw;
  return trimmed.isEmpty || _kLtrTokenRe.hasMatch(raw)
      ? bidiIsolateLtr(raw)
      : bidiIsolateAuto(raw);
}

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
      (!(refs.isEmpty && oldWidget.refs.isEmpty) &&
          !identical(refs, oldWidget.refs));
}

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

/// SVG diagram preview widget rendered when a fenced `svg` block toggles preview on.
class _CodeSvgPreview extends StatelessWidget {
  const _CodeSvgPreview({required this.svgSource});

  final String svgSource;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = extractSvgAccessibleLabel(
      svgSource,
      l10n.t(L10nKey.chatSvgA11yFallback),
    );
    return Padding(
      padding: const EdgeInsetsDirectional.all(14),
      child: SizedBox(
        height: 220,
        child: Semantics(
          container: true,
          image: true,
          label: label,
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

enum CodeBodyAspect { label, completed, tail, svg }

/// Fine-grained `InheritedModel` isolating header count, completed chunks, live tail, and SVG.
class CodeBodyScope extends InheritedModel<CodeBodyAspect> {
  const CodeBodyScope({
    super.key,
    required this.langLabel,
    required this.completedVersion,
    required this.completedChunks,
    required this.tailVersion,
    required this.tailWidget,
    required this.svgCode,
    required super.child,
  });

  final String langLabel;
  final int completedVersion;
  final List<Widget> completedChunks;
  final int tailVersion;
  final Widget? tailWidget;
  final String svgCode;

  @override
  bool updateShouldNotify(CodeBodyScope oldWidget) =>
      langLabel != oldWidget.langLabel ||
      completedVersion != oldWidget.completedVersion ||
      tailVersion != oldWidget.tailVersion ||
      svgCode != oldWidget.svgCode;

  @override
  bool updateShouldNotifyDependent(
    CodeBodyScope oldWidget,
    Set<CodeBodyAspect> dependencies,
  ) =>
      (dependencies.contains(CodeBodyAspect.label) &&
          langLabel != oldWidget.langLabel) ||
      (dependencies.contains(CodeBodyAspect.completed) &&
          completedVersion != oldWidget.completedVersion) ||
      (dependencies.contains(CodeBodyAspect.tail) &&
          tailVersion != oldWidget.tailVersion) ||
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
    return InkText(
      label,
      role: InkTextRole.captionMeta,
      color: theme.inkSecondary,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class CodeChunkColumn extends StatelessWidget {
  const CodeChunkColumn({super.key});

  @override
  Widget build(BuildContext context) => LineSelection(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Semantics(
          container: true,
          child: const LineSelection(
            appendOrder: true,
            child: _CompletedCodeChunks(),
          ),
        ),
        RepaintBoundary(
          child: Semantics(container: true, child: const _LiveTailCodeChunk()),
        ),
      ],
    ),
  );
}

class _CompletedCodeChunks extends StatefulWidget {
  const _CompletedCodeChunks();

  @override
  State<_CompletedCodeChunks> createState() => _CompletedCodeChunksState();
}

class _CompletedCodeChunksState extends State<_CompletedCodeChunks> {
  final List<Widget> _frozenBuckets = <Widget>[];
  List<Widget>? _lastCompletedRef;
  int _lastCompletedLen = 0, _lastCompletedVersion = -1;
  TextScaler? _lastScaler;

  @override
  Widget build(BuildContext context) {
    final scope = CodeBodyScope.of(context, CodeBodyAspect.completed);
    final completed = scope.completedChunks;
    final scaler = MediaQuery.textScalerOf(context);
    if (completed.isEmpty ||
        !identical(_lastCompletedRef, completed) ||
        completed.length < _lastCompletedLen ||
        scope.completedVersion != _lastCompletedVersion ||
        scaler != _lastScaler) {
      _frozenBuckets.clear();
    }
    _lastCompletedRef = completed;
    _lastCompletedLen = completed.length;
    _lastCompletedVersion = scope.completedVersion;
    _lastScaler = scaler;
    if (completed.isEmpty) return const SizedBox.shrink();

    final fullBuckets = completed.length ~/ _kChunksPerRepaintBucket;
    if (_frozenBuckets.length > fullBuckets) {
      _frozenBuckets.removeRange(fullBuckets, _frozenBuckets.length);
    }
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
      children: <Widget>[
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
  Widget build(BuildContext context) =>
      CodeBodyScope.of(context, CodeBodyAspect.tail).tailWidget ??
      const SizedBox.shrink();
}

class _CodeChunkStack extends MultiChildRenderObjectWidget {
  const _CodeChunkStack({
    required this.completedCount,
    required this.textScaler,
    required super.children,
  });

  final int completedCount;
  final TextScaler textScaler;

  @override
  _RenderCodeChunkStack createRenderObject(BuildContext context) =>
      _RenderCodeChunkStack(
        completedCount: completedCount,
        textScaler: textScaler,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCodeChunkStack renderObject,
  ) {
    renderObject
      ..completedCount = completedCount
      ..textScaler = textScaler;
  }
}

class _CodeChunkParentData extends ContainerBoxParentData<RenderBox> {}

/// Vertical code-chunk stack that caches prefix geometry across monotonically appended
/// completed chunks, reducing steady-state streaming `performLayout` from O(chunks) to O(1).
class _RenderCodeChunkStack extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CodeChunkParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CodeChunkParentData> {
  _RenderCodeChunkStack({
    required int completedCount,
    required TextScaler textScaler,
  }) : _completedCount = completedCount,
       _textScaler = textScaler;

  int _completedCount;
  TextScaler _textScaler;
  BoxConstraints? _lastConstraints;
  int _cachedPrefixCount = 0;
  RenderBox? _lastPrefixChild;
  double _cachedPrefixHeight = 0;
  double _cachedPrefixMaxWidth = 0;

  set completedCount(int value) {
    if (_completedCount == value) return;
    if (value < _cachedPrefixCount) _invalidatePrefix();
    _completedCount = value;
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (_textScaler == value) return;
    _textScaler = value;
    _invalidatePrefix();
    markNeedsLayout();
  }

  void _invalidatePrefix() {
    _cachedPrefixCount = 0;
    _lastPrefixChild = null;
    _cachedPrefixHeight = 0;
    _cachedPrefixMaxWidth = 0;
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CodeChunkParentData) {
      child.parentData = _CodeChunkParentData();
    }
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
    RenderBox? child;
    var index = 0;
    var y = 0.0;
    var maxW = 0.0;
    if (canResume) {
      child = childAfter(_lastPrefixChild!);
      index = _cachedPrefixCount;
      y = _cachedPrefixHeight;
      maxW = _cachedPrefixMaxWidth;
    } else {
      _invalidatePrefix();
      child = firstChild;
    }
    while (child != null) {
      child.layout(childConstraints, parentUsesSize: true);
      (child.parentData! as _CodeChunkParentData).offset = Offset(0, y);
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

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

class CodeSvgPreviewSlot extends StatelessWidget {
  const CodeSvgPreviewSlot({super.key});

  @override
  Widget build(BuildContext context) => _CodeSvgPreview(
    svgSource: CodeBodyScope.of(context, CodeBodyAspect.svg).svgCode,
  );
}

/// Direct `Text.rich` code chunk preserving exact selection and text semantics.
class CodeChunkRichText extends StatelessWidget {
  const CodeChunkRichText({
    super.key,
    required this.span,
    required this.softWrap,
  });

  final TextSpan span;
  final bool softWrap;

  @override
  Widget build(BuildContext context) =>
      Text.rich(span, textDirection: TextDirection.ltr, softWrap: softWrap);
}
