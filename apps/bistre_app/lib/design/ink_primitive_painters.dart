part of 'ink_primitives.dart';

/// Optional inherited tint override for monochrome [EngravedIcon]s (e.g. disabled buttons)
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

class _EngravedIconState extends State<EngravedIcon> {
  static final Map<String, PictureInfo> _pictureCache = <String, PictureInfo>{};
  static final Map<String, Future<PictureInfo>> _inFlight =
      <String, Future<PictureInfo>>{};

  PictureInfo? _pictureInfo;
  String? _picturePath;
  String? _loadedPath;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPicture();
  }

  @override
  void didUpdateWidget(EngravedIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetPath != widget.assetPath) {
      _syncPicture();
    }
  }

  void _syncPicture() {
    final path = widget.assetPath;
    if (_loadedPath == path && _picturePath == path && _pictureInfo != null) {
      return;
    }
    _loadedPath = path;

    final cached = _pictureCache[path];
    if (cached != null) {
      _pictureInfo = cached;
      _picturePath = path;
      return;
    }

    // Clear stale picture immediately so a prior assetPath can never paint or
    // poison the raster cache under the new assetPath while loading asynchronously.
    _pictureInfo = null;
    _picturePath = null;
    unawaited(_loadAndApply(path));
  }

  Future<void> _loadAndApply(String path) async {
    try {
      final info = await _inFlight.putIfAbsent(path, () async {
        try {
          final loaded = await vg.loadPicture(AssetBytesLoader(path), context);
          _pictureCache[path] = loaded;
          return loaded;
        } finally {
          final _ = _inFlight.remove(path);
        }
      });
      if (!mounted || widget.assetPath != path) return;
      setState(() {
        _pictureInfo = info;
        _picturePath = path;
      });
    } on Object {
      final _ = _inFlight.remove(path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final info =
        _pictureCache[widget.assetPath] ??
        (_picturePath == widget.assetPath ? _pictureInfo : null);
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
                devicePixelRatio: dpr,
                color: effectiveColor,
              ),
            ),
    );
    if (widget.semanticsLabel.isEmpty) {
      return ExcludeSemantics(child: vector);
    }
    return Semantics(image: true, label: widget.semanticsLabel, child: vector);
  }
}

class _SealGlyphPainter extends CustomPainter {
  const _SealGlyphPainter({required this.color, required this.status});

  final Color color;
  final WaxSealStatus status;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final center = Offset(size.width / 2, size.height / 2);
    switch (status) {
      case WaxSealStatus.ok:
        canvas.drawCircle(center, size.width * 0.42, paint);
      case WaxSealStatus.warn:
        final path = Path()
          ..moveTo(size.width / 2, 0)
          ..lineTo(size.width, size.height)
          ..lineTo(0, size.height)
          ..close();
        canvas.drawPath(path, paint);
      case WaxSealStatus.error:
        canvas.drawRect(
          Rect.fromCenter(
            center: center,
            width: size.width * 0.78,
            height: size.height * 0.78,
          ),
          paint,
        );
      case WaxSealStatus.neutral:
        final r = size.width * 0.38;
        final diamond = Path()
          ..moveTo(center.dx, center.dy - r)
          ..lineTo(center.dx + r, center.dy)
          ..lineTo(center.dx, center.dy + r)
          ..lineTo(center.dx - r, center.dy)
          ..close();
        canvas.drawPath(diamond, paint);
    }
  }

  @override
  bool shouldRepaint(_SealGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.status != status;
}

class _QuillSelectionGestureDetectorBuilder
    extends TextSelectionGestureDetectorBuilder {
  _QuillSelectionGestureDetectorBuilder({required _QuillInputState state})
    : _state = state,
      super(delegate: state);

  final _QuillInputState _state;

  @override
  void onSingleTapUp(TapDragUpDetails details) {
    super.onSingleTapUp(details);
    if (!_state.widget.focusNode.hasFocus) {
      _state.widget.focusNode.requestFocus();
    }
  }
}

class _VectorPicturePainter extends CustomPainter {
  const _VectorPicturePainter({
    required this.assetPath,
    required this.pictureInfo,
    required this.devicePixelRatio,
    this.color,
  });

