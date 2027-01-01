/// Deterministic 60 fps visual-clue overlays for Bistre walkthrough captures:
/// 1. Architectural brass focus-spotlight corner brackets + micro-tag callout
///    anchored to any live widget's real `RenderBox` bounds.
/// 2. Sculpted physical 3D letterpress keycap HUD displaying live keyboard
///    shortcuts (`Ctrl + B`, `Ctrl + K`, `Esc`) with physical press-down motion.
///
/// Driven strictly via [DemoStageCueController.advanceFrame] with zero timers
/// and zero `saveLayer` calls. Completely invisible on Frame 0 and Frame Last.
library;

import 'dart:math' as math;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Deterministic 60 fps state controller for [DemoStageCueOverlay].
class DemoStageCueController extends ChangeNotifier {
  DemoStageCueController({
    this.spotlightFadeInFrames = 14,
    this.spotlightFadeOutFrames = 12,
    this.shortcutFadeInFrames = 10,
    this.shortcutFadeOutFrames = 12,
  });

  final int spotlightFadeInFrames;
  final int spotlightFadeOutFrames;
  final int shortcutFadeInFrames;
  final int shortcutFadeOutFrames;

  Rect? _spotlightRect;
  String _spotlightLabel = '';
  double _spotlightProgress = 0.0;
  bool _spotlightTargetVisible = false;
  double _spotlightPhase = 0.0;

  List<String> _shortcutKeys = const <String>[];
  String _shortcutAction = '';
  bool _shortcutPressed = false;
  double _shortcutPressAmount = 0.0;
  double _shortcutProgress = 0.0;
  bool _shortcutTargetVisible = false;

  Rect? get spotlightRect => _spotlightRect;
  String get spotlightLabel => _spotlightLabel;
  double get spotlightPhase => _spotlightPhase;
  bool get spotlightTargetVisible => _spotlightTargetVisible;

  double get spotlightOpacity {
    if (_spotlightProgress <= 0.0) return 0.0;
    if (_spotlightProgress >= 1.0) return 1.0;
    return _spotlightTargetVisible
        ? Curves.easeOutCubic.transform(_spotlightProgress)
        : Curves.easeInCubic.transform(_spotlightProgress);
  }

  List<String> get shortcutKeys => _shortcutKeys;
  String get shortcutAction => _shortcutAction;
  bool get shortcutPressed => _shortcutPressed;
  double get shortcutPressAmount => _shortcutPressAmount;
  bool get shortcutTargetVisible => _shortcutTargetVisible;

  double get shortcutOpacity {
    if (_shortcutProgress <= 0.0) return 0.0;
    if (_shortcutProgress >= 1.0) return 1.0;
    return _shortcutTargetVisible
        ? Curves.easeOutCubic.transform(_shortcutProgress)
        : Curves.easeInCubic.transform(_shortcutProgress);
  }

  /// True while either the spotlight or keycap HUD is visible on screen.
  bool get isVisible =>
      (_spotlightRect != null && _spotlightProgress > 0.001) ||
      (_shortcutKeys.isNotEmpty && _shortcutProgress > 0.001);

  /// True while any fade, pulse, or physical keycap press animation is active.
  bool get isAnimating {
    final spotFade =
        (_spotlightTargetVisible && _spotlightProgress < 1.0) ||
        (!_spotlightTargetVisible && _spotlightProgress > 0.0);
    final spotPulse = _spotlightTargetVisible && _spotlightRect != null;
    final keyFade =
        (_shortcutTargetVisible && _shortcutProgress < 1.0) ||
        (!_shortcutTargetVisible && _shortcutProgress > 0.0);
    final keyTarget = _shortcutPressed ? 1.0 : 0.0;
    final keyTravel = (_shortcutPressAmount - keyTarget).abs() > 0.005;
    return spotFade || spotPulse || keyFade || keyTravel;
  }

  /// Highlights [rect] with machined brass corner brackets and optional [label].
  void showSpotlight(Rect rect, {String label = ''}) {
    _spotlightRect = rect;
    _spotlightLabel = label;
    _spotlightTargetVisible = true;
    notifyListeners();
  }

