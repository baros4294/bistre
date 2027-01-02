import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart';

import '../../platform/host_memory.dart'
    show BoundedByteLruCache, IdleMemoryManager;
import '../theme/lazy_font_gate.dart' show CodeHighlightGate;
import 'vector_path_decoder.dart';

/// Optional inherited tint override for monochrome `EngravedIcon`s (e.g. disabled buttons)
/// so icons adopt muted ink directly without `ColorFiltered` `saveLayer` overhead.
class BistreIconTintScope extends InheritedWidget {
  const BistreIconTintScope({
    super.key,
    required this.color,
    required super.child,
  });

  final Color color;

  static Color? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BistreIconTintScope>()?.color;

  @override
  bool updateShouldNotify(BistreIconTintScope oldWidget) =>
      color != oldWidget.color;
}

/// Releases cached vector assets (called on idle / OS memory pressure).
void clearEngravedVectorPictureCache() {
  _EngravedIconState.clearAssetCache();
}

/// 9. `EngravedIcon`: Direct single-pass vector path renderer for pre-compiled
/// `.vec` (`vector_graphics_codec`) icons. Decodes monochrome and solid-fill icons
/// into immutable `ui.Path` command lists for direct `canvas.drawPath` tinting with
/// zero `saveLayer` passes, and renders complex gradient/clip marks via cached
/// untinted `ui.Picture`.
class EngravedIcon extends StatefulWidget {
  const EngravedIcon({
    super.key,
    required this.assetPath,
    required this.semanticsLabel,
    this.size = 28,
    this.color,
  });

  final String assetPath, semanticsLabel;
  final double size;
  final Color? color;

  /// Releases cached vector assets (called on idle or OS memory pressure).
  static void clearPictureCache() => clearEngravedVectorPictureCache();

  /// Waits for any currently in-flight `.vec` asset decodes to complete.
  static Future<void> waitForPendingLoads() =>
      _EngravedIconState.waitForPendingLoads();

  /// Decodes direct-path `.vec` icon assets in small idle chunks so first-click
  /// popovers, command palettes, and Settings open with zero decode storms.
  static void schedulePrewarm(Iterable<String> assetPaths) =>
      _EngravedIconState.schedulePrewarm(assetPaths);

  /// Returns whether [assetPath] is currently cached in memory.
  @visibleForTesting
  static bool debugIsCached(String assetPath) =>
      _EngravedIconState._assetCache.peek(assetPath) != null;

  /// Returns whether [assetPath] decoded to direct single-pass `ui.Path` geometry.
  @visibleForTesting
  static bool debugIsPathCached(String assetPath) =>
      _EngravedIconState._assetCache.peek(assetPath) is _VectorPathAsset;

  @override
  State<EngravedIcon> createState() => _EngravedIconState();
}

sealed class _CachedVectorAsset {
  const _CachedVectorAsset();

  Size get viewBox;
  int get estimatedBytes;
  void dispose();
}

final class _VectorPathAsset extends _CachedVectorAsset {
  const _VectorPathAsset(this.decoded);

  final DecodedVectorPaths decoded;

  @override
  Size get viewBox => decoded.viewBox;

  @override
  int get estimatedBytes => decoded.estimatedBytes;

  @override
  void dispose() {}
}

final class _VectorPictureAsset extends _CachedVectorAsset {
  const _VectorPictureAsset(this.pictureInfo);

  final PictureInfo pictureInfo;

  @override
  Size get viewBox => pictureInfo.size;

  @override
  int get estimatedBytes => 4 * 1024;

  @override
  void dispose() {
    _EngravedIconState._runWhenIdle(pictureInfo.picture.dispose);
  }
}

class _EngravedIconState extends State<EngravedIcon> {
  static const int _kMaxAssetEntries = 72;
  static const int _kMaxAssetBytes = _kMaxAssetEntries * 4 * 1024;

