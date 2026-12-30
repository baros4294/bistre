import 'dart:math' as math;

import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_tokens.dart';

enum ShowcaseGlyph {
  plus,
  send,
  mic,
  chevronRight,
  chevronDown,
  search,
  branch,
  check,
  sidebar,
  trash,
  terminal,
  back,
}

/// Pure `widgets.dart` geometric glyph painter with finite-size guards.
class ShowcaseIcon extends StatelessWidget {
  const ShowcaseIcon(
    this.glyph, {
    super.key,
    required this.color,
    this.size = 16.0,
    this.strokeWidth = 1.6,
  });

  final ShowcaseGlyph glyph;
  final Color color;
  final double size;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(painter: _GlyphPainter(glyph, color, strokeWidth)),
  );
}

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph, this.color, this.strokeWidth);

  final ShowcaseGlyph glyph;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.isFinite) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final h = size.height;
    switch (glyph) {
      case ShowcaseGlyph.plus:
        canvas.drawLine(
          Offset(w * 0.5, h * 0.2),
          Offset(w * 0.5, h * 0.8),
          paint,
        );
        canvas.drawLine(
          Offset(w * 0.2, h * 0.5),
          Offset(w * 0.8, h * 0.5),
          paint,
        );
      case ShowcaseGlyph.send:
        final p = Path()
          ..moveTo(w * 0.5, h * 0.82)
          ..lineTo(w * 0.5, h * 0.22)
          ..moveTo(w * 0.25, h * 0.45)
          ..lineTo(w * 0.5, h * 0.2)
          ..lineTo(w * 0.75, h * 0.45);
        canvas.drawPath(p, paint);
      case ShowcaseGlyph.mic:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.36, h * 0.14, w * 0.28, h * 0.44),
            Radius.circular(w * 0.14),
          ),
          paint,
        );
        final arc = Path()
          ..addArc(
            Rect.fromLTWH(w * 0.22, h * 0.28, w * 0.56, h * 0.44),
            0,
            math.pi,
          );
        canvas.drawPath(arc, paint);
        canvas.drawLine(
          Offset(w * 0.5, h * 0.72),
          Offset(w * 0.5, h * 0.88),
          paint,
        );
      case ShowcaseGlyph.chevronRight:
        final p = Path()
          ..moveTo(w * 0.36, h * 0.22)
          ..lineTo(w * 0.66, h * 0.5)
          ..lineTo(w * 0.36, h * 0.78);
        canvas.drawPath(p, paint);
      case ShowcaseGlyph.chevronDown:
        final p = Path()
          ..moveTo(w * 0.22, h * 0.36)
          ..lineTo(w * 0.5, h * 0.66)
          ..lineTo(w * 0.78, h * 0.36);
        canvas.drawPath(p, paint);
      case ShowcaseGlyph.search:
        canvas.drawCircle(Offset(w * 0.44, h * 0.44), w * 0.26, paint);
        canvas.drawLine(
          Offset(w * 0.63, h * 0.63),
          Offset(w * 0.84, h * 0.84),
          paint,
        );
      case ShowcaseGlyph.branch:
        canvas.drawCircle(Offset(w * 0.3, h * 0.22), w * 0.1, paint);
        canvas.drawCircle(Offset(w * 0.3, h * 0.78), w * 0.1, paint);
        canvas.drawCircle(Offset(w * 0.72, h * 0.42), w * 0.1, paint);
        canvas.drawLine(
          Offset(w * 0.3, h * 0.32),
          Offset(w * 0.3, h * 0.68),
          paint,
        );
        final curve = Path()
          ..moveTo(w * 0.3, h * 0.68)
          ..cubicTo(w * 0.3, h * 0.52, w * 0.72, h * 0.62, w * 0.72, h * 0.52);
        canvas.drawPath(curve, paint);
      case ShowcaseGlyph.check:
        final p = Path()
          ..moveTo(w * 0.2, h * 0.52)
          ..lineTo(w * 0.42, h * 0.74)
          ..lineTo(w * 0.82, h * 0.28);
        canvas.drawPath(p, paint);
      case ShowcaseGlyph.sidebar:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.14, h * 0.18, w * 0.72, h * 0.64),
            Radius.circular(w * 0.1),
          ),
          paint,
        );
        canvas.drawLine(
          Offset(w * 0.38, h * 0.18),
          Offset(w * 0.38, h * 0.82),
          paint,
        );
      case ShowcaseGlyph.trash:
        canvas.drawLine(
          Offset(w * 0.18, h * 0.28),
          Offset(w * 0.82, h * 0.28),
          paint,
        );
        canvas.drawLine(
          Offset(w * 0.38, h * 0.16),
          Offset(w * 0.62, h * 0.16),
          paint,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(w * 0.26, h * 0.28, w * 0.48, h * 0.56),
            Radius.circular(w * 0.08),
          ),
          paint,
        );
      case ShowcaseGlyph.terminal:
        final p = Path()
          ..moveTo(w * 0.2, h * 0.3)
          ..lineTo(w * 0.44, h * 0.5)
          ..lineTo(w * 0.2, h * 0.7);
        canvas.drawPath(p, paint);
        canvas.drawLine(
          Offset(w * 0.52, h * 0.7),
          Offset(w * 0.8, h * 0.7),
          paint,
        );
      case ShowcaseGlyph.back:
        final p = Path()
          ..moveTo(w * 0.64, h * 0.22)
          ..lineTo(w * 0.34, h * 0.5)
          ..lineTo(w * 0.64, h * 0.78);
        canvas.drawPath(p, paint);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}

