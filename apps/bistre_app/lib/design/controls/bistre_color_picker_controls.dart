import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_color_picker_painters.dart';
import 'bistre_focus_ring.dart';

/// Pure pointer normalization helper for color picker tracks (`0..1`, RTL-aware).
double colorPickerNormX(Offset local, double width, TextDirection dir) {
  final raw = (local.dx / width).clamp(0.0, 1.0);
  return dir == TextDirection.rtl ? 1.0 - raw : raw;
}

/// Inline WCAG and APCA Lc contrast readout (`tabular-nums`, LTR-pinned).
class BistreColorContrastLedger extends StatelessWidget {
  const BistreColorContrastLedger({
    super.key,
    required this.ratio,
    this.apcaLc,
    this.compact = false,
  });

  final double ratio;
  final double? apcaLc;
  final bool compact;

  (String, Color) _gradeAndTone(BistreThemeData theme) {
    if (ratio >= 7.0) return ('AAA', theme.statusOk);
    if (ratio >= 4.5) return ('AA', theme.statusOk);
    if (ratio >= 3.0) return ('AA+', theme.statusWarn);
    return ('<3:1', theme.statusErr);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final (grade, tone) = _gradeAndTone(theme);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: bistreWrap(
        [
          bistreDot(tone, compact ? 5 : 6),
          InkText.caption(
            '${ratio.toStringAsFixed(1)}:1',
            color: theme.inkSecondary,
            tabularFigures: true,
            singleLine: true,
          ),
          InkText.caption(
            grade,
            color: tone,
            fontWeight: FontWeight.w600,
            tabularFigures: true,
            singleLine: true,
          ),
          if (apcaLc != null)
            InkText.caption(
              'Lc ${apcaLc!.abs().round()}',
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
        ],
        spacing: compact ? 4 : 5,
        runSpacing: 2,
        center: true,
      ),
    );
  }
}

/// Unified 1D gradient slider for Hue and OKLCH Lightness with localized focus state.
class BistreColorLinearSlider extends StatefulWidget {
  const BistreColorLinearSlider({
    super.key,
    this.detectorKey,
    required this.semanticsLabel,
    required this.value,
    required this.max,
    required this.smallStep,
    required this.largeStep,
    required this.semanticStep,
    required this.barHeight,
    required this.desktopHitHeight,
    required this.formatValue,
    required this.bgPainter,
    required this.onValueChanged,
    required this.onPointerCancel,
    this.wrap = false,
    this.endValue,
  });

  final Key? detectorKey;
  final String semanticsLabel;
  final double value,
      max,
      smallStep,
      largeStep,
      semanticStep,
      barHeight,
      desktopHitHeight;
  final double? endValue;
  final bool wrap;
  final String Function(double v) formatValue;
  final CustomPainter bgPainter;
  final void Function(double value, {required bool coalesce, bool commit})
  onValueChanged;
  final VoidCallback onPointerCancel;

  @override
  State<BistreColorLinearSlider> createState() =>
      _BistreColorLinearSliderState();
}

class _BistreColorLinearSliderState extends State<BistreColorLinearSlider> {
  bool _focused = false;

  double _step(double delta) => widget.wrap
      ? (widget.value + delta) % widget.max
      : (widget.value + delta).clamp(0.0, widget.max);

