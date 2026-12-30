import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart' show FolioFadeSlide;
import '../../../design/motion/bistre_viewport_zoom_controller.dart';
import '../../../design/theme/bistre_theme.dart';

export 'attachment_lightbox_inspector.dart'
    show LightboxAttachmentIndex, LightboxTextStage, languageHintForAttachment;

/// Longest side an attachment preview is decoded at.
const int kMaxPreviewDecodePx = 2560;

/// Minimum and maximum settled zoom factors for image inspection.
const double kLightboxMinScale = 1.0;
const double kLightboxMaxScale = 4.0;
const double kLightboxZoomStep = 0.25;

/// Imperative handle forwarding zoom/reset controls from [AttachmentViewerModal]
/// to the stage's [BistreViewportZoomController].
class LightboxZoomController extends ChangeNotifier {
  BistreViewportZoomController? _bound;
  VoidCallback? _onZoomIn, _onZoomOut, _onReset;

  double get scale => _bound?.scale ?? 1.0;
  int get percent => _bound?.percent ?? 100;
  bool get canZoomOut => _bound?.canZoomOut ?? false;
  bool get canZoomIn => _bound?.canZoomIn ?? true;

  void _attach(
    BistreViewportZoomController ctrl, {
    required VoidCallback onZoomIn,
    required VoidCallback onZoomOut,
    required VoidCallback onReset,
  }) {
    _detach();
    _bound = ctrl..addListener(notifyListeners);
    _onZoomIn = onZoomIn;
    _onZoomOut = onZoomOut;
    _onReset = onReset;
  }

  void _detach() {
    _bound?.removeListener(notifyListeners);
    _bound = null;
    _onZoomIn = _onZoomOut = _onReset = null;
  }

  void zoomIn() => _onZoomIn?.call();
  void zoomOut() => _onZoomOut?.call();
  void reset() => _onReset?.call();
}

/// Interactive image lightbox stage backed by [BistreViewportZoomController].
class LightboxImageStage extends StatefulWidget {
  const LightboxImageStage({
    super.key,
    required this.path,
    required this.semanticLabel,
    required this.zoomController,
    required this.reduceMotionOverride,
    required this.errorFallback,
    this.onDimensionsResolved,
  });

  final String path, semanticLabel;
  final LightboxZoomController zoomController;
  final bool reduceMotionOverride;
  final Widget errorFallback;
  final ValueChanged<(int, int)?>? onDimensionsResolved;

  @override
  State<LightboxImageStage> createState() => _LightboxImageStageState();
}

class _LightboxImageStageState extends State<LightboxImageStage>
    with SingleTickerProviderStateMixin {
  late final BistreViewportZoomController _zoom = BistreViewportZoomController(
    vsync: this,
    stiffness: 340.0,
  );
  ImageStream? _dimStream;
  ImageStreamListener? _dimListener;
  Offset _doubleTapPos = Offset.zero;
  Size _viewportSize = Size.zero;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _attachZoom();
    _resolveDimensions();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _zoom.snapIfReduced(_reduced);
  }

  @override
  void didUpdateWidget(covariant LightboxImageStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.zoomController != widget.zoomController) {
      oldWidget.zoomController._detach();
      _attachZoom();
    }
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _zoom.snapIfReduced(_reduced);
    }
    if (oldWidget.path != widget.path) {
      _zoom.resetImmediate();
      _resolveDimensions();
    }
  }

  @override
  void dispose() {
    _clearDimListener();
    widget.zoomController._detach();
    _zoom.dispose();
    super.dispose();
  }

  void _attachZoom() => widget.zoomController._attach(
    _zoom,
    onZoomIn: () =>
        _zoom.zoomIn(reduced: _reduced, viewportSize: _viewportSize),
    onZoomOut: () =>
        _zoom.zoomOut(reduced: _reduced, viewportSize: _viewportSize),
    onReset: () => _zoom.reset(reduced: _reduced),
  );

  void _clearDimListener() {
    if (_dimListener case final l?) _dimStream?.removeListener(l);
    _dimStream = null;
    _dimListener = null;
  }

  ImageProvider _imageProvider() => ResizeImage(
    FileImage(File(widget.path)),
    width: kMaxPreviewDecodePx,
    height: kMaxPreviewDecodePx,
    policy: ResizeImagePolicy.fit,
  );

  void _resolveDimensions() {
    _clearDimListener();
    if (widget.path.isEmpty) {
      widget.onDimensionsResolved?.call(null);
      return;
    }
    void report((int, int)? dims, {bool defer = false}) {
      void emit() {
        if (mounted) widget.onDimensionsResolved?.call(dims);
      }

      if (defer) {
        WidgetsBinding.instance.addPostFrameCallback((_) => emit());
      } else {
        emit();
      }
    }

    final stream = _imageProvider().resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, syncCall) =>
          report((info.image.width, info.image.height), defer: syncCall),
      onError: (_, _) => report(null, defer: true),
    );
    _dimStream = stream;
    _dimListener = listener;
    stream.addListener(listener);
  }

  Matrix4 _clampedMatrix(double scale, double tx, double ty) {
    if (scale <= kLightboxMinScale + 0.005) return Matrix4.identity();
    final w = _viewportSize.width, h = _viewportSize.height;
    final clampedTx = w > 0 ? tx.clamp(w * (1.0 - scale), 0.0) : tx;
    final clampedTy = h > 0 ? ty.clamp(h * (1.0 - scale), 0.0) : ty;
    return Matrix4.identity()
      ..setEntry(0, 0, scale)
      ..setEntry(1, 1, scale)
      ..setEntry(0, 3, clampedTx)
      ..setEntry(1, 3, clampedTy);
  }

  void _handleInteractionEnd(ScaleEndDetails _) {
    final m = _zoom.transform.value, s = m.getMaxScaleOnAxis();
    final clamped = s.clamp(kLightboxMinScale, kLightboxMaxScale);
    final target = _clampedMatrix(clamped, m.storage[12], m.storage[13]);
    if ((s - clamped).abs() > 0.005 ||
        (m.storage[12] - target.storage[12]).abs() > 0.5 ||
        (m.storage[13] - target.storage[13]).abs() > 0.5) {
      _zoom.animateToMatrix(target, reduced: _reduced);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      _viewportSize = constraints.biggest;
      return GestureDetector(
        onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
        onDoubleTap: () => _zoom.toggleDoubleTapZoom(
          _doubleTapPos,
          reduced: _reduced,
          viewportSize: _viewportSize,
        ),
        child: InteractiveViewer(
          transformationController: _zoom.transform,
          minScale: 0.5,
          maxScale: 5.0,
          onInteractionEnd: _handleInteractionEnd,
          child: Center(
            child: Image(
              image: _imageProvider(),
              fit: BoxFit.contain,
              semanticLabel: widget.semanticLabel,
              frameBuilder: (ctx, child, frame, syncLoaded) {
                if (syncLoaded || frame == null) return child;
                return FolioFadeSlide(
                  fade: true,
                  beginOffset: Offset.zero,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  child: child,
                );
              },
              errorBuilder: (_, _, _) => widget.errorFallback,
            ),
          ),
        ),
      );
    },
  );
}