/// Text widget locked strictly to [ShowcaseBaselineFonts] roles.
class ShowcaseText extends StatelessWidget {
  const ShowcaseText(
    this.text, {
    super.key,
    required this.theme,
    required this.role,
    this.color,
    this.fontWeight,
    this.tabular = false,
    this.maxLines,
    this.overflow,
    this.textAlign,
  });

  final String text;
  final BistreThemeData theme;
  final InkTextRole role;
  final Color? color;
  final FontWeight? fontWeight;
  final bool tabular;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: maxLines,
    overflow: overflow,
    textAlign: textAlign,
    style: ShowcaseBaselineFonts.style(
      theme,
      role,
      color: color,
      fontWeight: fontWeight,
      tabular: tabular,
    ),
  );
}

/// Mini tabular context ring used inside aligned composer action bars.
class ShowcaseContextRing extends StatelessWidget {
  const ShowcaseContextRing({
    super.key,
    required this.palette,
    required this.fraction,
    this.size = 18.0,
  });

  final ShowcasePalette palette;
  final double fraction;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(
      painter: _RingPainter(
        track: palette.theme.contextRingTrack,
        fill: palette.ochreThread,
        fraction: fraction,
      ),
    ),
  );
}

class _RingPainter extends CustomPainter {
  const _RingPainter({
    required this.track,
    required this.fill,
    required this.fraction,
  });

  final Color track;
  final Color fill;
  final double fraction;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.isFinite) return;
    final rect = Offset.zero & size;
    final inset = rect.deflate(2.0);
    canvas.drawArc(
      inset,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );
    canvas.drawArc(
      inset,
      -math.pi / 2,
      math.pi * 2 * fraction.clamp(0.0, 1.0),
      false,
      Paint()
        ..color = fill
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_RingPainter oldDelegate) =>
      oldDelegate.track != track ||
      oldDelegate.fill != fill ||
      oldDelegate.fraction != fraction;
}

/// Shared key prefix for automated action-bar vertical center alignment assertions.
Key actionBarItemKey(String scope, String id) =>
    ValueKey<String>('action_bar:$scope:$id');

/// Shared key prefix for automated mobile touch target (`>= 44 dp`) assertions.
Key touchTargetKey(String scope, String id) =>
    ValueKey<String>('touch_target:$scope:$id');

/// Shared key prefix for uniform dropdown right-edge and width assertions.
Key dropdownControlKey(String id) => ValueKey<String>('settings_dropdown:$id');

/// Borderless sculpted container with subtle 1 px top specular catch-light (Kiln & Stone).
class SpecularPlane extends StatelessWidget {
  const SpecularPlane({
    super.key,
    required this.fill,
    required this.rimColor,
    required this.child,
    this.radius = BistreRadius.r14,
    this.padding,
    this.shadows = const <BoxShadow>[],
  });

  final Color fill;
  final Color rimColor;
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final List<BoxShadow> shadows;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: fill,
      borderRadius: BorderRadius.all(Radius.circular(radius)),
      boxShadow: shadows,
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.all(Radius.circular(radius)),
      child: Stack(
        children: <Widget>[
          if (padding != null)
            Padding(padding: padding!, child: child)
          else
            child,
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 1,
            child: ColoredBox(color: rimColor),
          ),
        ],
      ),
    ),
  );
}

/// Carved recessed well with inner top shadow and crisp 1 px bottom catch-light.
class RecessedWell extends StatelessWidget {
  const RecessedWell({
    super.key,
    required this.fill,
    required this.shadowTop,
    required this.bottomCatchLight,
    required this.child,
    this.radius = BistreRadius.r14,
    this.padding,
    this.focusRingColor,
  });