  /// Updates the spotlight's live bounds without resetting its fade-in progress.
  void updateSpotlightRect(Rect rect) {
    if (_spotlightRect == rect) return;
    _spotlightRect = rect;
    notifyListeners();
  }

  /// Fades out the current spotlight bracket cleanly.
  void hideSpotlight() {
    if (!_spotlightTargetVisible && _spotlightProgress <= 0.0) return;
    _spotlightTargetVisible = false;
    notifyListeners();
  }

  /// Displays a sculpted 3D letterpress keycap combo (`['Ctrl', 'B']`) with
  /// optional [action] description and depressed state.
  void showShortcut(
    List<String> keys, {
    String action = '',
    bool pressed = false,
  }) {
    _shortcutKeys = List<String>.unmodifiable(keys);
    _shortcutAction = action;
    _shortcutPressed = pressed;
    _shortcutTargetVisible = keys.isNotEmpty;
    if (!_shortcutTargetVisible) {
      _shortcutProgress = 0.0;
      _shortcutPressAmount = 0.0;
    }
    notifyListeners();
  }

  /// Animates the visible 3D keycaps physically pressing down or releasing.
  void setShortcutPressed(bool pressed) {
    if (_shortcutPressed == pressed) return;
    _shortcutPressed = pressed;
    notifyListeners();
  }

  /// Fades out the 3D keycap HUD cleanly.
  void hideShortcut() {
    if (!_shortcutTargetVisible && _shortcutProgress <= 0.0) return;
    _shortcutPressed = false;
    _shortcutTargetVisible = false;
    notifyListeners();
  }

  /// Immediately clears both cues (used after fade-out completes).
  void clearNow() {
    _spotlightRect = null;
    _spotlightLabel = '';
    _spotlightProgress = 0.0;
    _spotlightTargetVisible = false;
    _shortcutKeys = const <String>[];
    _shortcutAction = '';
    _shortcutPressed = false;
    _shortcutPressAmount = 0.0;
    _shortcutProgress = 0.0;
    _shortcutTargetVisible = false;
    notifyListeners();
  }

  /// Advances deterministic 60 fps animation state by one frame (`1/60 s`).
  void advanceFrame() {
    var dirty = false;

    if (_spotlightTargetVisible) {
      _spotlightPhase = (_spotlightPhase + (1.0 / 60.0)) % 6.283185307179586;
      dirty = true;
      if (_spotlightProgress < 1.0) {
        final step = spotlightFadeInFrames > 0
            ? 1.0 / spotlightFadeInFrames
            : 1.0;
        _spotlightProgress = (_spotlightProgress + step).clamp(0.0, 1.0);
      }
    } else if (_spotlightProgress > 0.0) {
      final step = spotlightFadeOutFrames > 0
          ? 1.0 / spotlightFadeOutFrames
          : 1.0;
      _spotlightProgress = (_spotlightProgress - step).clamp(0.0, 1.0);
      if (_spotlightProgress <= 0.0) {
        _spotlightRect = null;
        _spotlightLabel = '';
      }
      dirty = true;
    }

    if (_shortcutTargetVisible) {
      if (_shortcutProgress < 1.0) {
        final step = shortcutFadeInFrames > 0
            ? 1.0 / shortcutFadeInFrames
            : 1.0;
        _shortcutProgress = (_shortcutProgress + step).clamp(0.0, 1.0);
        dirty = true;
      }
    } else if (_shortcutProgress > 0.0) {
      final step = shortcutFadeOutFrames > 0
          ? 1.0 / shortcutFadeOutFrames
          : 1.0;
      _shortcutProgress = (_shortcutProgress - step).clamp(0.0, 1.0);
      if (_shortcutProgress <= 0.0) {
        _shortcutKeys = const <String>[];
        _shortcutAction = '';
        _shortcutPressAmount = 0.0;
      }
      dirty = true;
    }

    final pressTarget = _shortcutPressed ? 1.0 : 0.0;
    if ((_shortcutPressAmount - pressTarget).abs() > 0.005) {
      // Crisp 3-frame mechanical depression, smooth 6-frame return.
      final delta = pressTarget > _shortcutPressAmount ? 0.36 : -0.18;
      _shortcutPressAmount = (_shortcutPressAmount + delta).clamp(0.0, 1.0);
      dirty = true;
    } else if (_shortcutPressAmount != pressTarget) {
      _shortcutPressAmount = pressTarget;
      dirty = true;
    }

    if (dirty) notifyListeners();
  }
}

