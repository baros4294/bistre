/// Deterministic 60 fps editorial caption overlay for Bistre walkthrough captures.
/// Driven strictly via [DemoCaptionController.advanceFrame] with zero wall-clock timers.
library;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Safe layout anchor for [DemoCaptionOverlay] so captions never occlude active
/// controls, composers, bottom sheets, drawers, or pointer/touch targets.
enum DemoCaptionPlacement {
  /// Top-right of the desktop header bar, clear of the 272 px sidebar, long
  /// thread titles on the left, Studio pane, and top-right header icons.
  desktopTopRight,

  /// Top safe band on mobile directly below the 56 px header bar.
  mobileTopSafe,

  /// Mobile safe band directly above the docked bottom composer.
  mobileAboveComposer,

  /// Mobile bottom safe band when no composer is shown (e.g. Settings screens).
  mobileBottomSafe,
}

/// Deterministic 60 fps VSYNC state controller for [DemoCaptionOverlay].
class DemoCaptionController extends ChangeNotifier {
  DemoCaptionController({
    DemoCaptionPlacement initialPlacement =
        DemoCaptionPlacement.desktopTopRight,
    this.fadeInFrames = 18,
    this.fadeOutFrames = 14,
  }) : _placement = initialPlacement;

  final int fadeInFrames;
  final int fadeOutFrames;

  String _text = '';
  DemoCaptionPlacement _placement;
  double _progress = 0.0;
  bool _targetVisible = false;

  String get text => _text;
  DemoCaptionPlacement get placement => _placement;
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
  void show(String text, {DemoCaptionPlacement? placement}) {
    _text = text;
    if (placement != null) {
      _placement = placement;
    }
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

/// Subtle, high-contrast editorial caption pill matching Bistre's Warm Sepia and
/// Warm Dark typography, with a 1 px hairline border and soft drop shadow.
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
    return Stack(
      fit: StackFit.passthrough,
      textDirection: dir,
      children: <Widget>[
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[
                controller,
                themeListenable,
              ]),
              builder: (_, _) {
                final alpha = controller.opacity;
                if (alpha <= 0.004 || controller.text.isEmpty) {
                  return const SizedBox.shrink();
                }
                final theme = resolveTheme();
                return _buildPositionedPill(theme, alpha);
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPositionedPill(BistreThemeData theme, double alpha) {
    final dy = (1.0 - alpha) * 3.0;
    final pill = Transform.translate(
      offset: Offset(0, dy),
      child: _EditorialCaptionPill(
        text: controller.text,
        theme: theme,
        alpha: alpha,
        compact: compact,
      ),
    );

    return switch (controller.placement) {
      DemoCaptionPlacement.desktopTopRight => Padding(
        padding: const EdgeInsets.only(top: 11, right: 136),
        child: Align(alignment: Alignment.topRight, child: pill),
      ),
      DemoCaptionPlacement.mobileTopSafe => Padding(
        padding: const EdgeInsets.only(top: 62, left: 16, right: 16),
        child: Align(alignment: Alignment.topCenter, child: pill),
      ),
      DemoCaptionPlacement.mobileAboveComposer => Padding(
        padding: const EdgeInsets.only(bottom: 132, left: 16, right: 16),
        child: Align(alignment: Alignment.bottomCenter, child: pill),
      ),
      DemoCaptionPlacement.mobileBottomSafe => Padding(
        padding: const EdgeInsets.only(bottom: 24, left: 16, right: 16),
        child: Align(alignment: Alignment.bottomCenter, child: pill),
      ),
    };
  }
}

class _EditorialCaptionPill extends StatelessWidget {
  const _EditorialCaptionPill({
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
    final bg = theme.bgElevated.withValues(
      alpha: (theme.isDark ? 0.96 : 0.97) * alpha,
    );
    final border = theme.borderControl.withValues(
      alpha: (theme.isDark ? 0.85 : 0.78) * alpha,
    );
    final ink = theme.inkPrimary.withValues(alpha: alpha);
    final ambientShadow = Color.fromRGBO(
      0,
      0,
      0,
      (theme.isDark ? 0.34 : 0.11) * alpha,
    );
    final contactShadow = Color.fromRGBO(
      0,
      0,
      0,
      (theme.isDark ? 0.22 : 0.06) * alpha,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: const BorderRadius.all(Radius.circular(999)),
        border: Border.all(color: border),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: ambientShadow,
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
          BoxShadow(
            color: contactShadow,
            blurRadius: 3,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 12 : 15,
          vertical: compact ? 6 : 7,
        ),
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
            color: ink,
            decoration: TextDecoration.none,
          ),
        ),
      ),
    );
  }
}
