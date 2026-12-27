import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart';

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

/// Releases cached vector pictures and exact-DPR tinted icon textures
/// (called on idle / OS memory pressure).
void clearEngravedVectorRasterCache() {
  _VectorPicturePainter.clearRasterCache();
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

  /// Releases cached vector pictures and exact-DPR tinted icon textures
  /// (called on idle or OS memory pressure).
  static void clearRasterCache() => clearEngravedVectorRasterCache();

  /// Returns a previously loaded `.vec` [PictureInfo] synchronously if cached.
  static PictureInfo? cachedPicture(String assetPath) =>
      _EngravedIconState._pictureCache[assetPath];

  /// Loads and caches a `.vec` [PictureInfo] for direct `RenderBox` canvas painting.
  static Future<PictureInfo?> loadPicture(
    String assetPath, [
    BuildContext? context,
  ]) => _EngravedIconState.loadPicture(assetPath, context);

  /// Paints a loaded `.vec` [PictureInfo] into [rect] using the exact-DPR raster cache.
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
    _VectorPicturePainter(
      assetPath: assetPath,
      pictureInfo: pictureInfo,
      pictureGeneration: _EngravedIconState._pictureGeneration,
      devicePixelRatio: devicePixelRatio,
      color: color,
    ).paint(canvas, rect.size);
    canvas.restore();
  }

  @visibleForTesting
  static int get rasterCacheLengthForTest =>
      _VectorPicturePainter.rasterCacheLength;

  @visibleForTesting
  static int get pictureCacheLengthForTest =>
      _EngravedIconState.pictureCacheLength;

  @override
  State<EngravedIcon> createState() => _EngravedIconState();
}

class _EngravedIconState extends State<EngravedIcon> {
  static const int _kMaxPictureEntries = 64;
  static final Map<String, PictureInfo> _pictureCache = {};
  static final Map<String, Future<PictureInfo>> _inFlight =
      <String, Future<PictureInfo>>{};
  static int _pictureGeneration = 0;

  static int get pictureCacheLength => _pictureCache.length;

