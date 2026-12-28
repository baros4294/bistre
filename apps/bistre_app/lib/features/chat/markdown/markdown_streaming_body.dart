import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart' show SelectionRegistrar;
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/live_turn_notifier.dart' show LiveTurn;
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_block_controller.dart';
import 'code_block_surface.dart';
import 'streaming_block_stack.dart';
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

/// Builds a rope-backed unified [CodeBlockSurface] wrapped in a [RepaintBoundary].
Widget buildMarkdownRopeCodeSurface(
  CodeDisplayBlock block, {
  Key? key,
  required LiveTextRope? streamRope,
  required String markdown,
  required ValueChanged<String> onCopyCode,
  required void Function(String code, String language)? onSaveCode,
  required bool foldCodeBlocks,
  CodeBlockController? controller,
  CodeSurfaceEnv? sharedEnv,
}) => RepaintBoundary(
  key: key,
  child: CodeBlockSurface(
    controller: controller,
    sharedEnv: sharedEnv,
    language: block.language,
    sourceRope: streamRope,
    sourceBuffer: streamRope == null ? markdown : null,
    codeStart: block.codeStartUtf16,
    codeEnd: block.codeEndUtf16,
    onCopyCode: onCopyCode,
    onSave: onSaveCode,
    startFolded: foldCodeBlocks,
    isOpen: block.isOpen,
  ),
);

/// Incremental streaming Markdown renderer backed by [StreamingMarkdownTracker],
/// a shared [CodeSurfaceEnv], and one unified [StreamingBlockStack] so code
/// fences transition from open to committed with zero widget swaps.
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

  @visibleForTesting
  static int debugStackBuildCount = 0;

  @visibleForTesting
  static int debugEnvLookupCount = 0;

  @visibleForTesting
  static void debugResetCounters() {
    debugStackBuildCount = 0;
    debugEnvLookupCount = 0;
  }

  @override
  State<MarkdownStreamingBody> createState() => _MarkdownStreamingBodyState();
}

class _MarkdownStreamingBodyState extends State<MarkdownStreamingBody> {
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _stackChildren = <Widget>[];
  final List<Type> _builtBlockTypes = <Type>[];
  final List<int> _blockChildCounts = <int>[];
  final Map<int, CodeBlockController> _codeControllers =
      <int, CodeBlockController>{};
  final Map<int, ValueNotifier<DisplayBlock>> _tailBlockNotifiers =
      <int, ValueNotifier<DisplayBlock>>{};
  final ValueNotifier<int> _stackRevision = ValueNotifier<int>(0);

  CodeSurfaceEnv? _surfaceEnv;
  SelectionRegistrar? _innerRegistrar;
  CodeSurfaceEnv? _cachedCodeEnv;
  CodeSurfaceEnv? _cachedCodeEnvBase;
  TextDirection? _cachedCodeEnvDir;
  SelectionRegistrar? _cachedCodeEnvRegistrar;
  bool _hasSearch = false;
  Object? _visualKey;
  Widget? _cachedStack;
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
  void didChangeDependencies() {
    super.didChangeDependencies();
    MarkdownStreamingBody.debugEnvLookupCount++;
    final nextEnv = CodeSurfaceEnv.of(context);
    _hasSearch = SearchHighlightScope.maybeOf(context) != null;
    final prev = _surfaceEnv;
    _surfaceEnv = nextEnv;
    if (prev != null && !prev.sameVisuals(nextEnv)) {
      final resolved = _effectiveCodeEnv();
      for (final ctrl in _codeControllers.values) {
        ctrl.updateEnv(resolved);
      }
      _cachedStack = null;
    }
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
    _stackRevision.dispose();
    _disposeBlockControllers();
    _tracker.dispose();
    super.dispose();
  }

  void _disposeBlockControllers() {
    for (final ctrl in _codeControllers.values) {
      ctrl.dispose();
    }
    _codeControllers.clear();
    for (final notifier in _tailBlockNotifiers.values) {
      notifier.dispose();
    }
    _tailBlockNotifiers.clear();
  }

  CodeSurfaceEnv _effectiveCodeEnv() {
    final env = _surfaceEnv!;
    final dir = _tracker.contentDir;
    final reg = _innerRegistrar;
    final cached = _cachedCodeEnv;
    if (cached != null &&
        identical(_cachedCodeEnvBase, env) &&
        _cachedCodeEnvDir == dir &&
        identical(_cachedCodeEnvRegistrar, reg)) {
      return cached;
    }
    final withDir = env.withTextDirection(dir ?? env.textDirection);
    final resolved = reg != null
        ? withDir.withSelectionRegistrar(reg)
        : withDir;
    _cachedCodeEnvBase = env;
    _cachedCodeEnvDir = dir;
    _cachedCodeEnvRegistrar = reg;
    _cachedCodeEnv = resolved;
    return resolved;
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
      _disposeBlockControllers();
    }
    if (!notify) return;

