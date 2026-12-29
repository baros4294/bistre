part of 'markdown_streaming_body.dart';

/// Owns the incremental [StreamingBlockStack] child list, per-block
/// [CodeBlockController] and tail [ValueNotifier] lifetimes, visual-key
/// invalidation, and zero-allocation in-place patching for
/// [MarkdownStreamingBody].
final class _StreamingBlockStore {
  final List<Widget> _stackChildren = <Widget>[];
  final List<Type> _builtBlockTypes = <Type>[];
  final List<int> _blockChildCounts = <int>[];
  final Map<int, CodeBlockController> _codeControllers =
      <int, CodeBlockController>{};
  final Map<int, ValueNotifier<DisplayBlock>> _tailBlockNotifiers =
      <int, ValueNotifier<DisplayBlock>>{};

  bool _pendingReset = false;
  int _patchedCommittedCount = 0;
  Object? _visualKey;
  Widget? _cachedStack;

  Widget? get cachedStack => _cachedStack;
  bool get hasCachedStack => _cachedStack != null;

  void markReset() {
    _pendingReset = true;
    _disposeBlockControllers();
  }

  void invalidate({bool resetPatchedCount = false}) {
    if (resetPatchedCount) {
      _patchedCommittedCount = 0;
    }
    _cachedStack = null;
  }

  void updateCodeEnv(CodeSurfaceEnv env) {
    for (final ctrl in _codeControllers.values) {
      ctrl.updateEnv(env);
    }
    _cachedStack = null;
  }

  void dispose() {
    _disposeBlockControllers();
    _stackChildren.clear();
    _builtBlockTypes.clear();
    _blockChildCounts.clear();
    _cachedStack = null;
  }

