/// Deterministic 60 fps floating editorial chapter progress bar for Bistre
/// walkthrough captures. Driven strictly via [DemoCaptionController.advanceFrame]
/// with zero wall-clock timers.
library;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Deterministic 60 fps VSYNC state controller for [DemoCaptionOverlay].
class DemoCaptionController extends ChangeNotifier {
  DemoCaptionController({this.fadeInFrames = 16, this.fadeOutFrames = 12});

  final int fadeInFrames;
  final int fadeOutFrames;

  String _text = '';
  int _chapterIndex = 0;
  int _totalChapters = 0;
  double _barProgress = 0.0;
  double _barTarget = 0.0;
  double _progress = 0.0;
  bool _targetVisible = false;

  String get text => _text;
  int get chapterIndex => _chapterIndex;
  int get totalChapters => _totalChapters;
  double get barProgress => _barProgress;
  bool get targetVisible => _targetVisible;
  bool get isVisible => _text.isNotEmpty && _progress > 0.001;

  /// True while a fade or progress-rail glide is actively in progress.
  bool get isAnimating =>
      (_targetVisible && _progress < 1.0) ||
      (!_targetVisible && _progress > 0.0) ||
      (_barProgress - _barTarget).abs() > 0.001;

  /// Eased opacity in `[0.0, 1.0]`.
  double get opacity {
    if (_progress <= 0.0) return 0.0;
    if (_progress >= 1.0) return 1.0;
    return _targetVisible
        ? Curves.easeOutCubic.transform(_progress)
        : Curves.easeInCubic.transform(_progress);
  }