/// Renders architectural brass focus callouts and sculpted 3D letterpress
/// keyboard-shortcut keycaps cleanly over the demo stage.
class DemoStageCueOverlay extends StatelessWidget {
  const DemoStageCueOverlay({
    required this.controller,
    required this.themeListenable,
    required this.resolveTheme,
    required this.child,
    this.compact = false,
    super.key,
  });

  final DemoStageCueController controller;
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
          Positioned.fill(
            child: IgnorePointer(
              child: ListenableBuilder(
                listenable: Listenable.merge(<Listenable>[
                  controller,
                  themeListenable,
                ]),
                builder: (ctx, _) {
                  if (!controller.isVisible) return const SizedBox.shrink();
                  final theme = resolveTheme();
                  final spotAlpha = controller.spotlightOpacity;
                  final spotRect = controller.spotlightRect;
                  final keyAlpha = controller.shortcutOpacity;
                  final keys = controller.shortcutKeys;
                  return LayoutBuilder(
                    builder: (_, constraints) {
                      final stage = constraints.biggest;
                      return Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          if (spotAlpha > 0.004 && spotRect != null)
                            _SpotlightCalloutLayer(
                              rect: spotRect,
                              label: controller.spotlightLabel,
                              alpha: spotAlpha,
                              phase: controller.spotlightPhase,
                              theme: theme,
                              stageSize: stage,
                              compact: compact,
                            ),
                          if (keyAlpha > 0.004 && keys.isNotEmpty)
                            PositionedDirectional(
                              end: compact ? 14.0 : 28.0,
                              bottom: compact ? 86.0 : 24.0,
                              child: _ShortcutKeycapHud(
                                keys: keys,
                                actionLabel: controller.shortcutAction,
                                alpha: keyAlpha,
                                pressAmount: controller.shortcutPressAmount,
                                theme: theme,
                                compact: compact,
                              ),
                            ),
                        ],
                      );
                    },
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

class _SpotlightCalloutLayer extends StatelessWidget {
  const _SpotlightCalloutLayer({
    required this.rect,
    required this.label,
    required this.alpha,
    required this.phase,
    required this.theme,
    required this.stageSize,
    required this.compact,
  });

  final Rect rect;
  final String label;
  final double alpha;
  final double phase;
  final BistreThemeData theme;
  final Size stageSize;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final expand = (1.0 - alpha) * 8.0;
    final pad = compact ? 5.0 : 6.0;
    final framed = rect.inflate(pad + expand);
    final clamped = Rect.fromLTRB(
      framed.left.clamp(6.0, math.max(6.0, stageSize.width - 6.0)),
      framed.top.clamp(6.0, math.max(6.0, stageSize.height - 6.0)),
      framed.right.clamp(6.0, math.max(6.0, stageSize.width - 6.0)),
      framed.bottom.clamp(6.0, math.max(6.0, stageSize.height - 6.0)),
    );

    final showAbove = clamped.top >= (compact ? 116.0 : 76.0);
    final tagTop = showAbove
        ? (clamped.top - (compact ? 30.0 : 32.0))
        : math.min(stageSize.height - 34.0, clamped.bottom + 7.0);
    final tagLeft = clamped.left
        .clamp(
          12.0,
          math.max(12.0, stageSize.width - (compact ? 210.0 : 250.0)),
        )
        .toDouble();

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Positioned.fill(
          child: CustomPaint(
            painter: _BrassSpotlightPainter(
              rect: clamped,
              alpha: alpha,
              phase: phase,
              isDark: theme.isDark,
            ),
          ),
        ),
        if (label.isNotEmpty)
          Positioned(
            left: tagLeft,
            top: tagTop,
            child: _SpotlightMicroTag(
              label: label,
              alpha: alpha,
              theme: theme,
              compact: compact,
            ),
          ),
      ],
    );
  }
}

class _BrassSpotlightPainter extends CustomPainter {
  const _BrassSpotlightPainter({
    required this.rect,
    required this.alpha,
    required this.phase,
    required this.isDark,
  });

