import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart' show SelectionRegistrar;
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/layout/search_highlight_spans.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/live_turn_notifier.dart' show LiveTurn;
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_block_controller.dart';
import 'code_block_surface.dart';
import 'streaming_block_stack.dart';
import 'streaming_markdown_tracker.dart';

export 'streaming_block_stack.dart'
    show RenderStreamingBlockStack, StreamingBlockStack;

part 'markdown_streaming_block_store.dart';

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
  final _StreamingBlockStore _blockStore = _StreamingBlockStore();
  final ValueNotifier<int> _stackRevision = ValueNotifier<int>(0);

  CodeSurfaceEnv? _surfaceEnv, _cachedCodeEnv, _cachedCodeEnvBase;
  SelectionRegistrar? _innerRegistrar, _cachedCodeEnvRegistrar;
  TextDirection? _cachedCodeEnvDir;
  bool _hasSearch = false;
  Object? _activeStreamId;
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
      _blockStore.updateCodeEnv(_effectiveCodeEnv());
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
    _blockStore.dispose();
    _tracker.dispose();
    super.dispose();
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
      _blockStore.markReset();
    }
    if (!notify) return;
    if (didReset ||
        wasEmpty != _tracker.isEmpty ||
        prevDir != _tracker.contentDir) {
      if (mounted) setState(() {});
      return;
    }
    if (!_tracker.lastSyncChanged && _blockStore.hasCachedStack) return;
    final blocks = _tracker.blocks;
    final patchFrom = math.min(prevCommitted, _tracker.firstMutatedIndex);
    if (_blockStore.canPatchInPlace(
      blocks,
      fromIndex: patchFrom,
      hasSearch: _hasSearch,
    )) {
      final env = _surfaceEnv != null ? _effectiveCodeEnv() : null;
      _blockStore.patchRange(
        blocks,
        fromIndex: _tracker.firstMutatedIndex,
        env: env,
        rope: _activeRope,
        markdown: _activeMarkdown,
      );
      if (_tracker.committedCount == prevCommitted) return;
    }
    _blockStore.invalidate();
    _stackRevision.value++;
  }

  Widget _buildUnifiedStack(BuildContext innerContext, CodeSurfaceEnv env) {
    final innerReg = SelectionContainer.maybeOf(innerContext);
    if (innerReg != _innerRegistrar) {
      _innerRegistrar = innerReg;
      _blockStore.invalidate(resetPatchedCount: true);
    }
    final cached = _blockStore.cachedStack;
    if (cached != null) return cached;
    MarkdownStreamingBody.debugStackBuildCount++;
    return _blockStore.rebuildStack(
      innerContext,
      env: _effectiveCodeEnv(),
      textScaler: env.textScaler,
      blocks: _tracker.blocks,
      committedCount: _tracker.committedCount,
      streamId: _activeStreamId,
      rope: _activeRope,
      markdown: _activeMarkdown,
      hasSearch: _hasSearch,
      config: widget,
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
