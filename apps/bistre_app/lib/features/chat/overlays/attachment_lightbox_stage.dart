import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/layout/vertical_fuzzy_picker.dart';
import '../../../design/motion/disclosure_reveal.dart'
    show CriticallyDampedSpringSimulation;
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_models.dart';
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;
import '../markdown/code_syntax_highlighter.dart';

/// Longest side an attachment preview is decoded at.
const int kMaxPreviewDecodePx = 2560;

/// Minimum and maximum settled zoom factors for image inspection.
const double kLightboxMinScale = 1.0;
const double kLightboxMaxScale = 4.0;
const double kLightboxZoomStep = 0.25;

/// Imperative handle exposing zoom/reset actions from [LightboxImageStage] to
/// keyboard shortcuts and the bottom instrument bar.
class LightboxZoomController extends ChangeNotifier {
  double _scale = 1.0;
  VoidCallback? _onZoomIn, _onZoomOut, _onReset;

  double get scale => _scale;
  int get percent => (_scale * 100).round();
  bool get canZoomOut => _scale > kLightboxMinScale + 0.01;
  bool get canZoomIn => _scale < kLightboxMaxScale - 0.01;

  void _updateScale(double next) {
    final clamped = next.clamp(0.5, 5.0);
    if ((clamped - _scale).abs() < 0.005) return;
    _scale = clamped;
    notifyListeners();
  }

  void _bind({
    required VoidCallback onZoomIn,
    required VoidCallback onZoomOut,
    required VoidCallback onReset,
  }) {
    _onZoomIn = onZoomIn;
    _onZoomOut = onZoomOut;
    _onReset = onReset;
  }

  void _unbind() {
    _onZoomIn = null;
    _onZoomOut = null;
    _onReset = null;
  }

  void zoomIn() => _onZoomIn?.call();
  void zoomOut() => _onZoomOut?.call();
  void reset() => _onReset?.call();
}