  static final BoundedByteLruCache<String, _CachedVectorAsset> _assetCache =
      _createAssetCache();
  static final Map<String, int> _mountedPathCounts = <String, int>{};
  static final Map<String, Future<_CachedVectorAsset?>> _inFlight =
      <String, Future<_CachedVectorAsset?>>{};
  static final Set<String> _prewarmedPaths = <String>{};
  static bool _prewarmScheduled = false;
  static Future<void>? _prewarmFuture;
  static int _assetGeneration = 0;

  static BoundedByteLruCache<String, _CachedVectorAsset> _createAssetCache() {
    final cache = BoundedByteLruCache<String, _CachedVectorAsset>(
      name: 'engraved_vector_pictures',
      maxEntries: _kMaxAssetEntries,
      maxBytes: _kMaxAssetBytes,
      evictOnIdle: false,
      onEvict: _disposeAsset,
    );
    IdleMemoryManager.instance.registerCacheClearHook(_evictUnmountedAssets);
    return cache;
  }

  static void _retainMountedPath(String path) {
    _mountedPathCounts[path] = (_mountedPathCounts[path] ?? 0) + 1;
  }

  static void _releaseMountedPath(String path) {
    final next = (_mountedPathCounts[path] ?? 0) - 1;
    if (next <= 0) {
      _mountedPathCounts.remove(path);
    } else {
      _mountedPathCounts[path] = next;
    }
  }

  static void _evictUnmountedAssets() {
    _assetCache.removeWhere(
      (path) =>
          (_mountedPathCounts[path] ?? 0) <= 0 &&
          !_prewarmedPaths.contains(path),
    );
  }