  /// Disposes every cached `PictureInfo`, deferring via `addPostFrameCallback`
  /// when called during an active paint frame so live painters never draw a
  /// disposed `ui.Picture`.
  static void clearPictureCache() {
    _pictureGeneration++;
    if (_pictureCache.isEmpty) return;
    final doomed = _pictureCache.values.toList(growable: false);
    _pictureCache.clear();
    void disposeAll() {
      for (final info in doomed) {
        info.picture.dispose();
      }
    }

    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      disposeAll();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => disposeAll());
    }
  }

  static void _putPicture(String path, PictureInfo loaded) {
    final prev = _pictureCache.remove(path);
    _pictureCache[path] = loaded;
    if (prev != null && !identical(prev, loaded)) {
      _disposePictureSafely(prev);
    }
    while (_pictureCache.length > _kMaxPictureEntries) {
      final evicted = _pictureCache.remove(_pictureCache.keys.first);
      if (evicted != null) _disposePictureSafely(evicted);
    }
  }

  static void _disposePictureSafely(PictureInfo info) {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      info.picture.dispose();
    } else {
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => info.picture.dispose(),
      );
    }
  }

  static Future<PictureInfo?> loadPicture(
    String path, [
    BuildContext? context,
  ]) async {
    final cached = _pictureCache.remove(path);
    if (cached != null) {
      _pictureCache[path] = cached;
      return cached;
    }
    try {
      return await _inFlight.putIfAbsent(path, () async {
        try {
          final loaded = await vg.loadPicture(AssetBytesLoader(path), context);
          _putPicture(path, loaded);
          return loaded;
        } finally {
          final _ = _inFlight.remove(path);
        }
      });
    } on Object {
      final _ = _inFlight.remove(path);
      return null;
    }
  }

  PictureInfo? _pictureInfo;
  String? _picturePath, _loadedPath;
  int _pictureGen = -1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPicture();
  }

  @override
  void didUpdateWidget(EngravedIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetPath != widget.assetPath ||
        _pictureGen != _pictureGeneration) {
      _syncPicture();
    }
  }

  void _syncPicture() {
    final path = widget.assetPath;
    if (_loadedPath == path &&
        _picturePath == path &&
        _pictureInfo != null &&
        _pictureGen == _pictureGeneration) {
      return;
    }
    _loadedPath = path;
    final cached = _pictureCache.remove(path);
    if (cached != null) {
      _pictureCache[path] = cached;
      _pictureInfo = cached;
      _picturePath = path;
      _pictureGen = _pictureGeneration;
      return;
    }
    // Clear stale picture before async load so prior assetPath never poisons raster cache.
    _pictureInfo = null;
    _picturePath = null;
    _pictureGen = -1;
    unawaited(_loadAndApply(path));
  }

  Future<void> _loadAndApply(String path) async {
    try {
      final info = await _inFlight.putIfAbsent(path, () async {
        try {
          final loaded = await vg.loadPicture(AssetBytesLoader(path), context);
          _putPicture(path, loaded);
          return loaded;
        } finally {
          final _ = _inFlight.remove(path);
        }
      });
      if (!mounted || widget.assetPath != path) return;
      final current = _pictureCache[path];
      if (!identical(current, info)) return;
      setState(() {
        _pictureInfo = info;
        _picturePath = path;
        _pictureGen = _pictureGeneration;
      });
    } on Object {
      final _ = _inFlight.remove(path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cached = _pictureCache[widget.assetPath];
    final info =
        cached ??
        (_picturePath == widget.assetPath && _pictureGen == _pictureGeneration
            ? _pictureInfo
            : null);
    if (info == null && !_inFlight.containsKey(widget.assetPath)) {
      unawaited(_loadAndApply(widget.assetPath));
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final effectiveColor = BistreIconTintScope.maybeOf(context) ?? widget.color;
    final Widget vector = SizedBox.square(
      dimension: widget.size,
      child: info == null
          ? null
          : CustomPaint(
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

  static const int _kMaxRasterEntries = 96;
  static final Map<String, ui.Image> _rasterCache = <String, ui.Image>{};

  static int get rasterCacheLength => _rasterCache.length;

  /// Releases all cached exact-DPR tinted icon textures. Disposes immediately
  /// when idle (no active paint frame) or after the current frame finishes.
  static void clearRasterCache() {
    if (_rasterCache.isEmpty) return;
    final doomed = _rasterCache.values.toList(growable: false);
    _rasterCache.clear();
    void disposeAll() {
      for (final img in doomed) {
        img.dispose();
      }
    }

    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      disposeAll();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => disposeAll());
    }
  }

  static ui.Image _rasterizeForDpr(
    String assetPath,
    PictureInfo pictureInfo,
    int widthPx,
    int heightPx,
  ) {
    final key =
        '$assetPath|${identityHashCode(pictureInfo)}|$widthPx|$heightPx';
    final existing = _rasterCache.remove(key);
    if (existing != null) {
      _rasterCache[key] = existing;
      return existing;
    }
    final srcSize = pictureInfo.size;
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..scale(widthPx / srcSize.width, heightPx / srcSize.height)
      ..drawPicture(pictureInfo.picture);
    final scaled = recorder.endRecording();
    final ui.Image image;
    try {
      image = scaled.toImageSync(widthPx, heightPx);
    } finally {
      scaled.dispose();
    }
    _rasterCache[key] = image;
    if (_rasterCache.length > _kMaxRasterEntries) {
      final evicted = _rasterCache.remove(_rasterCache.keys.first);
      if (evicted != null) {
        SchedulerBinding.instance.addPostFrameCallback(
          (_) => evicted.dispose(),
        );
      }
    }
    return image;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (pictureGeneration != _EngravedIconState._pictureGeneration) return;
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

    if (color != null) {
      // Exact-DPR raster mask + single-pass SrcIn fragment tint: zero `canvas.saveLayer`
      // offscreen passes on Impeller/Skia while keeping 1:1 native physical pixel crispness.
      final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
      // 2x supersample UI icons (< 48 physical px) and pixel-snap coordinates so
      // fine 1.75 px optical strokes stay razor-sharp across 1x/1.5x/2x/3x displays.
      final targetPx = dst.width * dpr;
      final scaleMul = targetPx < 48.0 ? 2.0 : 1.0;
      final widthPx = (dst.width * dpr * scaleMul).round().clamp(1, 512);
      final heightPx = (dst.height * dpr * scaleMul).round().clamp(1, 512);
      final mask = _rasterizeForDpr(assetPath, pictureInfo, widthPx, heightPx);
      final snappedDx = (dx * dpr).roundToDouble() / dpr;
      final snappedDy = (dy * dpr).roundToDouble() / dpr;
      canvas.drawImageRect(
        mask,
        Rect.fromLTWH(0, 0, mask.width.toDouble(), mask.height.toDouble()),
        Rect.fromLTWH(snappedDx, snappedDy, dst.width, dst.height),
        Paint()
          ..colorFilter = ColorFilter.mode(color!, BlendMode.srcIn)
          ..filterQuality = FilterQuality.medium,
      );
      return;
    }

    final sx = dst.width / srcSize.width;
    final sy = dst.height / srcSize.height;
    canvas
      ..save()
      ..translate(dx, dy)
      ..scale(sx, sy)
      ..drawPicture(pictureInfo.picture)
      ..restore();
  }

  @override
  bool shouldRepaint(_VectorPicturePainter oldDelegate) =>
      !identical(oldDelegate.pictureInfo, pictureInfo) ||
      oldDelegate.color != color ||
      oldDelegate.devicePixelRatio != devicePixelRatio ||
      oldDelegate.assetPath != assetPath;
}
