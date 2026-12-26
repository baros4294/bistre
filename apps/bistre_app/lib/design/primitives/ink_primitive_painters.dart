import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart';

import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';

enum WaxSealStatus { ok, warn, error, neutral }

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

/// Releases cached exact-DPR tinted icon textures (called on OS memory pressure).
void clearEngravedVectorRasterCache() =>
    _VectorPicturePainter.clearRasterCache();

class EngravedVectorPicture extends StatefulWidget {
  const EngravedVectorPicture({
    super.key,
    required this.assetPath,
    required this.semanticsLabel,
    required this.size,
    this.color,
  });

  final String assetPath, semanticsLabel;
  final double size;
  final Color? color;

  @override
  State<EngravedVectorPicture> createState() => _EngravedVectorPictureState();
}

class _EngravedVectorPictureState extends State<EngravedVectorPicture> {
  static const int _kMaxPictureEntries = 64;
  static final Map<String, PictureInfo> _pictureCache = {};
  static final Map<String, Future<PictureInfo>> _inFlight =
      <String, Future<PictureInfo>>{};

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

  PictureInfo? _pictureInfo;
  String? _picturePath, _loadedPath;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPicture();
  }

  @override
  void didUpdateWidget(EngravedVectorPicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetPath != widget.assetPath) _syncPicture();
  }

  void _syncPicture() {
    final path = widget.assetPath;
    if (_loadedPath == path && _picturePath == path && _pictureInfo != null)
      return;
    _loadedPath = path;
    final cached = _pictureCache.remove(path);
    if (cached != null) {
      _pictureCache[path] = cached;
      _pictureInfo = cached;
      _picturePath = path;
      return;
    }
    // Clear stale picture before async load so prior assetPath never poisons raster cache.
    _pictureInfo = null;
    _picturePath = null;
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
    if (widget.semanticsLabel.isEmpty) return ExcludeSemantics(child: vector);
    return Semantics(image: true, label: widget.semanticsLabel, child: vector);
  }
}

class SealGlyphPainter extends CustomPainter {
  const SealGlyphPainter({required this.color, required this.status});