  void _commit(double next) =>
      widget.onValueChanged(next, coalesce: false, commit: true);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    return Semantics(
      slider: true,
      label: widget.semanticsLabel,
      value: widget.formatValue(widget.value),
      increasedValue: widget.formatValue(_step(widget.semanticStep)),
      decreasedValue: widget.formatValue(_step(-widget.semanticStep)),
      onIncrease: () => _commit(_step(widget.semanticStep)),
      onDecrease: () => _commit(_step(-widget.semanticStep)),
      child: FocusableActionDetector(
        key: widget.detectorKey,
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowLeft): _LinearStepIntent(
            -1,
            false,
          ),
          SingleActivator(LogicalKeyboardKey.arrowRight): _LinearStepIntent(
            1,
            false,
          ),
          SingleActivator(LogicalKeyboardKey.pageDown): _LinearStepIntent(
            -1,
            true,
          ),
          SingleActivator(LogicalKeyboardKey.pageUp): _LinearStepIntent(
            1,
            true,
          ),
          SingleActivator(LogicalKeyboardKey.home): _LinearEdgeIntent(false),
          SingleActivator(LogicalKeyboardKey.end): _LinearEdgeIntent(true),
        },
        actions: <Type, Action<Intent>>{
          _LinearStepIntent: CallbackAction<_LinearStepIntent>(
            onInvoke: (intent) {
              final mag = intent.large ? widget.largeStep : widget.smallStep;
              final signed = intent.sign * mag;
              _commit(_step(dir == TextDirection.rtl ? -signed : signed));
              return null;
            },
          ),
          _LinearEdgeIntent: CallbackAction<_LinearEdgeIntent>(
            onInvoke: (intent) {
              _commit(intent.toEnd ? (widget.endValue ?? widget.max) : 0.0);
              return null;
            },
          ),
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final barSize = Size(constraints.maxWidth, widget.barHeight);
            return _PointerDragSurface(
              onPointer: (pos, {required coalesce, commit = false}) {
                if (barSize.width <= 0) return;
                widget.onValueChanged(
                  colorPickerNormX(pos, barSize.width, dir) * widget.max,
                  coalesce: coalesce,
                  commit: commit,
                );
              },
              onCancel: widget.onPointerCancel,
              child: AdaptiveTapTarget(
                child: SizedBox(
                  height: isTouchPlatform || isTouchViewport(context)
                      ? 48
                      : widget.desktopHitHeight,
                  child: _GradientTrack(
                    theme: theme,
                    radius: BistreRadius.pill,
                    focused: _focused,
                    size: barSize,
                    bg: widget.bgPainter,
                    fg: LinearThumbPainter(
                      fraction: widget.value / widget.max,
                      thumbStroke: theme.bgElevated,
                      thumbOuter: theme.inkPrimary,
                      textDirection: dir,
                    ),
                  ).centered,
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 2D saturation-value pad with isolated gradient `RepaintBoundary` and local focus state.
class BistreColorSvPad extends StatefulWidget {
  const BistreColorSvPad({
    super.key,
    required this.hsv,
    required this.height,
    required this.semanticsLabel,
    required this.onHsvChanged,
    required this.onPointerCancel,
  });

  final BistreHsv hsv;
  final double height;
  final String semanticsLabel;
  final void Function(BistreHsv next, {required bool coalesce, bool commit})
  onHsvChanged;
  final VoidCallback onPointerCancel;

  @override
  State<BistreColorSvPad> createState() => _BistreColorSvPadState();
}

class _BistreColorSvPadState extends State<BistreColorSvPad> {
  bool _focused = false;

  BistreHsv _withSv({double? sat, double? val}) => BistreHsv(
    hue: widget.hsv.hue,
    saturation: (sat ?? widget.hsv.saturation).clamp(0.0, 1.0),
    value: (val ?? widget.hsv.value).clamp(0.0, 1.0),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final thumbStroke = BistreHsv.pickerThumbStroke(widget.hsv.toColor());
    return Semantics(
      slider: true,
      label: widget.semanticsLabel,
      value: widget.hsv.toHex(),
      increasedValue: _withSv(val: widget.hsv.value + 0.05).toHex(),
      decreasedValue: _withSv(val: widget.hsv.value - 0.05).toHex(),
      onIncrease: () => widget.onHsvChanged(
        _withSv(val: widget.hsv.value + 0.05),
        coalesce: false,
        commit: true,
      ),
      onDecrease: () => widget.onHsvChanged(
        _withSv(val: widget.hsv.value - 0.05),
        coalesce: false,
        commit: true,
      ),
      child: FocusableActionDetector(
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowLeft): _SvStepIntent(
            -0.05,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.arrowRight): _SvStepIntent(
            0.05,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.arrowUp): _SvStepIntent(0, 0.05),
          SingleActivator(LogicalKeyboardKey.arrowDown): _SvStepIntent(
            0,
            -0.05,
          ),
        },
        actions: <Type, Action<Intent>>{
          _SvStepIntent: CallbackAction<_SvStepIntent>(
            onInvoke: (intent) {
              final dx = dir == TextDirection.rtl ? -intent.dx : intent.dx;
              widget.onHsvChanged(
                _withSv(
                  sat: widget.hsv.saturation + dx,
                  val: widget.hsv.value + intent.dy,
                ),
                coalesce: false,
                commit: true,
              );
              return null;
            },
          ),
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final padSize = Size(constraints.maxWidth, widget.height);
            return _PointerDragSurface(
              onPointer: (pos, {required coalesce, commit = false}) {
                if (padSize.width <= 0 || padSize.height <= 0) return;
                widget.onHsvChanged(
                  _withSv(
                    sat: colorPickerNormX(pos, padSize.width, dir),
                    val: 1.0 - (pos.dy / padSize.height),
                  ),
                  coalesce: coalesce,
                  commit: commit,
                );
              },
              onCancel: widget.onPointerCancel,
              child: _GradientTrack(
                theme: theme,
                radius: BistreRadius.r8,
                innerInset: 1,
                focused: _focused,
                size: padSize,
                bg: SvGradientPainter(hue: widget.hsv.hue, textDirection: dir),
                fg: SvThumbPainter(
                  saturation: widget.hsv.saturation,
                  value: widget.hsv.value,
                  thumbStroke: thumbStroke,
                  thumbOuter: BistreHsv.pickerThumbStroke(thumbStroke)
                      .withValues(alpha: 0.78),
                  textDirection: dir,
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _GradientTrack extends StatelessWidget {
  const _GradientTrack({
    required this.theme,
    required this.radius,
    required this.focused,
    required this.size,
    required this.bg,
    required this.fg,
    this.innerInset = 0,
  });

  final BistreThemeData theme;
  final double radius, innerInset;
  final bool focused;
  final Size size;
  final CustomPainter bg, fg;

  @override
  Widget build(BuildContext context) => BistreFocusWithinRing(
    hasFocusWithin: focused,
    borderRadius: BistreRadius.circular(radius),
    inset: false,
    child: bistrePanel(
      null,
      radius: BistreRadius.circular(radius),
      border: theme.borderControl,
      child: ClipRRect(
        borderRadius: BistreRadius.concentric(radius, innerInset),
        child: SizedBox(
          width: size.width,
          height: size.height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                child: CustomPaint(size: size, painter: bg),
              ),
              CustomPaint(size: size, painter: fg),
            ],
          ),
        ),
      ),
    ),
  );
}

class _PointerDragSurface extends StatelessWidget {
  const _PointerDragSurface({
    required this.onPointer,
    required this.onCancel,
    required this.child,
  });

  final void Function(Offset pos, {required bool coalesce, bool commit})
  onPointer;
  final VoidCallback onCancel;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onPanStart: (_) {},
    onPanUpdate: (_) {},
    onPanEnd: (_) {},
    child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => onPointer(e.localPosition, coalesce: false),
      onPointerMove: (e) => onPointer(e.localPosition, coalesce: true),
      onPointerUp: (e) =>
          onPointer(e.localPosition, coalesce: false, commit: true),
      onPointerCancel: (_) => onCancel(),
      child: child,
    ),
  );
}

class _LinearStepIntent extends Intent {
  const _LinearStepIntent(this.sign, this.large);
  final int sign;
  final bool large;
}

class _LinearEdgeIntent extends Intent {
  const _LinearEdgeIntent(this.toEnd);
  final bool toEnd;
}

class _SvStepIntent extends Intent {
  const _SvStepIntent(this.dx, this.dy);
  final double dx, dy;
}
