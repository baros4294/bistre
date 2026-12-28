/// Deterministic 60 fps caption bar for Bistre walkthrough captures.
/// Driven strictly via [DemoCaptionController.advanceFrame] with zero wall-clock timers.
library;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Fixed height of the dedicated top safe-area caption bar so captions never
/// overlap app headers, sidebars, drawers, sheets, composers, or touch targets.
const double kDemoCaptionBarHeight = 36.0;

/// Deterministic 60 fps VSYNC state controller for [DemoCaptionOverlay].
class DemoCaptionController extends ChangeNotifier {
  DemoCaptionController({this.fadeInFrames = 18, this.fadeOutFrames = 14});

  final int fadeInFrames;
  final int fadeOutFrames;

  String _text = '';
  double _progress = 0.0;
  bool _targetVisible = false;

  String get text => _text;
  bool get targetVisible => _targetVisible;
  bool get isVisible => _text.isNotEmpty && _progress > 0.001;

  /// True while a fade-in or fade-out transition is actively in progress.
  bool get isAnimating =>
      (_targetVisible && _progress < 1.0) ||
      (!_targetVisible && _progress > 0.0);

  /// Eased opacity in `[0.0, 1.0]`.
  double get opacity {
    if (_progress <= 0.0) return 0.0;
    if (_progress >= 1.0) return 1.0;
    return _targetVisible
        ? Curves.easeOutCubic.transform(_progress)
        : Curves.easeInCubic.transform(_progress);
  }

  /// Displays [text] and starts a deterministic VSYNC fade-in.
  void show(String text) {
    _text = text;
    _targetVisible = text.isNotEmpty;
    if (!_targetVisible) {
      _progress = 0.0;
    }
    notifyListeners();
  }

  /// Starts a deterministic VSYNC fade-out.
  void hide() {
    if (!_targetVisible && _progress <= 0.0) return;
    _targetVisible = false;
    notifyListeners();
  }

  /// Advances fade progress by one deterministic 60 fps frame.
  void advanceFrame() {
    if (_targetVisible) {
      if (_progress >= 1.0) return;
      final step = fadeInFrames > 0 ? 1.0 / fadeInFrames : 1.0;
      _progress = (_progress + step).clamp(0.0, 1.0);
      notifyListeners();
    } else {
      if (_progress <= 0.0) return;
      final step = fadeOutFrames > 0 ? 1.0 / fadeOutFrames : 1.0;
      _progress = (_progress - step).clamp(0.0, 1.0);
      if (_progress <= 0.0) {
        _text = '';
      }
      notifyListeners();
    }
  }
}

/// Reserves a dedicated 36 dp top safe-area caption bar above [child] so demo
/// subtitles remain readable in Light and Dark themes without overlapping any
/// interactive control.
class DemoCaptionOverlay extends StatelessWidget {
  const DemoCaptionOverlay({
    required this.controller,
    required this.themeListenable,
    required this.resolveTheme,
    required this.child,
    this.compact = false,
    super.key,
  });

  final DemoCaptionController controller;
  final Listenable themeListenable;
  final BistreThemeData Function() resolveTheme;
  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;
    return Directionality(
      textDirection: dir,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          IgnorePointer(
            child: ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[
                controller,
                themeListenable,
              ]),
              builder: (_, _) {
                final theme = resolveTheme();
                return _DemoCaptionBar(
                  text: controller.text,
                  theme: theme,
                  alpha: controller.opacity,
                  compact: compact,
                );
              },
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class _DemoCaptionBar extends StatelessWidget {
  const _DemoCaptionBar({
    required this.text,
    required this.theme,
    required this.alpha,
    required this.compact,
  });

  final String text;
  final BistreThemeData theme;
  final double alpha;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final showText = alpha > 0.004 && text.isNotEmpty;
    final dy = (1.0 - alpha) * 2.0;

    return Container(
      height: kDemoCaptionBarHeight,
      decoration: BoxDecoration(
        color: theme.bgSurface,
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      alignment: Alignment.center,
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 20),
      child: showText
          ? Transform.translate(
              offset: Offset(0, dy),
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: compact ? 11.5 : 12.5,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                  letterSpacing: -0.1,
                  color: theme.inkPrimary.withValues(alpha: alpha),
                  decoration: TextDecoration.none,
                ),
              ),
            )
          : const SizedBox.shrink(),
    );
  }
}
