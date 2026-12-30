import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart' show CriticallyDampedSpringSimulation;

/// Shared critically damped VSYNC zoom/pan controller for image and diagram
/// lightboxes (`0 ms` instant snap under reduced motion, zero overshoot).
class BistreViewportZoomController extends ChangeNotifier {
  BistreViewportZoomController({
    required TickerProvider vsync,
    this.minScale = 1.0,
    this.maxScale = 4.0,
    this.zoomStep = 0.25,
    this.stiffness = 360.0,
  }) : _spring = AnimationController.unbounded(vsync: vsync) {
    transform.addListener(_onTransformChanged);
    _spring.addListener(_onSpringTick);
  }

  final double minScale, maxScale, zoomStep, stiffness;
  final TransformationController transform = TransformationController();
  final AnimationController _spring;

  Matrix4Tween? _tween;
  double _scale = 1.0;
  bool _disposed = false;

  double get scale => _scale;
  int get percent => (_scale * 100).round();
  bool get isZoomed => (_scale - 1.0).abs() > 0.01;
  bool get canZoomOut => _scale > minScale + 0.01;
  bool get canZoomIn => _scale < maxScale - 0.01;

  void _onTransformChanged() {
    final next = transform.value.getMaxScaleOnAxis().clamp(minScale, maxScale);
    if ((next - _scale).abs() < 0.005) return;
    _scale = next;
    notifyListeners();
  }

  void _onSpringTick() {
    if (_tween case final tween?) {
      transform.value = tween.lerp(_spring.value.clamp(0.0, 1.0));
    }
  }

  /// Stops active spring animation and snaps to target when reduced motion turns on.
  void snapIfReduced(bool reduced) {
    if (!reduced || !_spring.isAnimating) return;
    _spring
      ..stop()
      ..value = 1.0;
    _onSpringTick();
    _tween = null;
  }

  /// Immediately resets transform and scale without animation (e.g. switching gallery items).
  void resetImmediate() {
    _spring.stop();
    _tween = null;
    transform.value = Matrix4.identity();
    if ((_scale - 1.0).abs() >= 0.005) {
      _scale = 1.0;
      notifyListeners();
    }
  }

  /// Smoothly animates [transform] to [target] via critically damped spring (or snaps when [reduced]).
  void animateToMatrix(Matrix4 target, {required bool reduced}) {
    if (_disposed) return;
    _spring.stop();
    if (reduced) {
      _tween = null;
      transform.value = target;
      return;
    }
    _tween = Matrix4Tween(begin: transform.value.clone(), end: target);
    _spring.value = 0.0;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: stiffness,
      start: 0.0,
      end: 1.0,
      velocity: 0.0,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _spring.animateWith(sim).then((_) {
        if (_disposed) return;
        if (_tween != null) {
          transform.value = _tween!.end!;
          _tween = null;
        }
      }),
    );
  }

  /// Zooms to [targetScale], optionally anchored around [focalPoint] inside [viewportSize].
  void zoomTo(
    double targetScale, {
    required bool reduced,
    Offset? focalPoint,
    Size viewportSize = Size.zero,
  }) {
    final clamped = targetScale.clamp(minScale, maxScale);
    if ((clamped - 1.0).abs() <= 0.01) {
      animateToMatrix(Matrix4.identity(), reduced: reduced);
      return;
    }
    final focal =
        focalPoint ??
        Offset(viewportSize.width * 0.5, viewportSize.height * 0.5);
    final current = transform.value;
    final curScale = current.getMaxScaleOnAxis().clamp(0.01, maxScale * 2.0);
    final ratio = clamped / curScale;
    final tx = focal.dx - (focal.dx - current.storage[12]) * ratio;
    final ty = focal.dy - (focal.dy - current.storage[13]) * ratio;
    final next = Matrix4.identity()
      ..setTranslationRaw(tx, ty, 0.0)
      ..scaleByDouble(clamped, clamped, 1.0, 1.0);
    animateToMatrix(next, reduced: reduced);
  }

  void zoomIn({
    required bool reduced,
    Offset? focalPoint,
    Size viewportSize = Size.zero,
  }) => zoomTo(
    _scale + zoomStep,
    reduced: reduced,
    focalPoint: focalPoint,
    viewportSize: viewportSize,
  );

  void zoomOut({
    required bool reduced,
    Offset? focalPoint,
    Size viewportSize = Size.zero,
  }) => zoomTo(
    _scale - zoomStep,
    reduced: reduced,
    focalPoint: focalPoint,
    viewportSize: viewportSize,
  );

  void reset({required bool reduced}) =>
      animateToMatrix(Matrix4.identity(), reduced: reduced);

  /// Toggles between `1.0x` and [toggleScale] anchored at [focalPoint].
  void toggleDoubleTapZoom(
    Offset focalPoint, {
    required bool reduced,
    double toggleScale = 2.0,
    Size viewportSize = Size.zero,
  }) => isZoomed
      ? reset(reduced: reduced)
      : zoomTo(
          toggleScale,
          reduced: reduced,
          focalPoint: focalPoint,
          viewportSize: viewportSize,
        );

  @override
  void dispose() {
    _disposed = true;
    _spring
      ..removeListener(_onSpringTick)
      ..dispose();
    transform
      ..removeListener(_onTransformChanged)
      ..dispose();
    super.dispose();
  }
}
