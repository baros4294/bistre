import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart';

import '../../platform/host_memory.dart'
    show BoundedByteLruCache, IdleMemoryManager;
import '../theme/lazy_font_gate.dart' show CodeHighlightGate;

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

/// Releases cached vector pictures (called on idle / OS memory pressure).
void clearEngravedVectorPictureCache() {
  _EngravedIconState.clearPictureCache();
}

/// 10. `EngravedIcon`: Resolution-independent GPU `ui.Picture` renderer for pre-compiled
/// `.vec` (`vector_graphics`) icons. Draws crisp mathematical vector paths directly at
/// native display DPR (avoiding `VectorGraphic`'s default low-res raster cache & bilinear blur)
/// while supporting both monochrome ink tinting and full-color AI lab marks.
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

  /// Releases cached vector pictures (called on idle or OS memory pressure).
  static void clearPictureCache() => clearEngravedVectorPictureCache();

  /// Returns a previously loaded `.vec` [PictureInfo] synchronously if cached.
  static PictureInfo? cachedPicture(String assetPath) =>
      _EngravedIconState._pictureCache.peek(assetPath);

  /// Loads and caches a `.vec` [PictureInfo] for direct `RenderBox` canvas painting.
  static Future<PictureInfo?> loadPicture(
    String assetPath, [
    BuildContext? context,
  ]) => _EngravedIconState.loadPicture(assetPath, context);

  /// Waits for any currently in-flight `.vec` asset decodes to complete.
  static Future<void> waitForPendingLoads() =>
      _EngravedIconState.waitForPendingLoads();

  /// Paints a loaded `.vec` [PictureInfo] directly into [rect].
  static void paintPicture(
    Canvas canvas,
    Rect rect, {
    required String assetPath,
    required PictureInfo pictureInfo,
    required double devicePixelRatio,
    Color? color,
    bool flipX = false,
  }) {
    if (!rect.isFinite || rect.isEmpty) return;
    canvas.save();
    if (flipX) {
      canvas
        ..translate(rect.right, rect.top)
        ..scale(-1.0, 1.0);
    } else {
      canvas.translate(rect.left, rect.top);
    }
    _paintVectorPicture(
      canvas,
      rect.size,
      assetPath: assetPath,
      pictureInfo: pictureInfo,
      pictureGeneration: _EngravedIconState._pictureGeneration,
      devicePixelRatio: devicePixelRatio,
      color: color,
    );
    canvas.restore();
  }

  @visibleForTesting
  static int get pictureCacheLengthForTest =>
      _EngravedIconState.pictureCacheLength;

  @override
  State<EngravedIcon> createState() => _EngravedIconState();
}

class _EngravedIconState extends State<EngravedIcon> {
  static const int _kMaxPictureEntries = 64;
  static const int _kEstimatedPictureBytes = 4 * 1024;
  static const int _kMaxPictureBytes =
      _kMaxPictureEntries * _kEstimatedPictureBytes;

  static final BoundedByteLruCache<String, PictureInfo> _pictureCache =
      _createPictureCache();
  static final Map<String, int> _mountedPathCounts = <String, int>{};
  static final Map<String, Future<PictureInfo?>> _inFlight =
      <String, Future<PictureInfo?>>{};
  static int _pictureGeneration = 0;