  /// Displays [text] with optional 1-based [chapterIndex] / [totalChapters]
  /// indicator and starts a deterministic VSYNC fade-in + progress rail glide.
  void show(String text, {int chapterIndex = 0, int totalChapters = 0}) {
    _text = text;
    _chapterIndex = chapterIndex;
    _totalChapters = totalChapters;
    _barTarget = totalChapters > 0
        ? (chapterIndex / totalChapters).clamp(0.0, 1.0)
        : 0.0;
    if (!_targetVisible && _progress <= 0.0) {
      _barProgress = totalChapters > 0
          ? ((chapterIndex - 1) / totalChapters).clamp(0.0, 1.0)
          : 0.0;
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

  /// Advances fade and progress rail by one deterministic 60 fps frame.
  void advanceFrame() {
    var dirty = false;
    if (_targetVisible) {
      if (_progress < 1.0) {
        final step = fadeInFrames > 0 ? 1.0 / fadeInFrames : 1.0;
        _progress = (_progress + step).clamp(0.0, 1.0);
        dirty = true;
      }
    } else if (_progress > 0.0) {
      final step = fadeOutFrames > 0 ? 1.0 / fadeOutFrames : 1.0;
      _progress = (_progress - step).clamp(0.0, 1.0);
      if (_progress <= 0.0) {
        _text = '';
        _chapterIndex = 0;
        _totalChapters = 0;
        _barProgress = 0.0;
        _barTarget = 0.0;
      }
      dirty = true;
    }
    if ((_barProgress - _barTarget).abs() > 0.001) {
      _barProgress = _barProgress + (_barTarget - _barProgress) * 0.16;
      if ((_barProgress - _barTarget).abs() <= 0.001) {
        _barProgress = _barTarget;
      }
      dirty = true;
    }
    if (dirty) notifyListeners();
  }
}

/// Floats a sculpted Bistre editorial chapter pill cleanly over the top stage
/// with chapter numbering (`01 / 11`) and an integrated animated brass progress
/// rail. Completely invisible on Frame 0 and the final loop frame so static
/// hero PNGs stay pure edge-to-edge.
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
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          child,
          Positioned(
            top: compact ? 58.0 : 10.0,
            left: compact ? 12.0 : 24.0,
            right: compact ? 12.0 : 24.0,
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
                  return Align(
                    alignment: Alignment.topCenter,
                    child: _DemoChapterPill(
                      text: controller.text,
                      chapterIndex: controller.chapterIndex,
                      totalChapters: controller.totalChapters,
                      barProgress: controller.barProgress,
                      theme: resolveTheme(),
                      alpha: alpha,
                      compact: compact,
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DemoChapterPill extends StatelessWidget {
  const _DemoChapterPill({
    required this.text,
    required this.chapterIndex,
    required this.totalChapters,
    required this.barProgress,
    required this.theme,
    required this.alpha,
    required this.compact,
  });

  final String text;
  final int chapterIndex;
  final int totalChapters;
  final double barProgress;
  final BistreThemeData theme;
  final double alpha;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dark = theme.isDark;
    final dy = (1.0 - alpha) * -7.0;
    final scale = 0.96 + 0.04 * alpha;
    final bgTop = dark ? const Color(0xFF332920) : const Color(0xFF2B2017);
    final bgBot = dark ? const Color(0xFF221B15) : const Color(0xFF1D150F);
    final border = dark
        ? const Color(0xFFE5B87B).withValues(alpha: 0.50 * alpha)
        : const Color(0xFFC9975A).withValues(alpha: 0.44 * alpha);
    final badgeBg = const Color(0xFFE5B26E).withValues(alpha: 0.18 * alpha);
    final badgeBorder = const Color(0xFFE5B26E).withValues(alpha: 0.42 * alpha);
    final badgeInk = const Color(0xFFF6D5A1).withValues(alpha: alpha);
    final railTrack = const Color(0xFFFFFFFF).withValues(alpha: 0.10 * alpha);
    final railFill = const Color(0xFFE5B26E).withValues(alpha: 0.88 * alpha);
    final ink = const Color(0xFFFAF3E8).withValues(alpha: alpha);
    final hasChapter = chapterIndex > 0 && totalChapters > 0;
    final chapterTag = hasChapter
        ? '${chapterIndex.toString().padLeft(2, '0')}/${totalChapters.toString().padLeft(2, '0')}'
        : '';

    return Transform.translate(
      offset: Offset(0, dy),
      child: Transform.scale(
        scale: scale,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: compact ? 336 : 560),
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[
                  bgTop.withValues(alpha: 0.95 * alpha),
                  bgBot.withValues(alpha: 0.97 * alpha),
                ],
              ),
              borderRadius: BistreRadius.card,
              border: Border.all(color: border),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: const Color(0xFF0E0905)
                      .withValues(alpha: 0.28 * alpha),
                  blurRadius: 16,
                  spreadRadius: -2,
                  offset: const Offset(0, 6),
                ),
                BoxShadow(
                  color: const Color(0xFF0E0905)
                      .withValues(alpha: 0.16 * alpha),
                  blurRadius: 4,
                  offset: const Offset(0, 1.5),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BistreRadius.card,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: EdgeInsetsDirectional.fromSTEB(
                      compact ? 9 : 11,
                      compact ? 5.5 : 6.5,
                      compact ? 11 : 14,
                      compact ? 5.5 : 6.5,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (hasChapter) ...[
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BistreRadius.chip,
                              border: Border.all(color: badgeBorder),
                            ),
                            child: Padding(
                              padding: EdgeInsetsDirectional.symmetric(
                                horizontal: compact ? 5.5 : 6.5,
                                vertical: 2.0,
                              ),
                              child: Text(
                                chapterTag,
                                textDirection: TextDirection.ltr,
                                style: TextStyle(
                                  fontFamily: 'Inter',
                                  fontSize: compact ? 9.8 : 10.6,
                                  fontWeight: FontWeight.w700,
                                  height: 1.1,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: badgeInk,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(width: compact ? 7 : 9),
                        ],
                        Flexible(
                          child: Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            textDirection: TextDirection.ltr,
                            style: TextStyle(
                              fontFamily: 'Inter',
                              fontSize: compact ? 11.0 : 12.2,
                              fontWeight: FontWeight.w500,
                              height: 1.2,
                              letterSpacing: -0.1,
                              color: ink,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (hasChapter)
                    SizedBox(
                      height: 2.2,
                      width: double.infinity,
                      child: ColoredBox(
                        color: railTrack,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: barProgress.clamp(0.0, 1.0),
                            heightFactor: 1.0,
                            child: ColoredBox(color: railFill),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
