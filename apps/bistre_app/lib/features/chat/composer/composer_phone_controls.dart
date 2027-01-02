import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show CriticallyDampedMotionDriver;
import '../../../design/motion/folio_presence.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_action_buttons.dart';

export 'composer_action_buttons.dart';

/// Inherited scope exposing the enclosing composer sheet's [GlobalKey] so
/// popovers anchor vertically above the composer's top edge.
class ComposerPopoverAnchorScope extends InheritedWidget {
  const ComposerPopoverAnchorScope({
    super.key,
    required this.sheetKey,
    required super.child,
  });

  final GlobalKey sheetKey;

  static BuildContext? maybeOf(BuildContext context) {
    final scope = context
        .getInheritedWidgetOfExactType<ComposerPopoverAnchorScope>();
    final ctx = scope?.sheetKey.currentContext;
    return ctx != null && ctx.mounted ? ctx : null;
  }

  @override
  bool updateShouldNotify(ComposerPopoverAnchorScope oldWidget) =>
      sheetKey != oldWidget.sheetKey;
}

/// Inlaid architectural drafting tray for [FolioComposer]: carved into the
/// canvas at rest, rising smoothly into a tactile lifted cardstock deck on
/// pointer hover or keyboard focus, and settling back recessed when idle.
Widget bistreComposerSheet(
  BistreThemeData theme, {
  Key? key,
  required bool focused,
  bool reduceMotionOverride = false,
  required Widget child,
}) => BistreComposerDeck(
  key: key,
  theme: theme,
  focused: focused,
  reduceMotionOverride: reduceMotionOverride,
  child: child,
);

/// Stateful carved-in-at-rest -> popped-out-on-hover/focus composer housing.
/// Keeps [child] in a single stable slot so hovering never disturbs IME focus.
class BistreComposerDeck extends StatefulWidget {
  const BistreComposerDeck({
    super.key,
    required this.theme,
    required this.focused,
    required this.child,
    this.reduceMotionOverride = false,
  });

  final BistreThemeData theme;
  final bool focused;
  final bool reduceMotionOverride;
  final Widget child;

  @override
  State<BistreComposerDeck> createState() => _BistreComposerDeckState();
}

