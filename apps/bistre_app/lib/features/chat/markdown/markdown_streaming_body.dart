import 'dart:math' as math;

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
  final bool compact, renderMath, foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final void Function(String code, String language)? onSaveCode;
  final MarkdownBlockBuilder blockBuilder;
  @visibleForTesting
  static int debugStackBuildCount = 0;
  @visibleForTesting
  static int debugEnvLookupCount = 0;
  @visibleForTesting
  static void debugResetCounters() =>
      debugStackBuildCount = debugEnvLookupCount = 0;

  @override
  State<MarkdownStreamingBody> createState() => _MarkdownStreamingBodyState();
}

class _MarkdownStreamingBodyState extends State<MarkdownStreamingBody> {
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _stackChildren = <Widget>[];
  final List<Type> _builtBlockTypes = <Type>[];
  final List<int> _blockChildCounts = <int>[];
  final Map<int, CodeBlockController> _codeControllers = {};
  final Map<int, ValueNotifier<DisplayBlock>> _tailBlockNotifiers = {};
  final ValueNotifier<int> _stackRevision = ValueNotifier<int>(0);

  CodeSurfaceEnv? _surfaceEnv, _cachedCodeEnv, _cachedCodeEnvBase;
  SelectionRegistrar? _innerRegistrar, _cachedCodeEnvRegistrar;
  TextDirection? _cachedCodeEnvDir;
  bool _hasSearch = false, _pendingReset = false;
  int _patchedCommittedCount = 0;
  Object? _visualKey, _activeStreamId;
  Widget? _cachedStack;
  LiveTextRope? _activeRope;
  String _activeMarkdown = '';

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
    for (final notifier in _tailBlockNotifiers.values) {
      notifier.dispose();
    }
    _codeControllers.clear();
    _tailBlockNotifiers.clear();
  }

  CodeSurfaceEnv _effectiveCodeEnv() {
    final env = _surfaceEnv!;
    final dir = _tracker.contentDir;
    final reg = _innerRegistrar;
    if (_cachedCodeEnv != null &&
        identical(_cachedCodeEnvBase, env) &&
        _cachedCodeEnvDir == dir &&
        identical(_cachedCodeEnvRegistrar, reg)) {
      return _cachedCodeEnv!;
    }
    final withDir = env.withTextDirection(dir ?? env.textDirection);
    _cachedCodeEnvBase = env;
    _cachedCodeEnvDir = dir;
    _cachedCodeEnvRegistrar = reg;
    return _cachedCodeEnv = reg != null
        ? withDir.withSelectionRegistrar(reg)
        : withDir;
  }

  void _onLiveTurnTick() => _syncSourceFromPropsOrListenable(notify: true);

  void _syncSourceFromPropsOrListenable({required bool notify}) {
    final turn = widget.liveTurnListenable?.value;
    _activeRope = turn != null ? turn.textRope : widget.streamRope;
    _activeMarkdown = turn != null
        ? (turn.textRope == null ? turn.text : '')
        : widget.markdown;
    _activeStreamId = turn != null ? turn.nodeId : widget.streamId;
    final wasEmpty = _tracker.isEmpty;
    final prevDir = _tracker.contentDir;
    final prevCommitted = _tracker.committedCount;
    final didReset = _tracker.sync(
      streamId: _activeStreamId,
      rope: _activeRope,
      markdown: _activeMarkdown,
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
    if (!_tracker.lastSyncChanged && _cachedStack != null) return;
    final blocks = _tracker.blocks;
    final patchFrom = math.min(prevCommitted, _tracker.firstMutatedIndex);
    if (_canPatchInPlace(blocks, patchFrom)) {
      final env = _surfaceEnv != null ? _effectiveCodeEnv() : null;
      final start = _tracker.firstMutatedIndex.clamp(0, blocks.length);
      for (var i = start; i < blocks.length; i++) {
        _patchBlockInPlace(i, blocks[i], env);
      }
      if (_tracker.committedCount == prevCommitted) return;
    }
    _cachedStack = null;
    _stackRevision.value++;
  }

  void _patchBlockInPlace(int index, DisplayBlock block, CodeSurfaceEnv? env) {
    if (block is CodeDisplayBlock) {
      if (_codeControllers[index] case final ctrl?) {
        _updateCodeController(ctrl, block, env);
      }
    } else if (_tailBlockNotifiers[index] case final notifier?) {
      notifier.value = block;
    }
  }

  bool _canPatchInPlace(List<DisplayBlock> blocks, int fromIndex) {
    if (_pendingReset || _hasSearch || _cachedStack == null) return false;
    if (blocks.length != _builtBlockTypes.length) return false;
    for (var i = fromIndex.clamp(0, blocks.length); i < blocks.length; i++) {
      final block = blocks[i];
      if (block.runtimeType != _builtBlockTypes[i]) return false;
      final ok = block is CodeDisplayBlock
          ? _codeControllers.containsKey(i)
          : _tailBlockNotifiers.containsKey(i);
      if (!ok) return false;
    }
    return true;
  }

  void _updateCodeController(
    CodeBlockController ctrl,
    CodeDisplayBlock block,
    CodeSurfaceEnv? env,
  ) {
    final rope = block.isRopeBacked ? _activeRope : null;
    ctrl.update(
      language: block.language,
      code: block.isRopeBacked ? '' : block.code,
      sourceRope: rope,
      sourceBuffer: block.isRopeBacked && rope == null ? _activeMarkdown : null,
      codeStart: block.isRopeBacked ? block.codeStartUtf16 : 0,
      codeEnd: block.isRopeBacked ? block.codeEndUtf16 : block.code.length,
      isOpen: block.isOpen,
      env: env,
    );
  }

  Widget _renderNonCodeBlock(
    BuildContext ctx,
    CodeSurfaceEnv env,
    DisplayBlock block,
  ) {
    final rendered = widget.blockBuilder(
      ctx,
      env.theme,
      env.l10n,
      block,
      widget.baseStyle,
      gap: widget.gap,
    );
    return rendered == null
        ? const SizedBox.shrink()
        : Semantics(container: true, child: rendered);
  }

  Widget _buildBlockWidget(
    BuildContext innerContext,
    CodeSurfaceEnv env,
    DisplayBlock block, {
    required int index,
    required Key key,
  }) {
    if (block is CodeDisplayBlock) {
      final ctrl = _codeControllers.putIfAbsent(
        index,
        () => CodeBlockController(language: block.language, env: env),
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

    if (index < _tracker.committedCount) {
      _tailBlockNotifiers.remove(index)?.dispose();
      return RepaintBoundary(
        key: key,
        child: _renderNonCodeBlock(innerContext, env, block),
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
        builder: (ctx, liveBlock, _) =>
            _renderNonCodeBlock(ctx, env, liveBlock),
      ),
    );
  }

  void _trimMismatchedSuffix(List<DisplayBlock> blocks) {
    var match = 0;
    while (match < _builtBlockTypes.length &&
        match < blocks.length &&
        _builtBlockTypes[match] == blocks[match].runtimeType) {
      match++;
    }
    if (match >= _builtBlockTypes.length) return;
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
    if (_patchedCommittedCount > match) _patchedCommittedCount = match;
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
      _patchedCommittedCount = 0;
      _visualKey = _hasSearch ? null : visualKey;
    } else {
      _trimMismatchedSuffix(blocks);
    }
    final patchStart = math.min(
      _patchedCommittedCount,
      _builtBlockTypes.length,
    );
    for (var i = patchStart; i < _builtBlockTypes.length; i++) {
      _patchBlockInPlace(i, blocks[i], env);
    }
    for (var i = _builtBlockTypes.length; i < blocks.length; i++) {
      final block = blocks[i];
      final blockKey = ValueKey<String>(
        'streaming_block:$i:${block.runtimeType}',
      );
      var added = 1;
      if (_stackChildren.isNotEmpty) {
        _stackChildren.add(
          SizedBox(key: ValueKey<String>('gap:$i'), height: widget.gap),
        );
        added++;
      }
      _stackChildren.add(
        StreamingBlockSlot(
          key: blockKey,
          child: _buildBlockWidget(
            innerContext,
            env,
            block,
            index: i,
            key: blockKey,
          ),
        ),
      );
      _builtBlockTypes.add(block.runtimeType);
      _blockChildCounts.add(added);
    }
    _patchedCommittedCount = _tracker.committedCount.clamp(
      0,
      _builtBlockTypes.length,
    );
  }

  int _committedChildCount() {
    final committed = _tracker.committedCount.clamp(
      0,
      _blockChildCounts.length,
    );
    var count = 0;
    for (var i = 0; i < committed; i++) {
      count += _blockChildCounts[i];
    }
    return count;
  }

  Widget _buildUnifiedStack(BuildContext innerContext, CodeSurfaceEnv env) {
    final innerReg = SelectionContainer.maybeOf(innerContext);
    if (innerReg != _innerRegistrar) {
      _innerRegistrar = innerReg;
      _patchedCommittedCount = 0;
      _cachedStack = null;
    }
    if (_cachedStack != null) return _cachedStack!;
    MarkdownStreamingBody.debugStackBuildCount++;
    _syncStackChildren(innerContext, _effectiveCodeEnv());
    return _cachedStack = _stackChildren.isEmpty
        ? const SizedBox.shrink()
        : StreamingBlockStack(
            committedChildCount: _committedChildCount(),
            textScaler: env.textScaler,
            children: List<Widget>.unmodifiable(_stackChildren),
          );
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
            builder: (ctx, _, _) => _buildUnifiedStack(ctx, env),
          ),
        ),
      ),
    );
  }
}