/// Interactive image lightbox stage with smooth VSYNC spring-back when scale or
/// pan exceeds bounds, double-tap zoom toggle, and decoded dimension probing.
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
  static const double _kZoomSpringStiffness = 340.0;

  final TransformationController _transform = TransformationController();
  late final AnimationController _springCtrl = AnimationController.unbounded(
    vsync: this,
  );
  Matrix4Tween? _matrixTween;
  ImageStream? _dimStream;
  ImageStreamListener? _dimListener;
  Offset _doubleTapPos = Offset.zero;
  Size _viewportSize = Size.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_onMatrixChanged);
    _springCtrl.addListener(_onSpringTick);
    _bindZoomController();
    _resolveDimensions();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_springCtrl.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _springCtrl
        ..stop()
        ..value = 1.0;
      _onSpringTick();
    }
  }

  @override
  void didUpdateWidget(covariant LightboxImageStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.zoomController != widget.zoomController) {
      oldWidget.zoomController._unbind();
      _bindZoomController();
    }
    if (oldWidget.path != widget.path) {
      _springCtrl.stop();
      _matrixTween = null;
      _transform.value = Matrix4.identity();
      widget.zoomController._updateScale(1.0);
      _resolveDimensions();
    }
  }

  @override
  void dispose() {
    _clearDimListener();
    widget.zoomController._unbind();
    _springCtrl
      ..removeListener(_onSpringTick)
      ..dispose();
    _transform
      ..removeListener(_onMatrixChanged)
      ..dispose();
    super.dispose();
  }

  void _bindZoomController() {
    widget.zoomController._bind(
      onZoomIn: () => _stepZoom(kLightboxZoomStep),
      onZoomOut: () => _stepZoom(-kLightboxZoomStep),
      onReset: () => _animateTo(Matrix4.identity()),
    );
  }

  void _onMatrixChanged() {
    widget.zoomController._updateScale(_transform.value.getMaxScaleOnAxis());
  }

  void _onSpringTick() {
    final tween = _matrixTween;
    if (tween != null) {
      _transform.value = tween.lerp(_springCtrl.value.clamp(0.0, 1.0));
    }
  }

  void _clearDimListener() {
    if (_dimStream != null && _dimListener != null) {
      _dimStream!.removeListener(_dimListener!);
    }
    _dimStream = null;
    _dimListener = null;
  }

  void _resolveDimensions() {
    _clearDimListener();
    if (widget.path.isEmpty) {
      widget.onDimensionsResolved?.call(null);
      return;
    }
    final provider = ResizeImage(
      FileImage(File(widget.path)),
      width: kMaxPreviewDecodePx,
      height: kMaxPreviewDecodePx,
      policy: ResizeImagePolicy.fit,
    );
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, syncCall) {
        final dims = (info.image.width, info.image.height);
        if (syncCall) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onDimensionsResolved?.call(dims);
          });
        } else if (mounted) {
          widget.onDimensionsResolved?.call(dims);
        }
      },
      onError: (_, _) {
        if (mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onDimensionsResolved?.call(null);
          });
        }
      },
    );
    _dimStream = stream;
    _dimListener = listener;
    stream.addListener(listener);
  }

  void _animateTo(Matrix4 target) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      _springCtrl.stop();
      _matrixTween = null;
      _transform.value = target;
      return;
    }
    _matrixTween = Matrix4Tween(begin: _transform.value.clone(), end: target);
    _springCtrl
      ..stop()
      ..value = 0.0;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: _kZoomSpringStiffness,
      start: 0.0,
      end: 1.0,
      velocity: 0.0,
    );
    _springCtrl.animateWith(sim).ignore();
  }

  Matrix4 _matrixForScale(double nextScale, Offset focal) {
    final clamped = nextScale.clamp(kLightboxMinScale, kLightboxMaxScale);
    if (clamped <= kLightboxMinScale + 0.005) return Matrix4.identity();
    final current = _transform.value;
    final curScale = current.getMaxScaleOnAxis().clamp(0.5, 5.0);
    final sceneX = (focal.dx - current.storage[12]) / curScale;
    final sceneY = (focal.dy - current.storage[13]) / curScale;
    final rawTx = focal.dx - sceneX * clamped;
    final rawTy = focal.dy - sceneY * clamped;
    return _clampedMatrix(clamped, rawTx, rawTy);
  }

  Matrix4 _clampedMatrix(double scale, double tx, double ty) {
    if (scale <= kLightboxMinScale + 0.005) return Matrix4.identity();
    final w = _viewportSize.width;
    final h = _viewportSize.height;
    final minTx = w > 0 ? w * (1.0 - scale) : tx;
    final minTy = h > 0 ? h * (1.0 - scale) : ty;
    final clampedTx = w > 0 ? tx.clamp(minTx, 0.0) : tx;
    final clampedTy = h > 0 ? ty.clamp(minTy, 0.0) : ty;
    return Matrix4.identity()
      ..setEntry(0, 0, scale)
      ..setEntry(1, 1, scale)
      ..setEntry(0, 3, clampedTx)
      ..setEntry(1, 3, clampedTy);
  }

  void _stepZoom(double delta) {
    final cur = _transform.value.getMaxScaleOnAxis();
    final next = (cur + delta).clamp(kLightboxMinScale, kLightboxMaxScale);
    final center = Offset(_viewportSize.width / 2, _viewportSize.height / 2);
    _animateTo(_matrixForScale(next, center));
  }

  void _handleDoubleTap() {
    final cur = _transform.value.getMaxScaleOnAxis();
    if (cur > 1.15) {
      _animateTo(Matrix4.identity());
    } else {
      _animateTo(_matrixForScale(2.0, _doubleTapPos));
    }
  }

  void _handleInteractionEnd(ScaleEndDetails _) {
    final m = _transform.value;
    final s = m.getMaxScaleOnAxis();
    final clampedScale = s.clamp(kLightboxMinScale, kLightboxMaxScale);
    final target = _clampedMatrix(clampedScale, m.storage[12], m.storage[13]);
    final needsSpring =
        (s - clampedScale).abs() > 0.005 ||
        (m.storage[12] - target.storage[12]).abs() > 0.5 ||
        (m.storage[13] - target.storage[13]).abs() > 0.5;
    if (needsSpring) _animateTo(target);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      _viewportSize = constraints.biggest;
      return GestureDetector(
        onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
        onDoubleTap: _handleDoubleTap,
        child: InteractiveViewer(
          transformationController: _transform,
          minScale: 0.5,
          maxScale: 5.0,
          onInteractionStart: (_) => _springCtrl.stop(),
          onInteractionEnd: _handleInteractionEnd,
          child: Center(
            child: Image(
              image: ResizeImage(
                FileImage(File(widget.path)),
                width: kMaxPreviewDecodePx,
                height: kMaxPreviewDecodePx,
                policy: ResizeImagePolicy.fit,
              ),
              fit: BoxFit.contain,
              semanticLabel: widget.semanticLabel,
              errorBuilder: (_, _, _) => widget.errorFallback,
            ),
          ),
        ),
      );
    },
  );
}