class _BistreComposerDeckState extends State<BistreComposerDeck>
    with SingleTickerProviderStateMixin {
  static final SpringDescription _kLiftSpring =
      CriticallyDampedMotionDriver.springForDuration(BistreMotion.open);
  static final SpringDescription _kSettleSpring =
      CriticallyDampedMotionDriver.springForDuration(BistreMotion.close);

  bool _hovered = false;
  late final CriticallyDampedMotionDriver _driver =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: widget.focused ? 1.0 : 0.0,
        openSpring: _kLiftSpring,
        closeSpring: _kSettleSpring,
      );

  bool get _lifted => _hovered || widget.focused;

  bool _snap(BuildContext context) =>
      widget.theme.reducedEffects ||
      BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      );

  void _syncLift({bool? reduced}) {
    final target = _lifted ? 1.0 : 0.0;
    final snap = reduced ?? (mounted && _snap(context));
    if (snap) {
      _driver.snapTo(target);
      return;
    }
    _driver.animateTo(target, reduced: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_snap(context)) _driver.snapTo(_lifted ? 1.0 : 0.0);
  }

  @override
  void didUpdateWidget(covariant BistreComposerDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.theme.reducedEffects && _hovered) {
      _hovered = false;
    }
    if (oldWidget.focused != widget.focused ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride ||
        oldWidget.theme.reducedEffects != widget.theme.reducedEffects) {
      _syncLift();
    }
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  void _setHovered(bool next) {
    if (_hovered == next) return;
    _hovered = next;
    _syncLift();
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final clippedChild = ClipRRect(
      borderRadius: BistreRadius.sheet,
      child: widget.child,
    );
    if (theme.reducedEffects) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BistreRadius.sheet,
          border: Border.all(
            color: widget.focused ? theme.borderControl : theme.borderHairline,
            width: widget.focused ? 1.5 : 1.0,
          ),
        ),
        child: clippedChild,
      );
    }

    final recessedFill = folioRecessedFill(theme, host: theme.bgCanvas);
    final liftedFill = theme.bgElevated;
    final idleBorder = folioBorderColor(theme);
    final hoverBorder = BistreHsv.blendOver(
      theme.accentBrass.withValues(alpha: theme.isDark ? 0.34 : 0.24),
      idleBorder,
    );
    final dark = theme.isDark;
    final shadowTint = dark ? theme.scrim : theme.inkPrimary;

    return MouseRegion(
      opaque: false,
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: AnimatedBuilder(
        animation: _driver.animation,
        child: clippedChild,
        builder: (_, stableChild) {
          final t = _driver.value.clamp(0.0, 1.0);
          final carvedDepth = (1.0 - t).clamp(0.0, 1.0);
          final activeBorder = widget.focused
              ? theme.accentWax
              : Color.lerp(idleBorder, hoverBorder, t)!;
          final shadows = t <= 0.01 && !widget.focused
              ? null
              : <BoxShadow>[
                  if (t > 0.01) ...[
                    BoxShadow(
                      color: shadowTint.withValues(
                        alpha: (dark ? 0.48 : 0.11) * t,
                      ),
                      blurRadius: 3.0 * t,
                      offset: Offset(0, 1.5 * t),
                    ),
                    BoxShadow(
                      color: shadowTint.withValues(
                        alpha: (dark ? 0.42 : 0.095) * t,
                      ),
                      blurRadius: (dark ? 18.0 : 16.0) * t,
                      spreadRadius: -2.0 * t,
                      offset: Offset(0, (dark ? 8.0 : 7.0) * t),
                    ),
                  ],
                  if (widget.focused)
                    BoxShadow(
                      color: theme.accentBrass.withValues(
                        alpha: (dark ? 0.38 : 0.26) * math.max(t, 0.35),
                      ),
                      spreadRadius: 1.5,
                    ),
                ];

          final reduceMotion = _snap(context);
          return Transform.translate(
            offset: reduceMotion ? Offset.zero : Offset(0, -1.5 * t),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.sheet,
                boxShadow: shadows,
              ),
              child: CustomPaint(
                painter: _ComposerDeckBasePainter(
                  isDark: dark,
                  recessedFill: recessedFill,
                  liftedFill: liftedFill,
                  accent: theme.accentBrass,
                  lift: t,
                  carvedDepth: carvedDepth,
                ),
                foregroundPainter: _ComposerDeckRimPainter(
                  isDark: dark,
                  borderColor: activeBorder,
                  accent: theme.accentBrass,
                  surface: liftedFill,
                  lift: t,
                  carvedDepth: carvedDepth,
                ),
                child: stableChild,
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ComposerDeckBasePainter extends CustomPainter {
  _ComposerDeckBasePainter({
    required this.isDark,
    required this.recessedFill,
    required this.liftedFill,
    required this.accent,
    required this.lift,
    required this.carvedDepth,
  }) : super(repaint: FolioCarvedShaderRegistry.readyRevision);

  final bool isDark;
  final Color recessedFill;
  final Color liftedFill;
  final Color accent;
  final double lift;
  final double carvedDepth;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rr = BistreRadius.sheet.toRRect(rect);

    // Subtle specular lower catch-lip when carved into the canvas.
    if (carvedDepth > 0.02) {
      final lipColor = isDark
          ? Color.lerp(
              accent,
              const Color(0xFFFFF4E0),
              0.45,
            )!.withValues(alpha: 0.14 * carvedDepth)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.86 * carvedDepth);
      canvas.drawRRect(
        rr.shift(const Offset(0, 0.9)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.95
          ..color = lipColor,
      );
    }

    final base = Color.lerp(recessedFill, liftedFill, lift)!;
    final carvedTop = isDark
        ? recessedFill
        : BistreHsv.shiftOklchLightness(recessedFill, -0.022);
    final carvedBot = BistreHsv.shiftOklchLightness(
      recessedFill,
      isDark ? 0.024 : 0.016,
    );
    final liftedTop = BistreHsv.shiftOklchLightness(
      liftedFill,
      isDark ? 0.036 : 0.016,
    );
    final liftedBot = BistreHsv.shiftOklchLightness(
      liftedFill,
      isDark ? -0.026 : -0.018,
    );
    final topColor = Color.lerp(carvedTop, liftedTop, lift)!;
    final bottomColor = Color.lerp(carvedBot, liftedBot, lift)!;

    final program = carvedDepth > 0.02
        ? FolioCarvedShaderRegistry.maybeProgram()
        : null;
    if (program != null) {
      final shadowTone = isDark
          ? const Color(0xFF15120F)
          : BistreHsv.shiftOklchLightness(recessedFill, -0.45);
      final shadowAlpha = (isDark ? 0.36 : 0.14) * carvedDepth;
      final lipTone = isDark
          ? Color.lerp(accent, const Color(0xFFFFF4E0), 0.45)!
          : const Color(0xFFFFFFFF);
      final lipAlpha = (isDark ? 0.16 : 0.55) * carvedDepth;
      final shader = program.fragmentShader()
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, rr.tlRadiusX)
        ..setFloat(3, carvedDepth)
        ..setFloat(4, topColor.r)
        ..setFloat(5, topColor.g)
        ..setFloat(6, topColor.b)
        ..setFloat(7, 1.0)
        ..setFloat(8, bottomColor.r)
        ..setFloat(9, bottomColor.g)
        ..setFloat(10, bottomColor.b)
        ..setFloat(11, 1.0)
        ..setFloat(12, shadowTone.r)
        ..setFloat(13, shadowTone.g)
        ..setFloat(14, shadowTone.b)
        ..setFloat(15, shadowAlpha.clamp(0.0, 0.85))
        ..setFloat(16, lipTone.r)
        ..setFloat(17, lipTone.g)
        ..setFloat(18, lipTone.b)
        ..setFloat(19, lipAlpha);
      try {
        canvas.drawRect(rect, Paint()..shader = shader);
      } finally {
        shader.dispose();
      }
      return;
    }

    canvas.drawRRect(
      rr,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[topColor, base, bottomColor],
          stops: const <double>[0.0, 0.34, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_ComposerDeckBasePainter old) =>
      old.isDark != isDark ||
      old.recessedFill != recessedFill ||
      old.liftedFill != liftedFill ||
      old.accent != accent ||
      old.lift != lift ||
      old.carvedDepth != carvedDepth;
}

class _ComposerDeckRimPainter extends CustomPainter {
  _ComposerDeckRimPainter({
    required this.isDark,
    required this.borderColor,
    required this.accent,
    required this.surface,
    required this.lift,
    required this.carvedDepth,
  }) : super(repaint: FolioCarvedShaderRegistry.readyRevision);

  final bool isDark;
  final Color borderColor;
  final Color accent;
  final Color surface;
  final double lift;
  final double carvedDepth;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rr = BistreRadius.sheet.toRRect(rect);

    // Analytical carved inner shadow fallback when shader isn't loaded yet.
    final usingShader =
        carvedDepth > 0.02 && FolioCarvedShaderRegistry.maybeProgram() != null;
    if (!usingShader && carvedDepth > 0.02) {
      final shadowTone = isDark
          ? const Color(0xFF15120F)
          : const Color(0xFF2E1E10);
      final topAlpha = (isDark ? 0.24 : 0.11) * carvedDepth;
      final sideAlpha = topAlpha * 0.45;
      final topBandH = math.min(size.height * 0.38, 8.5 * carvedDepth);
      final sideBandW = math.min(size.width * 0.12, 5.0 * carvedDepth);
      canvas.save();
      canvas.clipRRect(rr);
      final topRect = Rect.fromLTWH(0, 0, size.width, topBandH);
      canvas.drawRect(
        topRect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              shadowTone.withValues(alpha: topAlpha),
              shadowTone.withValues(alpha: topAlpha * 0.35),
              shadowTone.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.36, 1.0],
          ).createShader(topRect),
      );
      if (sideBandW > 0.5) {
        final leftRect = Rect.fromLTWH(0, 0, sideBandW, size.height);
        final rightRect = Rect.fromLTWH(
          size.width - sideBandW,
          0,
          sideBandW,
          size.height,
        );
        canvas
          ..drawRect(
            leftRect,
            Paint()
              ..shader = ui.Gradient.linear(
                Offset(leftRect.left, 0),
                Offset(leftRect.right, 0),
                <Color>[
                  shadowTone.withValues(alpha: sideAlpha),
                  shadowTone.withValues(alpha: 0.0),
                ],
              ),
          )
          ..drawRect(
            rightRect,
            Paint()
              ..shader = ui.Gradient.linear(
                Offset(rightRect.right, 0),
                Offset(rightRect.left, 0),
                <Color>[
                  shadowTone.withValues(alpha: sideAlpha),
                  shadowTone.withValues(alpha: 0.0),
                ],
              ),
          );
      }
      canvas.restore();
    }

    // Smoothly morph outer bevel from carved inset rim to lifted cardstock catchlight.
    final carvedTop = isDark
        ? const Color(0xFF15120E).withValues(alpha: 0.72)
        : BistreHsv.shiftOklchLightness(borderColor, -0.14);
    final carvedBot = isDark
        ? Color.lerp(
            accent,
            const Color(0xFFFFF4E0),
            0.45,
          )!.withValues(alpha: 0.20)
        : Color.lerp(borderColor, const Color(0xFFFFFFFF), 0.52)!;
    final liftedTop = isDark
        ? Color.lerp(
            accent,
            const Color(0xFFFFF4E0),
            0.52,
          )!.withValues(alpha: 0.30)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.90);
    final liftedBot = isDark
        ? BistreHsv.shiftOklchLightness(surface, -0.06).withValues(alpha: 0.58)
        : BistreHsv.shiftOklchLightness(surface, -0.34).withValues(alpha: 0.36);

    final topEdge = Color.lerp(carvedTop, liftedTop, lift)!;
    final botEdge = Color.lerp(carvedBot, liftedBot, lift)!;
    canvas.drawRRect(
      rr.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[topEdge, borderColor, botEdge],
          stops: const <double>[0.0, 0.42, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_ComposerDeckRimPainter old) =>
      old.isDark != isDark ||
      old.borderColor != borderColor ||
      old.accent != accent ||
      old.surface != surface ||
      old.lift != lift ||
      old.carvedDepth != carvedDepth;
}

/// Warm tonal fill blended over `bgElevated` for active composer pills and rows.
Color bistreComposerTonalFill(
  BistreThemeData theme,
  Color accent, {
  Color? reducedFallback,
}) => theme.reducedEffects
    ? (reducedFallback ?? theme.hoverTint)
    : BistreHsv.blendOver(
        accent.withValues(alpha: theme.isDark ? 0.16 : 0.10),
        theme.bgElevated,
      );

/// Shared animated pill chrome for composer toolbar triggers and popover rows,
/// snapping in 0 ms under reduced motion.
Widget buildComposerInteractivePill(
  BistreThemeData theme, {
  required bool open,
  required bool hovered,
  required bool reducedMotion,
  required Color accent,
  Color? restFill,
  Color? restBorder,
  Color? hoverBorder,
  bool bordered = true,
  required Widget child,
}) {
  final openFill = bistreComposerTonalFill(
    theme,
    accent,
    reducedFallback: bordered ? theme.bgSurface : theme.hoverTint,
  );
  final border = !bordered
      ? null
      : open
      ? (theme.reducedEffects ? theme.borderControl : accent)
      : hovered
      ? (theme.reducedEffects
            ? theme.borderControl
            : (hoverBorder ?? theme.borderHairline))
      : restBorder;
  final dec = BoxDecoration(
    color: open ? openFill : (hovered ? theme.hoverTint : restFill),
    borderRadius: BistreRadius.chip,
    border: border == null ? null : Border.all(color: border),
  );
  return reducedMotion
      ? DecoratedBox(decoration: dec, child: child)
      : EaseDecoration(decoration: dec, child: child);
}

/// Desktop composer trailing actions: icon-only Mic, icon-only Live voice, and circular
/// Send/Stop CTA that morphs smoothly between idle, ready (`accentWax`), and stop (`statusErr`).
class ComposerDesktopTrailingActions extends StatelessWidget {
  const ComposerDesktopTrailingActions({
    super.key,
    required this.textController,
    this.hasTextListenable,
    this.submittingListenable,
    required this.hasAttachments,
    this.pendingQueueCount = 0,
    required this.streaming,
    required this.dictating,
    required this.canDictate,
    required this.canCaptureMic,
    required this.liveVoiceActive,
    required this.onSend,
    required this.onSteerNow,
    required this.onStop,
    required this.onDictate,
    required this.onToggleLive,
    this.compact = false,
    this.reduceMotionOverride = false,
  });

  final TextEditingController textController;
  final ValueListenable<bool>? hasTextListenable;
  final ValueListenable<bool>? submittingListenable;
  final int pendingQueueCount;
  final bool hasAttachments,
      streaming,
      dictating,
      canDictate,
      canCaptureMic,
      liveVoiceActive,
      compact,
      reduceMotionOverride;
  final VoidCallback onSend, onSteerNow, onStop, onDictate, onToggleLive;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    if (hasTextListenable case final listenable?) {
      return ValueListenableBuilder<bool>(
        valueListenable: listenable,
        builder: (context, hasText, _) =>
            _buildWithSubmitting(context, l10n, hasText),
      );
    }
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: textController,
      builder: (context, value, _) =>
          _buildWithSubmitting(context, l10n, value.text.trim().isNotEmpty),
    );
  }

  Widget _buildWithSubmitting(
    BuildContext context,
    BistreLocalizationController l10n,
    bool hasText,
  ) {
    if (submittingListenable case final listenable?) {
      return ValueListenableBuilder<bool>(
        valueListenable: listenable,
        builder: (context, submitting, _) =>
            _buildActions(context, l10n, hasText, submitting: submitting),
      );
    }
    return _buildActions(context, l10n, hasText, submitting: false);
  }

  Widget _buildActions(
    BuildContext context,
    BistreLocalizationController l10n,
    bool hasText, {
    required bool submitting,
  }) {
    final theme = BistreTheme.of(context);
    final ready = hasText || hasAttachments;
    final cta = ComposerCircleAction(
      key: ValueKey(streaming ? 'composer_stop' : 'composer_send'),
      icon: streaming ? BistreUiIcon.stop : BistreUiIcon.send,
      primary: !streaming && ready && !submitting,
      muted: !streaming && (!ready || submitting),
      danger: streaming,
      reduceMotionOverride: reduceMotionOverride,
      size: 32,
      iconSize: streaming ? 13 : 15,
      semanticsLabel: l10n.t(
        streaming ? L10nKey.chatActionStop : L10nKey.shellComposerSend,
      ),
      onPressed: streaming ? onStop : (submitting ? null : onSend),
    );
    if (streaming) {
      return bistreWrap(
        [
          if (pendingQueueCount > 0)
            bistrePanel(
              bistreComposerTonalFill(theme, theme.statusWarn),
              radius: BistreRadius.chip,
              padding: BistreSpacing.xy(7, 4),
              child: bistreRow([
                BistreUiIcon.queue.glyph(12, theme.statusWarn),
                InkText.caption(
                  '$pendingQueueCount',
                  key: const Key('composer_steering_queue_count'),
                  color: theme.statusWarn,
                  fontWeight: FontWeight.w600,
                  tabularFigures: true,
                  singleLine: true,
                  textDirection: TextDirection.ltr,
                ),
              ], spacing: 4),
            ),
          FolioPresence(
            visible: ready,
            exitDuration: BistreMotion.micro,
            beginScale: 0.94,
            reduceMotionOverride: reduceMotionOverride,
            child: bistreWrap(
              [
                ComposerCircleAction(
                  key: const ValueKey('composer_queue'),
                  icon: BistreUiIcon.queue,
                  reduceMotionOverride: reduceMotionOverride,
                  size: 32,
                  iconSize: 15,
                  semanticsLabel: l10n.t(L10nKey.composerQueueAction),
                  onPressed: submitting ? null : onSend,
                ),
                EngravedButton(
                  key: const ValueKey('composer_steer_now'),
                  label: l10n.t(L10nKey.composerSteerNowAction),
                  primary: true,
                  compact: true,
                  onPressed: submitting ? null : onSteerNow,
                ),
              ],
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              center: true,
            ),
          ),
          cta,
        ],
        spacing: 6,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        center: true,
      );
    }
    return bistreRow([
      if (canDictate)
        composerVoiceIconButton(
          context,
          BistreUiIcon.mic,
          dictating,
          L10nKey.composerVoiceDictate,
          onDictate,
          compact: compact,
        ),
      if (canCaptureMic)
        composerVoiceIconButton(
          context,
          BistreUiIcon.audioLines,
          liveVoiceActive,
          L10nKey.composerLiveVoicePill,
          onToggleLive,
          compact: compact,
        ),
      cta,
    ], spacing: compact ? 0 : 4);
  }
}