  final Color fill;
  final Color shadowTop;
  final Color bottomCatchLight;
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final Color? focusRingColor;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: fill,
      borderRadius: BorderRadius.all(Radius.circular(radius)),
      border: focusRingColor == null
          ? null
          : Border.all(color: focusRingColor!, width: 2.0),
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.all(
        Radius.circular(
          focusRingColor == null ? radius : math.max(4.0, radius - 2.0),
        ),
      ),
      child: Stack(
        children: <Widget>[
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 8,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[shadowTop, shadowTop.withValues(alpha: 0.0)],
                ),
              ),
            ),
          ),
          if (padding != null)
            Padding(padding: padding!, child: child)
          else
            child,
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: 1,
            child: ColoredBox(color: bottomCatchLight),
          ),
        ],
      ),
    ),
  );
}

/// Aligned composer action bar shared across concepts (`<= 1.5 dp` vertical center delta).
class ShowcaseActionBar extends StatelessWidget {
  const ShowcaseActionBar({
    super.key,
    required this.scope,
    required this.palette,
    required this.modelLabel,
    required this.contextPercent,
    this.mobile = false,
    this.extraTag,
  });

  final String scope;
  final ShowcasePalette palette;
  final String modelLabel;
  final double contextPercent;
  final bool mobile;
  final String? extraTag;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    final controlHeight = mobile ? 44.0 : 32.0;
    final gap = mobile ? 4.0 : 8.0;
    final pctLabel = '${(contextPercent * 100).round()}%';
    return Row(
      children: <Widget>[
        _actionSlot(
          key: actionBarItemKey(scope, 'add'),
          touchKey: mobile ? touchTargetKey(scope, 'add') : null,
          height: controlHeight,
          minWidth: controlHeight,
          child: ShowcaseIcon(ShowcaseGlyph.plus, color: t.inkSecondary),
        ),
        SizedBox(width: gap),
        Flexible(
          child: _actionSlot(
            key: actionBarItemKey(scope, 'model'),
            touchKey: mobile ? touchTargetKey(scope, 'model') : null,
            height: controlHeight,
            padding: EdgeInsetsDirectional.symmetric(
              horizontal: mobile ? 8 : 10,
            ),
            background: palette.tonalWash,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(
                  child: ShowcaseText(
                    modelLabel,
                    theme: t,
                    role: InkTextRole.labelStrong,
                    color: t.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 6),
                ShowcaseIcon(
                  ShowcaseGlyph.chevronDown,
                  color: t.inkMuted,
                  size: 14,
                ),
              ],
            ),
          ),
        ),
        if (extraTag != null) ...<Widget>[
          const SizedBox(width: 10),
          ShowcaseText(
            extraTag!,
            theme: t,
            role: InkTextRole.captionMeta,
            color: t.inkMuted,
            tabular: true,
          ),
        ],
        if (!mobile) const Spacer() else SizedBox(width: gap),
        _actionSlot(
          key: actionBarItemKey(scope, 'context'),
          height: controlHeight,
          padding: EdgeInsetsDirectional.symmetric(horizontal: mobile ? 6 : 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ShowcaseContextRing(palette: palette, fraction: contextPercent),
              if (!mobile) ...<Widget>[
                const SizedBox(width: 6),
                ShowcaseText(
                  pctLabel,
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkSecondary,
                  tabular: true,
                ),
              ],
            ],
          ),
        ),
        SizedBox(width: mobile ? 2 : 6),
        _actionSlot(
          key: actionBarItemKey(scope, 'mic'),
          touchKey: mobile ? touchTargetKey(scope, 'mic') : null,
          height: controlHeight,
          minWidth: controlHeight,
          child: ShowcaseIcon(ShowcaseGlyph.mic, color: t.inkSecondary),
        ),
        SizedBox(width: gap),
        _actionSlot(
          key: actionBarItemKey(scope, 'send'),
          touchKey: mobile ? touchTargetKey(scope, 'send') : null,
          height: controlHeight,
          minWidth: controlHeight,
          background: t.accentWax,
          child: ShowcaseIcon(ShowcaseGlyph.send, color: t.onAccentWax),
        ),
      ],
    );
  }

  Widget _actionSlot({
    required Key key,
    Key? touchKey,
    required double height,
    double minWidth = 0,
    EdgeInsetsGeometry? padding,
    Color? background,
    required Widget child,
  }) {
    final box = Container(
      key: key,
      height: height,
      constraints: BoxConstraints(minWidth: minWidth),
      padding: padding,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BistreRadius.control,
      ),
      alignment: AlignmentDirectional.center,
      child: child,
    );
    return touchKey == null ? box : SizedBox(key: touchKey, child: box);
  }
}