  static BoundedByteLruCache<String, PictureInfo> _createPictureCache() {
    final cache = BoundedByteLruCache<String, PictureInfo>(
      name: 'engraved_vector_pictures',
      maxEntries: _kMaxPictureEntries,
      maxBytes: _kMaxPictureBytes,
      evictOnIdle: false,
      onEvict: _disposePictureWhenIdle,
    );
    IdleMemoryManager.instance.registerCacheClearHook(_evictUnmountedPictures);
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

  /// Disposes cached `PictureInfo` entries whose mounted widget count is zero
  /// while retaining mounted foreground icons.
  static void _evictUnmountedPictures() {
    _pictureCache.removeWhere((path) => (_mountedPathCounts[path] ?? 0) <= 0);
  }

  static int get pictureCacheLength => _pictureCache.length;

  static void _runWhenIdle(VoidCallback action) {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      action();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => action());
    }
  }

  static void _disposePictureWhenIdle(PictureInfo info) {
    _runWhenIdle(info.picture.dispose);
  }

  /// Disposes every cached `PictureInfo`, deferring via `addPostFrameCallback`
  /// when called during an active paint frame so live painters never draw a
  /// disposed `ui.Picture`.
  static void clearPictureCache() {
    _pictureGeneration++;
    _pictureCache.clear();
  }

  static void _putPicture(String path, PictureInfo loaded) {
    _pictureCache.put(path, loaded, bytes: _kEstimatedPictureBytes);
  }

  static Future<void> waitForPendingLoads() async {
    for (var pass = 0; pass < 4 && _inFlight.isNotEmpty; pass++) {
      await Future.wait<PictureInfo?>(_inFlight.values.toList(growable: false));
    }
  }

  static Future<PictureInfo?> loadPicture(
    String path, [
    BuildContext? context,
  ]) async {
    final cached = _pictureCache.get(path);
    if (cached != null) return cached;
    return _inFlight.putIfAbsent(path, () async {
      try {
        final loaded = await vg.loadPicture(AssetBytesLoader(path), context);
        _putPicture(path, loaded);
        return loaded;
      } on Object catch (err) {
        debugPrint('[bistre] vector icon load failed ($path): $err');
        return null;
      } finally {
        final _ = _inFlight.remove(path);
      }
    });
  }

  PictureInfo? _pictureInfo;
  String? _picturePath, _loadedPath, _retainedPath;
  int _pictureGen = -1;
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
    if (mounted) _syncPicture();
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
    _syncPicture();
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
        _pictureGen != _pictureGeneration) {
      _syncPicture();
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

  void _syncPicture() {
    final path = widget.assetPath;
    if (_loadedPath == path &&
        _picturePath == path &&
        _pictureInfo != null &&
        _pictureGen == _pictureGeneration &&
        identical(_pictureCache.peek(path), _pictureInfo)) {
      return;
    }
    _loadedPath = path;
    final cached = _pictureCache.get(path);
    if (cached != null) {
      _detachBootGate();
      _pictureInfo = cached;
      _picturePath = path;
      _pictureGen = _pictureGeneration;
      return;
    }
    // Clear stale picture before async load so prior assetPath never poisons raster cache.
    _pictureInfo = null;
    _picturePath = null;
    _pictureGen = -1;
    if (!CodeHighlightGate.isReady) {
      _attachBootGate();
      return;
    }
    unawaited(_loadAndApply(path));
  }

  Future<void> _loadAndApply(String path) async {
    final info = await loadPicture(path, context);
    if (info == null || !mounted || widget.assetPath != path) return;
    if (!identical(_pictureCache.peek(path), info)) return;
    setState(() {
      _pictureInfo = info;
      _picturePath = path;
      _pictureGen = _pictureGeneration;
    });
  }

  @override
  Widget build(BuildContext context) {
    final info = _pictureCache.peek(widget.assetPath);
    if (info == null) {
      if (!CodeHighlightGate.isReady) {
        _attachBootGate();
      } else if (!_inFlight.containsKey(widget.assetPath)) {
        unawaited(_loadAndApply(widget.assetPath));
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
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final effectiveColor = BistreIconTintScope.maybeOf(context) ?? widget.color;
    final Widget vector = SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _VectorPicturePainter(
          assetPath: widget.assetPath,
          pictureInfo: info,
          pictureGeneration: _pictureGeneration,
          devicePixelRatio: dpr,
          color: effectiveColor,
        ),
      ),
    );
    if (widget.semanticsLabel.isEmpty) return ExcludeSemantics(child: vector);
    return Semantics(image: true, label: widget.semanticsLabel, child: vector);
  }
}

final Paint _vectorTintPaint = Paint();

void _paintVectorPicture(
  Canvas canvas,
  Size size, {
  required String assetPath,
  required PictureInfo pictureInfo,
  required int pictureGeneration,
  required double devicePixelRatio,
  Color? color,
}) {
  if (pictureGeneration != _EngravedIconState._pictureGeneration ||
      !identical(
        _EngravedIconState._pictureCache.peek(assetPath),
        pictureInfo,
      )) {
    return;
  }
  final srcSize = pictureInfo.size;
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

  if (color != null) {
    _vectorTintPaint.colorFilter = ColorFilter.mode(color, BlendMode.srcIn);
    canvas
      ..saveLayer(
        Rect.fromLTWH(snappedDx, snappedDy, dst.width, dst.height),
        _vectorTintPaint,
      )
      ..translate(snappedDx, snappedDy)
      ..scale(sx, sy)
      ..drawPicture(pictureInfo.picture)
      ..restore();
    return;
  }

  canvas
    ..save()
    ..translate(snappedDx, snappedDy)
    ..scale(sx, sy)
    ..drawPicture(pictureInfo.picture)
    ..restore();
}

class _VectorPicturePainter extends CustomPainter {
  const _VectorPicturePainter({
    required this.assetPath,
    required this.pictureInfo,
    required this.pictureGeneration,
    required this.devicePixelRatio,
    this.color,
  });

  final String assetPath;
  final PictureInfo pictureInfo;
  final int pictureGeneration;
  final double devicePixelRatio;
  final Color? color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    _paintVectorPicture(
      canvas,
      size,
      assetPath: assetPath,
      pictureInfo: pictureInfo,
      pictureGeneration: pictureGeneration,
      devicePixelRatio: devicePixelRatio,
      color: color,
    );
  }

  @override
  bool shouldRepaint(_VectorPicturePainter oldDelegate) =>
      !identical(oldDelegate.pictureInfo, pictureInfo) ||
      oldDelegate.color != color ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}