const Map<String, String> _kExtToLang = <String, String>{
  '.dart': 'dart',
  '.rs': 'rust',
  '.sql': 'sql',
  '.json': 'json',
  '.yaml': 'yaml',
  '.yml': 'yaml',
  '.toml': 'toml',
  '.ts': 'typescript',
  '.tsx': 'typescript',
  '.js': 'javascript',
  '.jsx': 'javascript',
  '.py': 'python',
  '.sh': 'bash',
  '.go': 'go',
  '.c': 'c',
  '.cpp': 'cpp',
  '.h': 'c',
  '.java': 'java',
  '.kt': 'kotlin',
};

/// Resolves a syntax highlighting language tag from a filename, or `''` for plain text.
String languageHintForAttachment(String name) {
  final lower = name.trim().toLowerCase();
  final dot = lower.lastIndexOf('.');
  if (dot < 0) return '';
  return _kExtToLang[lower.substring(dot)] ?? '';
}

/// Full-bleed editorial text and code inspector stage (zero nested rounded boxes),
/// with LTR-isolated [FocusableHorizontalScroller] for long code/JSON lines.
class LightboxTextStage extends StatelessWidget {
  const LightboxTextStage({
    super.key,
    required this.text,
    required this.fileName,
    required this.truncated,
    required this.truncatedNote,
  });

  final String text, fileName, truncatedNote;
  final bool truncated;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final lang = languageHintForAttachment(fileName);
    final Widget textWidget = lang.isEmpty
        ? InkText(text, role: InkTextRole.codeBlock, softWrap: false)
        : Text.rich(
            highlightCodeSpans(text, theme, language: lang),
            softWrap: false,
          );
    return ColoredBox(
      color: theme.codeCardSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ScrollEdgeFade.singleChild(
              fadeColor: theme.codeCardSurface,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: FocusableHorizontalScroller(
                  key: const Key('lightbox_text_scroller'),
                  fadeColor: theme.codeCardSurface,
                  padding: BistreSpacing.xy(
                    BistreSpacing.s16,
                    BistreSpacing.s16,
                  ),
                  child: BistreSelectableRegion(child: textWidget),
                ),
              ),
            ),
          ),
          if (truncated) ...[
            const FolioDivider(),
            Padding(
              padding: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s8),
              child: InkText.caption(truncatedNote, color: theme.inkMuted),
            ),
          ],
        ],
      ),
    );
  }
}

/// Vertical fuzzy-searchable attachment index for multi-attachment inspection.
class LightboxAttachmentIndex extends StatelessWidget {
  const LightboxAttachmentIndex({
    super.key,
    required this.items,
    required this.activeIndex,
    required this.onSelect,
    this.searchFieldKey,
  });

  final List<ComposerAttachment> items;
  final int activeIndex;
  final ValueChanged<int> onSelect;
  final Key? searchFieldKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeId = activeIndex >= 0 && activeIndex < items.length
        ? items[activeIndex].id
        : '';
    return ColoredBox(
      color: theme.bgSurface,
      child: VerticalFuzzyPicker<ComposerAttachment>(
        items: items,
        labelOf: (item) => middleEllipsis(item.name, max: 30),
        subtitleOf: (item) => item.sizeBytes > 0
            ? l10n.joinMeta([item.mimeType, l10n.fileSize(item.sizeBytes)])
            : item.mimeType,
        leadingOf: (item, selected) => attachmentIconFor(
          item.mimeType,
          item.name,
        ).glyph(14, selected ? theme.accentBrass : theme.inkMuted),
        searchFieldsOf: (item) => [item.name, item.mimeType],
        isSelected: (item) => item.id == activeId,
        onSelected: (item) {
          final idx = items.indexWhere((a) => a.id == item.id);
          if (idx >= 0) onSelect(idx);
        },
        searchPlaceholder: l10n.t(L10nKey.viewerIndexSearch),
        showSearch: items.length > 3,
        frameless: true,
        fillHeight: true,
        fadeColor: theme.bgSurface,
        searchFieldKey: searchFieldKey,
      ),
    );
  }
}
