import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/live_turn_notifier.dart' show LiveTurn;
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_wrap_scope.dart';
import 'markdown_code_card.dart';
import 'streaming_block_stack.dart';
import 'streaming_code_block_view.dart';
import 'streaming_markdown_tracker.dart';

export 'streaming_block_stack.dart'
    show RenderStreamingBlockStack, StreamingBlockStack;

/// Callback that renders a single projected [DisplayBlock] within a folio body.
typedef MarkdownBlockBuilder = Widget? Function(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  DisplayBlock block,
  TextStyle baseStyle, {
  required double gap,
});

/// Builds a rope-backed [FencedCodeCard] wrapped in a [RepaintBoundary] and
/// semantics container so streamed code fences avoid flattening the full rope.
Widget buildMarkdownRopeCodeCard(
  CodeDisplayBlock block, {
  Key? key,
  required LiveTextRope? streamRope,
  required String markdown,
  required ValueChanged<String> onCopyCode,
  required void Function(String code, String language)? onSaveCode,
  required bool foldCodeBlocks,
  StreamingCodeSpanCache? initialSpanCache,
}) => RepaintBoundary(
  key: key,
  child: Semantics(
    container: true,
    child: FencedCodeCard(
      language: block.language,
      code: '',
      sourceRope: streamRope,
      sourceBuffer: streamRope == null ? markdown : null,
      codeStart: block.codeStartUtf16,
      codeEnd: block.codeEndUtf16,
      onCopyCode: onCopyCode,
      onSave: onSaveCode,
      startFolded: foldCodeBlocks,
      isOpen: block.isOpen,
      initialSpanCache: initialSpanCache,
    ),
  ),
);

/// Incremental streaming Markdown renderer backed by [StreamingMarkdownTracker],
/// an immutable committed-prefix slot, and an isolated live-tail slot.
class MarkdownStreamingBody extends StatefulWidget {
  const MarkdownStreamingBody({
    super.key,
    required this.markdown,
    required this.streamRope,
    required this.streamId,
    required this.streamVersion,
    this.liveTurnListenable,
    required this.baseStyle,
    required this.gap,
    required this.compact,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    required this.onSaveCode,
    required this.blockBuilder,
  });

  final String markdown;
  final LiveTextRope? streamRope;
  final Object? streamId;
  final int streamVersion;
  final ValueListenable<LiveTurn?>? liveTurnListenable;
  final TextStyle baseStyle;
  final double gap;
  final bool compact;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final void Function(String code, String language)? onSaveCode;
  final MarkdownBlockBuilder blockBuilder;

  @override
  State<MarkdownStreamingBody> createState() => _MarkdownStreamingBodyState();
}

class _MarkdownStreamingBodyState extends State<MarkdownStreamingBody> {
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _committedWidgets = <Widget>[];
  final ValueNotifier<int> _committedRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _tailRevision = ValueNotifier<int>(0);
  final Map<int, StreamingCodeSpanCache> _spanCaches =
      <int, StreamingCodeSpanCache>{};
  final Set<int> _promotedBlocks = <int>{};

  int _builtCommittedCount = 0;
  Object? _committedVisualKey;
  TextScaler? _committedScaler;
  Widget? _cachedCommittedSlot;
  bool _pendingReset = false;

  LiveTextRope? _activeRope;
  String _activeMarkdown = '';
  Object? _activeStreamId;

  @override
  void initState() {
    super.initState();
    _syncSourceFromPropsOrListenable(notify: false);
    widget.liveTurnListenable?.addListener(_onLiveTurnTick);
  }