  final Rect rect;
  final double alpha;
  final double phase;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty || rect.isEmpty) return;
    final pulse = 0.5 + 0.5 * math.sin(phase * 3.0);
    final brass = isDark ? const Color(0xFFE8BC7E) : const Color(0xFF9C6024);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(12.0));

    // Soft warm perimeter highlight glow (zero dark blackout, keeps signalstats smooth).
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.5
        ..color = brass.withValues(alpha: (0.14 + 0.08 * pulse) * alpha)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5.0),
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = brass.withValues(alpha: (0.34 + 0.12 * pulse) * alpha),
    );

    // Four machined architectural corner brackets framing the active control.
    final cornerLen = math.min(
      14.0,
      math.min(rect.width * 0.24, rect.height * 0.34),
    );
    if (cornerLen < 4.0) return;
    final bracketPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = brass.withValues(alpha: (0.86 + 0.12 * pulse) * alpha);

    final l = rect.left;
    final t = rect.top;
    final r = rect.right;
    final b = rect.bottom;
    final path = Path()
      // Top-left
      ..moveTo(l, t + cornerLen)
      ..lineTo(l, t)
      ..lineTo(l + cornerLen, t)
      // Top-right
      ..moveTo(r - cornerLen, t)
      ..lineTo(r, t)
      ..lineTo(r, t + cornerLen)
      // Bottom-right
      ..moveTo(r, b - cornerLen)
      ..lineTo(r, b)
      ..lineTo(r - cornerLen, b)
      // Bottom-left
      ..moveTo(l + cornerLen, b)
      ..lineTo(l, b)
      ..lineTo(l, b - cornerLen);
    canvas.drawPath(path, bracketPaint);
  }

  @override
  bool shouldRepaint(_BrassSpotlightPainter old) =>
      old.rect != rect ||
      old.alpha != alpha ||
      old.phase != phase ||
      old.isDark != isDark;
}

class _SpotlightMicroTag extends StatelessWidget {
  const _SpotlightMicroTag({
    required this.label,
    required this.alpha,
    required this.theme,
    required this.compact,
  });