  final String assetPath;
  final PictureInfo pictureInfo;
  final double devicePixelRatio;
  final Color? color;

  static const int _kMaxRasterEntries = 192;
  static final Map<String, ui.Image> _rasterCache = <String, ui.Image>{};

  /// Releases all cached exact-DPR tinted icon textures safely after the current frame.
  static void clearRasterCache() {
    if (_rasterCache.isEmpty) return;
    final doomed = _rasterCache.values.toList(growable: false);
    _rasterCache.clear();
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final img in doomed) {
        img.dispose();
      }
    });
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
    final c = Canvas(recorder);
    c
      ..scale(widthPx / srcSize.width, heightPx / srcSize.height)
      ..drawPicture(pictureInfo.picture);
    final scaled = recorder.endRecording();
    final image = scaled.toImageSync(widthPx, heightPx);
    scaled.dispose();
    _rasterCache[key] = image;
    if (_rasterCache.length > _kMaxRasterEntries) {
      final oldestKey = _rasterCache.keys.first;
      final evicted = _rasterCache.remove(oldestKey);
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
    final srcSize = pictureInfo.size;
    if (srcSize.width <= 0 || srcSize.height <= 0 || size.isEmpty) return;

    final fitted = applyBoxFit(BoxFit.contain, srcSize, size);
    final dst = fitted.destination;
    final dx = (size.width - dst.width) / 2.0;
    final dy = (size.height - dst.height) / 2.0;

    if (color != null) {
      // Exact-DPR raster mask + single-pass SrcIn fragment tint: zero `canvas.saveLayer`
      // offscreen passes on Impeller/Skia while keeping 1:1 native physical pixel crispness.
      final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
      // 2x supersample small UI icons (< 32 physical px) and pixel-snap coordinates so
      // fine strokes stay crisp instead of bilinearly blurring on 1x/1.25x displays.
      final targetPx = dst.width * dpr;
      final scaleMul = targetPx < 32.0 ? 2.0 : 1.0;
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

class _FolioOverlayFade extends StatefulWidget {
  const _FolioOverlayFade({required this.controller, required this.child});

  final FolioOverlayController controller;
  final Widget child;

  @override
  State<_FolioOverlayFade> createState() => _FolioOverlayFadeState();
}

class _FolioOverlayFadeState extends State<_FolioOverlayFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _opacity = AnimationController(
    vsync: this,
    value: 0,
    duration: BistreMotion.arriving,
    reverseDuration: BistreMotion.leaving,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _opacity,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  bool _closing = false;
  bool _started = false;
  bool _overlayTracked = false;

  @override
  void initState() {
    super.initState();
    widget.controller._fade = this;
    _overlayTracked = true;
    HoverHint.beginOverlay();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = BistreMotion.shouldReduceMotion(context);
    if (reduce) {
      if (_opacity.isAnimating) _opacity.stop();
      _opacity.value = _closing ? 0 : 1;
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    _opacity.forward().ignore();
  }

  @override
  void dispose() {
    if (identical(widget.controller._fade, this)) {
      widget.controller._fade = null;
    }
    if (_overlayTracked) {
      _overlayTracked = false;
      HoverHint.endOverlay();
    }
    _opacity.dispose();
    super.dispose();
  }

  void _resetVisible() {
    if (_closing && mounted) {
      setState(() => _closing = false);
    }
    if (!_overlayTracked) {
      _overlayTracked = true;
      HoverHint.beginOverlay();
    }
    if (mounted && BistreMotion.shouldReduceMotion(context)) {
      _opacity.value = 1;
    } else {
      _opacity.forward().ignore();
    }
  }

  void _fadeOut(VoidCallback done) {
    if (_closing) return;
    if (BistreMotion.shouldReduceMotion(context)) {
      if (_overlayTracked) {
        _overlayTracked = false;
        HoverHint.endOverlay();
      }
      done();
      return;
    }
    setState(() => _closing = true);
    _opacity.reverse().then((_) {
      if (_overlayTracked) {
        _overlayTracked = false;
        HoverHint.endOverlay();
      }
      if (_closing) done();
    }).ignore();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: _closing,
      child: FadeTransition(opacity: _curved, child: widget.child),
    );
  }
}