  bool canPatchInPlace(
    List<DisplayBlock> blocks, {
    required int fromIndex,
    required bool hasSearch,
  }) {
    if (_pendingReset || hasSearch || _cachedStack == null) return false;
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

  void patchRange(
    List<DisplayBlock> blocks, {
    required int fromIndex,
    required CodeSurfaceEnv? env,
    required LiveTextRope? rope,
    required String markdown,
  }) {
    final start = fromIndex.clamp(0, blocks.length);
    for (var i = start; i < blocks.length; i++) {
      _patchBlockInPlace(
        i,
        blocks[i],
        env: env,
        rope: rope,
        markdown: markdown,
      );
    }
  }

  Widget rebuildStack(
    BuildContext innerContext, {
    required CodeSurfaceEnv env,
    required TextScaler textScaler,
    required List<DisplayBlock> blocks,
    required int committedCount,
    required Object? streamId,
    required LiveTextRope? rope,
    required String markdown,
    required bool hasSearch,
    required MarkdownStreamingBody config,
  }) {
    _syncStackChildren(
      innerContext,
      env: env,
      blocks: blocks,
      committedCount: committedCount,
      streamId: streamId,
      rope: rope,
      markdown: markdown,
      hasSearch: hasSearch,
      config: config,
    );
    return _cachedStack = _stackChildren.isEmpty
        ? const SizedBox.shrink()
        : StreamingBlockStack(
            committedChildCount: _committedChildCount(committedCount),
            textScaler: textScaler,
            children: List<Widget>.unmodifiable(_stackChildren),
          );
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

  void _patchBlockInPlace(
    int index,
    DisplayBlock block, {
    required CodeSurfaceEnv? env,
    required LiveTextRope? rope,
    required String markdown,
  }) {
    if (block is CodeDisplayBlock) {
      if (_codeControllers[index] case final ctrl?) {
        _updateCodeController(
          ctrl,
          block,
          env: env,
          activeRope: rope,
          activeMarkdown: markdown,
        );
      }
    } else if (_tailBlockNotifiers[index] case final notifier?) {
      notifier.value = block;
    }
  }

  void _updateCodeController(
    CodeBlockController ctrl,
    CodeDisplayBlock block, {
    required CodeSurfaceEnv? env,
    required LiveTextRope? activeRope,
    required String activeMarkdown,
  }) {
    final rope = block.isRopeBacked ? activeRope : null;
    ctrl.update(
      language: block.language,
      code: block.isRopeBacked ? '' : block.code,
      sourceRope: rope,
      sourceBuffer: block.isRopeBacked && rope == null ? activeMarkdown : null,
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
    MarkdownStreamingBody config,
  ) {
    final rendered = config.blockBuilder(
      ctx,
      env.theme,
      env.l10n,
      block,
      config.baseStyle,
      gap: config.gap,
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
    required int committedCount,
    required LiveTextRope? rope,
    required String markdown,
    required MarkdownStreamingBody config,
  }) {
    if (block is CodeDisplayBlock) {
      final ctrl = _codeControllers.putIfAbsent(
        index,
        () => CodeBlockController(language: block.language, env: env),
      );
      _updateCodeController(
        ctrl,
        block,
        env: env,
        activeRope: rope,
        activeMarkdown: markdown,
      );
      return RepaintBoundary(
        key: key,
        child: CodeBlockSurface(
          controller: ctrl,
          sharedEnv: env,
          language: block.language,
          onCopyCode: config.onCopyCode,
          onSave: config.onSaveCode,
          startFolded: config.foldCodeBlocks,
          isOpen: block.isOpen,
        ),
      );
    }

    if (index < committedCount) {
      _tailBlockNotifiers.remove(index)?.dispose();
      return RepaintBoundary(
        key: key,
        child: _renderNonCodeBlock(innerContext, env, block, config),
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
            _renderNonCodeBlock(ctx, env, liveBlock, config),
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

  void _syncStackChildren(
    BuildContext innerContext, {
    required CodeSurfaceEnv env,
    required List<DisplayBlock> blocks,
    required int committedCount,
    required Object? streamId,
    required LiveTextRope? rope,
    required String markdown,
    required bool hasSearch,
    required MarkdownStreamingBody config,
  }) {
    final visualKey = (
      env.theme,
      env.l10n?.activeLocale,
      env.textDirection,
      env.textScaler,
      env.iconScale,
      config.compact,
      config.renderMath,
      config.foldCodeBlocks,
      config.onSaveCode != null,
      streamId,
    );
    final mustReset =
        _pendingReset ||
        hasSearch ||
        _visualKey != visualKey ||
        blocks.length < _builtBlockTypes.length;
    _pendingReset = false;
    if (mustReset) {
      _stackChildren.clear();
      _builtBlockTypes.clear();
      _blockChildCounts.clear();
      _patchedCommittedCount = 0;
      _visualKey = hasSearch ? null : visualKey;
    } else {
      _trimMismatchedSuffix(blocks);
    }
    final patchStart = math.min(
      _patchedCommittedCount,
      _builtBlockTypes.length,
    );
    for (var i = patchStart; i < _builtBlockTypes.length; i++) {
      _patchBlockInPlace(
        i,
        blocks[i],
        env: env,
        rope: rope,
        markdown: markdown,
      );
    }
    for (var i = _builtBlockTypes.length; i < blocks.length; i++) {
      final block = blocks[i];
      final blockKey = ValueKey<String>(
        'streaming_block:$i:${block.runtimeType}',
      );
      var added = 1;
      if (_stackChildren.isNotEmpty) {
        _stackChildren.add(
          SizedBox(key: ValueKey<String>('gap:$i'), height: config.gap),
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
            committedCount: committedCount,
            rope: rope,
            markdown: markdown,
            config: config,
          ),
        ),
      );
      _builtBlockTypes.add(block.runtimeType);
      _blockChildCounts.add(added);
    }
    _patchedCommittedCount = committedCount.clamp(0, _builtBlockTypes.length);
  }

  int _committedChildCount(int committedCount) {
    final committed = committedCount.clamp(0, _blockChildCounts.length);
    var count = 0;
    for (var i = 0; i < committed; i++) {
      count += _blockChildCounts[i];
    }
    return count;
  }
}