    if (didReset ||
        wasEmpty != _tracker.isEmpty ||
        prevDir != _tracker.contentDir) {
      if (mounted) setState(() {});
      return;
    }

    // Fast path: drive live block updates directly into existing controllers
    // without rebuilding StreamingBlockStack when block count and types match.
    final blocks = _tracker.blocks;
    final structureMatches = _canPatchInPlace(blocks, prevCommitted);
    if (structureMatches) {
      final env = _surfaceEnv != null ? _effectiveCodeEnv() : null;
      for (var i = prevCommitted; i < blocks.length; i++) {
        final block = blocks[i];
        if (block is CodeDisplayBlock) {
          _updateCodeController(_codeControllers[i]!, block, env);
        } else {
          final notifier = _tailBlockNotifiers[i];
          if (notifier != null) notifier.value = block;
        }
      }
      if (_tracker.committedCount != prevCommitted) {
        _cachedStack = null;
        _stackRevision.value++;
      }
      return;
    }

    _cachedStack = null;
    _stackRevision.value++;
  }

  bool _canPatchInPlace(List<DisplayBlock> blocks, int fromIndex) {
    if (_pendingReset || _hasSearch || _cachedStack == null) return false;
    if (blocks.length != _builtBlockTypes.length) return false;
    final start = fromIndex.clamp(0, blocks.length);
    for (var i = start; i < blocks.length; i++) {
      final block = blocks[i];
      if (block.runtimeType != _builtBlockTypes[i]) return false;
      if (block is CodeDisplayBlock) {
        if (!_codeControllers.containsKey(i)) return false;
      } else {
        if (!_tailBlockNotifiers.containsKey(i)) return false;
      }
    }
    return true;
  }

  void _updateCodeController(
    CodeBlockController ctrl,
    CodeDisplayBlock block,
    CodeSurfaceEnv? env,
  ) {
    final rope = block.isRopeBacked ? _activeRope : null;
    final buffer = block.isRopeBacked && rope == null ? _activeMarkdown : null;
    ctrl.update(
      language: block.language,
      code: block.isRopeBacked ? '' : block.code,
      sourceRope: rope,
      sourceBuffer: buffer,
      codeStart: block.isRopeBacked ? block.codeStartUtf16 : 0,
      codeEnd: block.isRopeBacked ? block.codeEndUtf16 : block.code.length,
      isOpen: block.isOpen,
      env: env,
    );
  }

  Widget? _buildBlockWidget(
    BuildContext innerContext,
    CodeSurfaceEnv env,
    DisplayBlock block, {
    required int index,
    required Key key,
  }) {
    if (block is CodeDisplayBlock) {
      final rope = block.isRopeBacked ? _activeRope : null;
      final buffer = block.isRopeBacked && rope == null
          ? _activeMarkdown
          : null;
      final ctrl = _codeControllers.putIfAbsent(
        index,
        () => CodeBlockController(
          language: block.language,
          code: block.isRopeBacked ? '' : block.code,
          sourceRope: rope,
          sourceBuffer: buffer,
          codeStart: block.isRopeBacked ? block.codeStartUtf16 : 0,
          codeEnd: block.isRopeBacked ? block.codeEndUtf16 : block.code.length,
          isOpen: block.isOpen,
          env: env,
        ),
      );
      _updateCodeController(ctrl, block, env);
      return RepaintBoundary(
        key: key,
        child: CodeBlockSurface(
          controller: ctrl,
          sharedEnv: env,
          language: block.language,
          onCopyCode: widget.onCopyCode,
          onSave: widget.onSaveCode,
          startFolded: widget.foldCodeBlocks,
          isOpen: block.isOpen,
        ),
      );
    }

    final notifier = _tailBlockNotifiers.putIfAbsent(
      index,
      () => ValueNotifier<DisplayBlock>(block),
    );
    notifier.value = block;
    return RepaintBoundary(
      key: key,
      child: ValueListenableBuilder<DisplayBlock>(
        valueListenable: notifier,
        builder: (ctx, liveBlock, _) {
          final rendered = widget.blockBuilder(
            ctx,
            env.theme,
            env.l10n,
            liveBlock,
            widget.baseStyle,
            gap: widget.gap,
          );
          if (rendered == null) return const SizedBox.shrink();
          return Semantics(container: true, child: rendered);
        },
      ),
    );
  }

  void _syncStackChildren(BuildContext innerContext, CodeSurfaceEnv env) {
    final blocks = _tracker.blocks;
    final visualKey = (
      env.theme,
      env.l10n?.activeLocale,
      env.textDirection,
      env.textScaler,
      env.iconScale,
      widget.compact,
      widget.renderMath,
      widget.foldCodeBlocks,
      widget.onSaveCode != null,
      _activeStreamId,
    );
    final mustReset =
        _pendingReset ||
        _hasSearch ||
        _visualKey != visualKey ||
        blocks.length < _builtBlockTypes.length;
    _pendingReset = false;

    if (mustReset) {
      _stackChildren.clear();
      _builtBlockTypes.clear();
      _blockChildCounts.clear();
      _visualKey = _hasSearch ? null : visualKey;
    } else {
      // Trim only from the first index whose block runtimeType changed.
      var match = 0;
      while (match < _builtBlockTypes.length &&
          match < blocks.length &&
          _builtBlockTypes[match] == blocks[match].runtimeType) {
        match++;
      }
      if (match < _builtBlockTypes.length) {
        var removeChildren = 0;
        for (var i = match; i < _blockChildCounts.length; i++) {
          removeChildren += _blockChildCounts[i];
          _codeControllers.remove(i)?.dispose();
          _tailBlockNotifiers.remove(i)?.dispose();
        }
        _stackChildren.removeRange(
          _stackChildren.length - removeChildren,
          _stackChildren.length,
        );
        _builtBlockTypes.removeRange(match, _builtBlockTypes.length);
        _blockChildCounts.removeRange(match, _blockChildCounts.length);
      }
    }

    // Update existing blocks in-place for any content delta.
    for (var i = 0; i < _builtBlockTypes.length; i++) {
      final block = blocks[i];
      if (block is CodeDisplayBlock) {
        final ctrl = _codeControllers[i];
        if (ctrl != null) _updateCodeController(ctrl, block, env);
      } else {
        final notifier = _tailBlockNotifiers[i];
        if (notifier != null) notifier.value = block;
      }
    }

    // Append newly arrived blocks.
    for (var i = _builtBlockTypes.length; i < blocks.length; i++) {
      final block = blocks[i];
      final blockKey = ValueKey<String>(
        'streaming_block:$i:${block.runtimeType}',
      );
      final w = _buildBlockWidget(
        innerContext,
        env,
        block,
        index: i,
        key: blockKey,
      );
      var added = 0;
      if (w != null) {
        if (_stackChildren.isNotEmpty) {
          _stackChildren.add(
            SizedBox(key: ValueKey<String>('gap:$i'), height: widget.gap),
          );
          added++;
        }
        _stackChildren.add(StreamingBlockSlot(key: blockKey, child: w));
        added++;
      }
      _builtBlockTypes.add(block.runtimeType);
      _blockChildCounts.add(added);
    }
  }

  int _committedChildCount() {
    final committedBlocks = _tracker.committedCount.clamp(
      0,
      _blockChildCounts.length,
    );
    var count = 0;
    for (var i = 0; i < committedBlocks; i++) {
      count += _blockChildCounts[i];
    }
    return count;
  }

  Widget _buildUnifiedStack(BuildContext innerContext, CodeSurfaceEnv env) {
    final innerReg = SelectionContainer.maybeOf(innerContext);
    if (innerReg != _innerRegistrar) {
      _innerRegistrar = innerReg;
      _cachedStack = null;
    }
    if (_cachedStack != null) return _cachedStack!;
    final stackEnv = _effectiveCodeEnv();
    MarkdownStreamingBody.debugStackBuildCount++;
    _syncStackChildren(innerContext, stackEnv);
    _cachedStack = _stackChildren.isEmpty
        ? const SizedBox.shrink()
        : StreamingBlockStack(
            committedChildCount: _committedChildCount(),
            textScaler: env.textScaler,
            children: List<Widget>.unmodifiable(_stackChildren),
          );
    return _cachedStack!;
  }

  @override
  Widget build(BuildContext context) {
    if (_tracker.isEmpty) return const SizedBox.shrink();
    final env = _effectiveCodeEnv();
    return RepaintBoundary(
      child: Directionality(
        textDirection: env.textDirection,
        child: LineSelection(
          key: ValueKey<String?>(env.l10n?.activeLocale),
          child: ValueListenableBuilder<int>(
            valueListenable: _stackRevision,
            builder: (innerContext, _, _) =>
                _buildUnifiedStack(innerContext, env),
          ),
        ),
      ),
    );
  }
}