  @override
  void didUpdateWidget(covariant MarkdownStreamingBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.liveTurnListenable != widget.liveTurnListenable) {
      oldWidget.liveTurnListenable?.removeListener(_onLiveTurnTick);
      widget.liveTurnListenable?.addListener(_onLiveTurnTick);
    }
    _syncSourceFromPropsOrListenable(notify: true);
  }

  @override
  void dispose() {
    widget.liveTurnListenable?.removeListener(_onLiveTurnTick);
    _committedRevision.dispose();
    _tailRevision.dispose();
    _spanCaches.clear();
    _promotedBlocks.clear();
    _tracker.dispose();
    super.dispose();
  }

  void _onLiveTurnTick() => _syncSourceFromPropsOrListenable(notify: true);

  void _syncSourceFromPropsOrListenable({required bool notify}) {
    final turn = widget.liveTurnListenable?.value;
    final rope = turn != null ? turn.textRope : widget.streamRope;
    final markdown = turn != null
        ? (turn.textRope == null ? turn.text : '')
        : widget.markdown;
    final streamId = turn != null ? turn.nodeId : widget.streamId;

    final wasEmpty = _tracker.isEmpty;
    final prevDir = _tracker.contentDir;
    final prevCommitted = _tracker.committedCount;

    _activeRope = rope;
    _activeMarkdown = markdown;
    _activeStreamId = streamId;

    final didReset = _tracker.sync(
      streamId: streamId,
      rope: rope,
      markdown: markdown,
    );
    if (didReset) {
      _pendingReset = true;
      _spanCaches.clear();
      _promotedBlocks.clear();
    }
    if (!notify) return;

    if (didReset ||
        wasEmpty != _tracker.isEmpty ||
        prevDir != _tracker.contentDir) {
      if (mounted) setState(() {});
      return;
    }
    if (_tracker.committedCount != prevCommitted) {
      _committedRevision.value++;
    }
    _tailRevision.value++;
  }

  void _promoteCodeBlock(int index) {
    if (_promotedBlocks.add(index)) {
      _tailRevision.value++;
    }
  }

  String _openCodeHeaderLabel(
    BistreLocalizationController? l10n,
    String language,
    TextDirection dir,
  ) {
    if (language.isEmpty) {
      return l10n?.t(L10nKey.modeCode) ?? 'Code';
    }
    final isRtlLocale = l10n?.textDirection == TextDirection.rtl;
    if ((dir == TextDirection.rtl || isRtlLocale) && l10n != null) {
      return l10n.isolateLtr(language);
    }
    return language;
  }

  Widget _buildOpenCodeSurface(
    BuildContext context,
    BistreLocalizationController? l10n,
    CodeDisplayBlock block, {
    required int index,
    required Key key,
  }) {
    final wrapScope = CodeWrapScope.maybeOf(context);
    final wrap = wrapScope?.wrapByDefault ?? false;
    final cache = _spanCaches.putIfAbsent(index, StreamingCodeSpanCache.new);
    final rope = block.isRopeBacked ? _activeRope : null;
    final sourceText = block.isRopeBacked
        ? (rope == null ? _activeMarkdown : '')
        : block.code;
    final codeStart = block.isRopeBacked ? block.codeStartUtf16 : 0;
    final codeEnd = block.isRopeBacked ? block.codeEndUtf16 : block.code.length;
    return RepaintBoundary(
      key: key,
      child: StreamingCodeBlockView(
        language: block.language,
        icon: codeLanguageIcon(block.language),
        headerLabel: _openCodeHeaderLabel(
          l10n,
          block.language,
          Directionality.of(context),
        ),
        sourceRope: rope,
        sourceText: sourceText,
        codeStart: codeStart,
        codeEnd: codeEnd,
        wrap: wrap,
        folded: widget.foldCodeBlocks,
        onPromote: () => _promoteCodeBlock(index),
        spanCache: cache,
      ),
    );
  }

  Widget? _buildStreamingBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block, {
    required int index,
    required Key key,
  }) {
    if (block is CodeDisplayBlock) {
      if (block.isOpen && !_promotedBlocks.contains(index)) {
        return _buildOpenCodeSurface(
          context,
          l10n,
          block,
          index: index,
          key: key,
        );
      }
      final spanCache = _spanCaches[index];
      return block.isRopeBacked
          ? buildMarkdownRopeCodeCard(
              block,
              key: key,
              streamRope: _activeRope,
              markdown: _activeMarkdown,
              onCopyCode: widget.onCopyCode,
              onSaveCode: widget.onSaveCode,
              foldCodeBlocks: widget.foldCodeBlocks,
              initialSpanCache: spanCache,
            )
          : RepaintBoundary(
              key: key,
              child: Semantics(
                container: true,
                child: FencedCodeCard(
                  language: block.language,
                  code: block.code,
                  onCopyCode: widget.onCopyCode,
                  onSave: widget.onSaveCode,
                  startFolded: widget.foldCodeBlocks,
                  isOpen: block.isOpen,
                  initialSpanCache: spanCache,
                ),
              ),
            );
    }
    final rendered = widget.blockBuilder(
      context,
      theme,
      l10n,
      block,
      widget.baseStyle,
      gap: widget.gap,
    );
    return rendered == null
        ? null
        : RepaintBoundary(
            key: key,
            child: Semantics(container: true, child: rendered),
          );
  }

  void _appendStreamingBlockWidget(
    List<Widget> target,
    BuildContext innerContext,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block, {
    required int index,
    bool leadingGap = false,
  }) {
    final blockKey = ValueKey<String>(
      'streaming_block:$index:${block.runtimeType}',
    );
    final w = _buildStreamingBlock(
      innerContext,
      theme,
      l10n,
      block,
      index: index,
      key: blockKey,
    );
    if (w == null) return;
    if (leadingGap || target.isNotEmpty) {
      target.add(
        SizedBox(key: ValueKey<String>('gap:$index'), height: widget.gap),
      );
    }
    target.add(StreamingBlockSlot(key: blockKey, child: w));
  }

  Widget _buildCommittedSlot(
    BuildContext innerContext,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    TextDirection contentDir,
    TextScaler textScaler,
  ) {
    final hasSearch = SearchHighlightScope.maybeOf(innerContext) != null;
    final visualKey = (
      theme,
      l10n?.activeLocale,
      widget.compact,
      widget.renderMath,
      widget.foldCodeBlocks,
      contentDir,
      widget.onSaveCode != null,
      _activeStreamId,
    );
    final committedCount = _tracker.committedCount;
    final mustReset =
        _pendingReset ||
        hasSearch ||
        _committedVisualKey != visualKey ||
        committedCount < _builtCommittedCount;
    _pendingReset = false;
    var changed = mustReset || _cachedCommittedSlot == null;
    if (mustReset) {
      _committedWidgets.clear();
      _builtCommittedCount = 0;
      _committedVisualKey = hasSearch ? null : visualKey;
    }
    if (committedCount > _builtCommittedCount) {
      final blocks = _tracker.blocks;
      for (var i = _builtCommittedCount; i < committedCount; i++) {
        _appendStreamingBlockWidget(
          _committedWidgets,
          innerContext,
          theme,
          l10n,
          blocks[i],
          index: i,
        );
      }
      _builtCommittedCount = committedCount;
      changed = true;
    }
    if (_committedScaler != textScaler) {
      _committedScaler = textScaler;
      changed = true;
    }
    if (changed) {
      _cachedCommittedSlot = _committedWidgets.isEmpty
          ? const SizedBox.shrink()
          : LineSelection(
              appendOrder: true,
              slotOrder: 0,
              child: StreamingBlockStack(
                committedChildCount: _committedWidgets.length,
                textScaler: textScaler,
                children: List<Widget>.unmodifiable(_committedWidgets),
              ),
            );
    }
    return _cachedCommittedSlot!;
  }

  Widget _buildLiveTailSlot(
    BuildContext innerContext,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
  ) {
    final blocks = _tracker.blocks;
    final committedCount = _tracker.committedCount;
    if (committedCount >= blocks.length) return const SizedBox.shrink();
    final tailChildren = <Widget>[];
    for (var i = committedCount; i < blocks.length; i++) {
      _appendStreamingBlockWidget(
        tailChildren,
        innerContext,
        theme,
        l10n,
        blocks[i],
        index: i,
        leadingGap: i == committedCount && committedCount > 0,
      );
    }
    if (tailChildren.isEmpty) return const SizedBox.shrink();
    return LineSelection(
      appendOrder: true,
      slotOrder: 1,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: tailChildren,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_tracker.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final contentDir = _tracker.contentDir ?? Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    return RepaintBoundary(
      child: Directionality(
        textDirection: contentDir,
        child: LineSelection(
          key: ValueKey<String?>(l10n?.activeLocale),
          appendOrder: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ValueListenableBuilder<int>(
                valueListenable: _committedRevision,
                builder: (innerContext, _, _) => _buildCommittedSlot(
                  innerContext,
                  theme,
                  l10n,
                  contentDir,
                  textScaler,
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: _tailRevision,
                builder: (innerContext, _, _) =>
                    _buildLiveTailSlot(innerContext, theme, l10n),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