  final Color color;
  final WaxSealStatus status;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final center = Offset(size.width / 2, size.height / 2);
    switch (status) {
      case WaxSealStatus.ok:
        canvas.drawCircle(center, size.width * 0.42, paint);
      case WaxSealStatus.warn:
        canvas.drawPath(
          Path()
            ..moveTo(size.width / 2, 0)
            ..lineTo(size.width, size.height)
            ..lineTo(0, size.height)
            ..close(),
          paint,
        );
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
        canvas.drawPath(
          Path()
            ..moveTo(center.dx, center.dy - r)
            ..lineTo(center.dx + r, center.dy)
            ..lineTo(center.dx, center.dy + r)
            ..lineTo(center.dx - r, center.dy)
            ..close(),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(SealGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.status != status;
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

  static const int _kMaxRasterEntries = 96;
  static final Map<String, ui.Image> _rasterCache = <String, ui.Image>{};

  /// Releases all cached exact-DPR tinted icon textures safely.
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

/// Overlay controller whose [hide] fades the overlay out over `BistreMotion.leaving` before
/// removing it (DESIGN §6: overlays never snap shut). [toggle] and Escape go through [hide];
/// [hideNow] removes it at once. Reduce motion removes it at once too.
class FolioOverlayController extends OverlayPortalController {
  _FolioOverlayFadeState? _fade;
  final ValueNotifier<bool> _openNotifier = ValueNotifier<bool>(false);

  /// Emits whether this overlay is currently open (false as soon as [hide] starts).
  ValueListenable<bool> get openListenable => _openNotifier;

  @override
  void show() {
    _fade?._resetVisible();
    _openNotifier.value = true;
    super.show();
  }

  @override
  void hide() {
    _openNotifier.value = false;
    final fade = _fade;
    if (fade == null || !isShowing) {
      super.hide();
      return;
    }
    fade._fadeOut(() {
      if (isShowing) super.hide();
    });
  }

  @override
  void toggle() => (isShowing && !(_fade?._closing ?? false)) ? hide() : show();

  void hideNow() {
    _openNotifier.value = false;
    super.hide();
  }
}

class FolioOverlayFade extends StatefulWidget {
  const FolioOverlayFade({
    super.key,
    required this.controller,
    required this.child,
  });

  final FolioOverlayController controller;
  final Widget child;

  @override
  State<FolioOverlayFade> createState() => _FolioOverlayFadeState();
}

class _FolioOverlayFadeState extends State<FolioOverlayFade>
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
  late final Animation<double> _scale = Tween<double>(
    begin: 0.97,
    end: 1.0,
  ).animate(_curved);
  bool _closing = false, _started = false;
  int _overlayDepth = 0;

  @override
  void initState() {
    super.initState();
    widget.controller._fade = this;
    _overlayDepth = HoverHint.beginOverlay();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(context)) {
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
    _endOverlay();
    _opacity.dispose();
    super.dispose();
  }

  void _resetVisible() {
    final reopened = _overlayDepth == 0;
    if (reopened) _overlayDepth = HoverHint.beginOverlay();
    if ((_closing || reopened) && mounted) setState(() => _closing = false);
    if (mounted && BistreMotion.shouldReduceMotion(context)) {
      _opacity.value = 1;
    } else {
      _opacity.forward().ignore();
    }
  }

  void _endOverlay() {
    if (_overlayDepth == 0) return;
    _overlayDepth = 0;
    HoverHint.endOverlay();
  }

  void _fadeOut(VoidCallback done) {
    if (_closing) return;
    if (BistreMotion.shouldReduceMotion(context)) {
      _endOverlay();
      done();
      return;
    }
    setState(() => _closing = true);
    _opacity.reverse().then((_) {
      _endOverlay();
      if (_closing) done();
    }).ignore();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: _closing,
    child: HoverHint.overlayScope(
      depth: _overlayDepth,
      child: FadeTransition(
        opacity: _curved,
        child: AnimatedBuilder(
          animation: _scale,
          child: widget.child,
          builder: (_, child) {
            final s = _scale.value;
            return Transform(
              alignment: Alignment.center,
              transform: s == 1.0
                  ? Matrix4.identity()
                  : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
              child: child,
            );
          },
        ),
      ),
    ),
  );
}

/// Guards against desktop IMEs (`ibus`/`fcitx5`/Windows TSF) collapsing `composing`
/// right before dispatching `KeyDownEvent(Enter)` and against stale post-clear IME
/// deltas re-inserting freshly sent text immediately after a Send-tap.
class ImeSubmitGuard {
  ImeSubmitGuard({
    this.windowMs = 60,
    this.staleClearWindowMs = 400,
    int Function()? nowMs,
  }) : _nowMs = nowMs;

  final int windowMs, staleClearWindowMs;
  final int Function()? _nowMs;
  bool _wasComposing = false;
  int? _endedMs;
  ({String text, int ms})? _cleared;
  Timer? _endedTimer, _clearedTimer;

  int get _now => _nowMs?.call() ?? 0;

  bool _fresh(int stampMs, int limitMs) {
    final elapsed = _nowMs == null ? 0 : _nowMs() - stampMs;
    return elapsed >= 0 && elapsed <= limitMs;
  }

  Timer? _armTimer(Timer? prev, int ms, VoidCallback onExpire) {
    prev?.cancel();
    return _nowMs == null ? Timer(Duration(milliseconds: ms), onExpire) : null;
  }

  void observeComposing(bool active) {
    if (_wasComposing && !active) {
      _endedMs = _now;
      _endedTimer = _armTimer(_endedTimer, windowMs, () => _endedMs = null);
    }
    _wasComposing = active;
  }

  void reset() {
    _wasComposing = false;
    _endedMs = null;
    _cleared = null;
    _endedTimer?.cancel();
    _clearedTimer?.cancel();
    _endedTimer = _clearedTimer = null;
  }

  bool recentlyEndedComposing() {
    final end = _endedMs;
    if (end != null && _fresh(end, windowMs)) return true;
    _endedMs = null;
    return false;
  }

  void armStaleClear(String sentText) {
    if (sentText.isEmpty) return;
    _cleared = (text: sentText, ms: _now);
    _clearedTimer = _armTimer(
      _clearedTimer,
      staleClearWindowMs,
      () => _cleared = null,
    );
  }

  /// True when [text] is a stale IME delta re-inserting freshly sent text right after clear.
  bool consumeStaleClearedText(String text) {
    final c = _cleared;
    if (c == null) return false;
    if (!_fresh(c.ms, staleClearWindowMs)) {
      _cleared = null;
      return false;
    }
    if (text.isEmpty) return false;
    _cleared = null;
    _clearedTimer?.cancel();
    _clearedTimer = null;
    return text == c.text;
  }
}