  static void _runWhenIdle(VoidCallback action) {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      action();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => action());
    }
  }

  static void _disposeAsset(_CachedVectorAsset asset) => asset.dispose();

  static void clearAssetCache() {
    _assetGeneration++;
    _prewarmedPaths.clear();
    _prewarmScheduled = false;
    _prewarmFuture = null;
    _assetCache.clear();
  }

  static void schedulePrewarm(Iterable<String> assetPaths) {
    if (_prewarmScheduled) return;
    final queue = <String>[];
    for (final path in assetPaths) {
      final existing = _assetCache.peek(path);
      if (existing is _VectorPathAsset) {
        _prewarmedPaths.add(path);
      } else if (existing == null) {
        queue.add(path);
      }
    }
    _prewarmScheduled = true;
    if (queue.isEmpty) return;
    late final Future<void> task;
    task = _drainPrewarmQueue(queue, _assetGeneration).whenComplete(() {
      if (identical(_prewarmFuture, task)) _prewarmFuture = null;
    });
    _prewarmFuture = task;
    unawaited(task);
  }

  static Future<void> _drainPrewarmQueue(List<String> queue, int gen) async {
    for (var i = 0; i < queue.length; i += 6) {
      if (gen != _assetGeneration) return;
      final end = i + 6 < queue.length ? i + 6 : queue.length;
      await Future.wait<void>(<Future<void>>[
        for (var j = i; j < end; j++)
          _loadAsset(queue[j]).then((loaded) {
            if (gen == _assetGeneration && loaded is _VectorPathAsset) {
              _prewarmedPaths.add(queue[j]);
            }
          }),
      ]);
      if (gen != _assetGeneration || end >= queue.length) return;
      if (SchedulerBinding.instance.hasScheduledFrame) {
        await SchedulerBinding.instance.endOfFrame;
      } else {
        await Future<void>.microtask(() {});
      }
    }
  }

  static void _putAsset(String path, _CachedVectorAsset loaded) {
    _assetCache.put(path, loaded, bytes: loaded.estimatedBytes);
  }

  static Future<void> waitForPendingLoads() async {
    final prewarm = _prewarmFuture;
    if (prewarm != null) await prewarm;
    for (var pass = 0; pass < 4 && _inFlight.isNotEmpty; pass++) {
      await Future.wait<_CachedVectorAsset?>(
        _inFlight.values.toList(growable: false),
      );
    }
  }

  static Future<_CachedVectorAsset?> _loadAsset(
    String path, [
    BuildContext? context,
  ]) {
    final cached = _assetCache.get(path);
    if (cached != null) return SynchronousFuture<_CachedVectorAsset?>(cached);
    final pending = _inFlight[path];
    if (pending != null) return pending;
    final bundle = context != null
        ? DefaultAssetBundle.of(context)
        : rootBundle;
    final future = () async {
      try {
        final bytes = await bundle.load(path);
        final decoded = tryDecodeDirectVectorPaths(bytes);
        if (decoded != null) {
          final loaded = _VectorPathAsset(decoded);
          _putAsset(path, loaded);
          return loaded;
        }
        final pictureInfo = await vg.loadPicture(
          _InMemoryBytesLoader(path, bytes),
          null,
        );
        final loaded = _VectorPictureAsset(pictureInfo);
        _putAsset(path, loaded);
        return loaded;
      } on Object catch (err) {
        debugPrint('[bistre] vector icon load failed ($path): $err');
        return null;
      }
    }();
    _inFlight[path] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_inFlight[path], future)) {
          final _ = _inFlight.remove(path);
        }
      }),
    );
    return future;
  }

  _CachedVectorAsset? _asset;
  String? _assetPath, _loadedPath, _retainedPath;
  int _assetGen = -1;
  bool _waitingBootGate = false;

  void _attachBootGate() {
    if (_waitingBootGate) return;
    _waitingBootGate = true;
    CodeHighlightGate.ready.addListener(_onBootGateReady);
  }

  void _detachBootGate() {
    if (!_waitingBootGate) return;
    _waitingBootGate = false;
    CodeHighlightGate.ready.removeListener(_onBootGateReady);
  }

  void _onBootGateReady() {
    if (!CodeHighlightGate.isReady) return;
    _detachBootGate();
    if (mounted) _syncAsset();
  }

  @override
  void initState() {
    super.initState();
    _retainedPath = widget.assetPath;
    _retainMountedPath(widget.assetPath);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAsset();
  }

  @override
  void didUpdateWidget(EngravedIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_retainedPath != widget.assetPath) {
      final prev = _retainedPath;
      if (prev != null) _releaseMountedPath(prev);
      _retainedPath = widget.assetPath;
      _retainMountedPath(widget.assetPath);
    }
    if (oldWidget.assetPath != widget.assetPath ||
        _assetGen != _assetGeneration) {
      _syncAsset();
    }
  }

  @override
  void dispose() {
    _detachBootGate();
    final retained = _retainedPath;
    if (retained != null) {
      _releaseMountedPath(retained);
      _retainedPath = null;
    }
    super.dispose();
  }

  void _syncAsset() {
    final path = widget.assetPath;
    if (_loadedPath == path &&
        _assetPath == path &&
        _asset != null &&
        _assetGen == _assetGeneration &&
        identical(_assetCache.peek(path), _asset)) {
      return;
    }
    _loadedPath = path;
    final cached = _assetCache.get(path);
    if (cached != null) {
      _detachBootGate();
      _asset = cached;
      _assetPath = path;
      _assetGen = _assetGeneration;
      return;
    }
    _asset = null;
    _assetPath = null;
    _assetGen = -1;
    if (!CodeHighlightGate.isReady) {
      _attachBootGate();
      return;
    }
    unawaited(_loadIconAsset(path));
  }

  Future<void> _loadIconAsset(String path) async {
    final loaded = await _loadAsset(path, context);
    if (loaded == null || !mounted || widget.assetPath != path) return;
    if (!identical(_assetCache.peek(path), loaded)) return;
    setState(() {
      _asset = loaded;
      _assetPath = path;
      _assetGen = _assetGeneration;
    });
  }

  @override
  Widget build(BuildContext context) {
    final asset = _assetCache.peek(widget.assetPath);
    if (asset == null) {
      if (!CodeHighlightGate.isReady) {
        _attachBootGate();
      } else if (!_inFlight.containsKey(widget.assetPath)) {
        unawaited(_loadIconAsset(widget.assetPath));
      }
      final placeholder = SizedBox.square(dimension: widget.size);
      if (widget.semanticsLabel.isEmpty) {
        return ExcludeSemantics(child: placeholder);
      }
      return Semantics(
        image: true,
        label: widget.semanticsLabel,
        child: placeholder,
      );
    }
    final dpr = View.maybeOf(context)?.devicePixelRatio ?? 1.0;
    final effectiveColor = BistreIconTintScope.maybeOf(context) ?? widget.color;
    final Widget vector = SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _VectorAssetPainter(
          assetPath: widget.assetPath,
          asset: asset,
          assetGeneration: _assetGeneration,
          devicePixelRatio: dpr,
          color: effectiveColor,
        ),
      ),
    );
    if (widget.semanticsLabel.isEmpty) return ExcludeSemantics(child: vector);
    return Semantics(image: true, label: widget.semanticsLabel, child: vector);
  }
}