  final String label;
  final double alpha;
  final BistreThemeData theme;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final bgTop = theme.isDark
        ? const Color(0xFF3A2E23)
        : const Color(0xFF2E2218);
    final bgBot = theme.isDark
        ? const Color(0xFF251D16)
        : const Color(0xFF1F160F);
    final border = const Color(0xFFE5B87B).withValues(alpha: 0.56 * alpha);
    final dot = const Color(0xFFE8BC7E).withValues(alpha: alpha);
    final ink = const Color(0xFFFAF3E8).withValues(alpha: alpha);
    return Transform.translate(
      offset: Offset(0, (1.0 - alpha) * 4.0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              bgTop.withValues(alpha: 0.94 * alpha),
              bgBot.withValues(alpha: 0.96 * alpha),
            ],
          ),
          borderRadius: BistreRadius.full,
          border: Border.all(color: border),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: const Color(0xFF0E0905).withValues(alpha: 0.24 * alpha),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Padding(
          padding: EdgeInsetsDirectional.symmetric(
            horizontal: compact ? 8 : 10,
            vertical: compact ? 3.5 : 4.5,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: <Widget>[
              DecoratedBox(
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                child: const SizedBox.square(dimension: 5.0),
              ),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: compact ? 10.2 : 11.0,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  letterSpacing: 0.1,
                  color: ink,
                  decoration: TextDecoration.none,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShortcutKeycapHud extends StatelessWidget {
  const _ShortcutKeycapHud({
    required this.keys,
    required this.actionLabel,
    required this.alpha,
    required this.pressAmount,
    required this.theme,
    required this.compact,
  });

  final List<String> keys;
  final String actionLabel;
  final double alpha;
  final double pressAmount;
  final BistreThemeData theme;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dy = (1.0 - alpha) * 8.0;
    final dark = theme.isDark;
    final trayTop = (dark ? const Color(0xFF332920) : const Color(0xFF2B2017))
        .withValues(alpha: 0.94 * alpha);
    final trayBot = (dark ? const Color(0xFF221B15) : const Color(0xFF1D150F))
        .withValues(alpha: 0.96 * alpha);
    final trayBorder = const Color(0xFFE5B87B).withValues(alpha: 0.45 * alpha);
    final plusColor = const Color(0xFFE5B87B).withValues(alpha: 0.85 * alpha);
    final actionInk = const Color(0xFFF6ECDC).withValues(alpha: 0.92 * alpha);

    return Transform.translate(
      offset: Offset(0, dy),
      child: Transform.scale(
        scale: 0.95 + 0.05 * alpha,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[trayTop, trayBot],
            ),
            borderRadius: BistreRadius.card,
            border: Border.all(color: trayBorder),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: const Color(0xFF0E0905).withValues(alpha: 0.30 * alpha),
                blurRadius: 16,
                spreadRadius: -2,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              compact ? 10 : 12,
              compact ? 7 : 8,
              compact ? 11 : 14,
              compact ? 8 : 10,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 7,
              children: <Widget>[
                for (var i = 0; i < keys.length; i++) ...[
                  if (i > 0)
                    Text(
                      '+',
                      textDirection: TextDirection.ltr,
                      style: TextStyle(
                        fontFamily: 'Inter',
                        fontSize: compact ? 11 : 12,
                        fontWeight: FontWeight.w600,
                        color: plusColor,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  _PhysicalLetterpressKeycap(
                    label: keys[i],
                    alpha: alpha,
                    pressAmount: pressAmount,
                    compact: compact,
                  ),
                ],
                if (actionLabel.isNotEmpty) ...[
                  const SizedBox(width: 2),
                  Text(
                    actionLabel,
                    maxLines: 1,
                    softWrap: false,
                    textDirection: TextDirection.ltr,
                    style: TextStyle(
                      fontFamily: 'Inter',
                      fontSize: compact ? 10.8 : 11.8,
                      fontWeight: FontWeight.w500,
                      height: 1.2,
                      color: actionInk,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PhysicalLetterpressKeycap extends StatelessWidget {
  const _PhysicalLetterpressKeycap({
    required this.label,
    required this.alpha,
    required this.pressAmount,
    required this.compact,
  });

  final String label;
  final double alpha;
  final double pressAmount;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final keyDrop = 2.2 * pressAmount;
    final plinthHeight = (2.8 - 2.2 * pressAmount).clamp(0.5, 2.8);
    final capTop = Color.lerp(
      const Color(0xFFFFFCF7),
      const Color(0xFFF6DEC0),
      pressAmount * 0.55,
    )!.withValues(alpha: alpha);
    final capBot = Color.lerp(
      const Color(0xFFEBE1D1),
      const Color(0xFFE0BE90),
      pressAmount * 0.55,
    )!.withValues(alpha: alpha);
    final plinthColor = Color.lerp(
      const Color(0xFFB5A087),
      const Color(0xFFA06B34),
      pressAmount * 0.7,
    )!.withValues(alpha: alpha);
    final border = Color.lerp(
      const Color(0xFFD0BFA8),
      const Color(0xFFE5B26E),
      pressAmount,
    )!.withValues(alpha: alpha);
    final ink = const Color(0xFF23180F).withValues(alpha: alpha);

    return Transform.translate(
      offset: Offset(0, keyDrop),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[capTop, capBot],
          ),
          borderRadius: BistreRadius.chip,
          border: Border.all(color: border),
          boxShadow: <BoxShadow>[
            BoxShadow(color: plinthColor, offset: Offset(0, plinthHeight)),
            BoxShadow(
              color: const Color(0xFF0E0905)
                  .withValues(alpha: (0.28 - 0.14 * pressAmount) * alpha),
              blurRadius: 4.0 - 2.0 * pressAmount,
              offset: Offset(0, plinthHeight + 1.2),
            ),
          ],
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: compact ? 24 : 28,
            minHeight: compact ? 22 : 25,
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.symmetric(
              horizontal: compact ? 6 : 8,
              vertical: compact ? 3 : 4,
            ),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: compact ? 10.5 : 11.5,
                  fontWeight: FontWeight.w700,
                  height: 1.1,
                  color: ink,
                  decoration: TextDecoration.none,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