final Paint _vectorPathPaint = Paint()..isAntiAlias = true;

Color _applyTintColor(Color tint, Color original) =>
    original.a >= 1.0 ? tint : tint.withValues(alpha: tint.a * original.a);

void _paintVectorAsset(
  Canvas canvas,
  Size size, {
  required String assetPath,
  required _CachedVectorAsset asset,
  required int assetGeneration,
  required double devicePixelRatio,
  Color? color,
}) {
  if (assetGeneration != _EngravedIconState._assetGeneration ||
      !identical(_EngravedIconState._assetCache.peek(assetPath), asset)) {
    return;
  }
  final srcSize = asset.viewBox;
  if (!size.isFinite ||
      size.isEmpty ||
      srcSize.width <= 0 ||
      srcSize.height <= 0) {
    return;
  }

  final fitted = applyBoxFit(BoxFit.contain, srcSize, size);
  final dst = fitted.destination;
  final dx = (size.width - dst.width) / 2.0;
  final dy = (size.height - dst.height) / 2.0;
  final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
  final snappedDx = (dx * dpr).roundToDouble() / dpr;
  final snappedDy = (dy * dpr).roundToDouble() / dpr;
  final sx = dst.width / srcSize.width;
  final sy = dst.height / srcSize.height;

  canvas
    ..save()
    ..translate(snappedDx, snappedDy)
    ..scale(sx, sy);
  switch (asset) {
    case _VectorPathAsset(:final decoded):
      for (final cmd in decoded.commands) {
        _vectorPathPaint
          ..style = cmd.style
          ..blendMode = cmd.blendMode
          ..color = color != null
              ? _applyTintColor(color, cmd.color)
              : cmd.color;
        if (cmd.style == PaintingStyle.stroke) {
          _vectorPathPaint
            ..strokeWidth = cmd.strokeWidth
            ..strokeCap = cmd.strokeCap
            ..strokeJoin = cmd.strokeJoin
            ..strokeMiterLimit = cmd.strokeMiterLimit;
        }
        canvas.drawPath(cmd.path, _vectorPathPaint);
      }
    case _VectorPictureAsset(:final pictureInfo):
      canvas.drawPicture(pictureInfo.picture);
  }
  canvas.restore();
}

class _VectorAssetPainter extends CustomPainter {
  const _VectorAssetPainter({
    required this.assetPath,
    required this.asset,
    required this.assetGeneration,
    required this.devicePixelRatio,
    this.color,
  });

  final String assetPath;
  final _CachedVectorAsset asset;
  final int assetGeneration;
  final double devicePixelRatio;
  final Color? color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    _paintVectorAsset(
      canvas,
      size,
      assetPath: assetPath,
      asset: asset,
      assetGeneration: assetGeneration,
      devicePixelRatio: devicePixelRatio,
      color: color,
    );
  }

  @override
  bool shouldRepaint(_VectorAssetPainter oldDelegate) =>
      !identical(oldDelegate.asset, asset) ||
      oldDelegate.color != color ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}

class _InMemoryBytesLoader extends BytesLoader {
  const _InMemoryBytesLoader(this.assetPath, this.bytes);

  final String assetPath;
  final ByteData bytes;

  @override
  Future<ByteData> loadBytes(BuildContext? context) =>
      SynchronousFuture<ByteData>(bytes);

  @override
  String toString() => '_InMemoryBytesLoader($assetPath)';
}
