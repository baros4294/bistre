import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../l10n/bistre_localizations.dart';
import '../l10n/l10n_keys.g.dart';
import 'bistre_theme.dart';
import 'ink_primitives.dart';

/// Pure-widgets interactive HSV color picker (2D saturation-value pad + hue bar + hex input).
///
/// Zero raw `Color`/`HSVColor` constructors: all color-space math and gradient stops come
/// from [BistreHsv] and [BistreAccentOption] in `bistre_theme.dart`.
class BistreColorPicker extends StatefulWidget {
  const BistreColorPicker({
    super.key,
    required this.color,
    required this.onChanged,
    this.contrastAgainst,
  });

  final Color color;
  final ValueChanged<String> onChanged;
  final Color? contrastAgainst;

  @override
  State<BistreColorPicker> createState() => _BistreColorPickerState();
}

class _BistreColorPickerState extends State<BistreColorPicker> {
  late BistreHsv _hsv;
  final TextEditingController _hexCtrl = TextEditingController();
  final FocusNode _hexFocus = FocusNode();
  bool _svFocused = false;
  bool _hueFocused = false;

  @override
  void initState() {
    super.initState();
    _hsv = BistreHsv.fromColor(widget.color);
    _hexCtrl.text = _hsv.toHex();
  }

  @override
  void didUpdateWidget(BistreColorPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.color != widget.color) {
      final incomingHex = BistreHsv.colorToHex(widget.color);
      if (incomingHex != _hsv.toHex()) {
        _hsv = BistreHsv.fromColor(widget.color);
        if (!_hexFocus.hasFocus && !_hexCtrl.value.composing.isValid) {
          _hexCtrl.text = _hsv.toHex();
        }
      }
    }
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    _hexFocus.dispose();
    super.dispose();
  }

  void _updateHsv(BistreHsv next) {
    final clamped = BistreHsv(
      hue: next.hue.clamp(0.0, 360.0),
      saturation: next.saturation.clamp(0.0, 1.0),
      value: next.value.clamp(0.0, 1.0),
    );
    final hex = clamped.toHex();
    setState(() => _hsv = clamped);
    if (!_hexFocus.hasFocus && !_hexCtrl.value.composing.isValid) {
      _hexCtrl.text = hex;
    }
    widget.onChanged(hex);
  }

  void _onHexInputChanged(String raw) {
    final parsed = BistreAccentOption.tryParseHex(raw);
    if (parsed == null) return;
    final next = BistreHsv.fromColor(parsed);
    setState(() => _hsv = next);
    widget.onChanged(next.toHex());
  }

  void _onSvPointer(Offset local, Size size, TextDirection dir) {
    if (size.width <= 0 || size.height <= 0) return;
    final rawX = (local.dx / size.width).clamp(0.0, 1.0);
    final sat = dir == TextDirection.rtl ? 1.0 - rawX : rawX;
    final val = (1.0 - (local.dy / size.height)).clamp(0.0, 1.0);
    _updateHsv(BistreHsv(hue: _hsv.hue, saturation: sat, value: val));
  }

  void _onHuePointer(Offset local, Size size, TextDirection dir) {
    if (size.width <= 0) return;
    final rawX = (local.dx / size.width).clamp(0.0, 1.0);
    final t = dir == TextDirection.rtl ? 1.0 - rawX : rawX;
    _updateHsv(
      BistreHsv(hue: t * 360.0, saturation: _hsv.saturation, value: _hsv.value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final currentColor = _hsv.toColor();
    final thumbStroke = BistreHsv.pickerThumbStroke(currentColor);
    final against = widget.contrastAgainst;
    final ratio = against == null
        ? null
        : BistreAccentOption.contrastRatio(currentColor, against);

    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            label: l10n.t(L10nKey.settingsAppearanceColorSv),
            value: _hsv.toHex(),
            child: FocusableActionDetector(
              onShowFocusHighlight: (v) => setState(() => _svFocused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.arrowLeft):
                    _PickerStepIntent(-0.05, 0),
                SingleActivator(LogicalKeyboardKey.arrowRight):
                    _PickerStepIntent(0.05, 0),
                SingleActivator(LogicalKeyboardKey.arrowUp): _PickerStepIntent(
                  0,
                  0.05,
                ),
                SingleActivator(LogicalKeyboardKey.arrowDown):
                    _PickerStepIntent(0, -0.05),
              },
              actions: <Type, Action<Intent>>{
                _PickerStepIntent: CallbackAction<_PickerStepIntent>(
                  onInvoke: (intent) {
                    final dx = dir == TextDirection.rtl
                        ? -intent.dx
                        : intent.dx;
                    _updateHsv(
                      BistreHsv(
                        hue: _hsv.hue,
                        saturation: _hsv.saturation + dx,
                        value: _hsv.value + intent.dy,
                      ),
                    );
                    return null;
                  },
                ),
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final padSize = Size(constraints.maxWidth, 136);
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (d) =>
                        _onSvPointer(d.localPosition, padSize, dir),
                    onPanDown: (d) =>
                        _onSvPointer(d.localPosition, padSize, dir),
                    onPanUpdate: (d) =>
                        _onSvPointer(d.localPosition, padSize, dir),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: _svFocused
                              ? theme.accentBrass
                              : theme.borderHairline,
                          width: _svFocused ? 2 : 1,
                        ),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: CustomPaint(
                          size: padSize,
                          painter: _SvSquarePainter(
                            hsv: _hsv,
                            thumbStroke: thumbStroke,
                            textDirection: dir,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: BistreSpacing.s12),
          Semantics(
            label: l10n.t(L10nKey.settingsAppearanceColorHue),
            value: '${_hsv.hue.round()}',
            child: FocusableActionDetector(
              onShowFocusHighlight: (v) => setState(() => _hueFocused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.arrowLeft):
                    _PickerStepIntent(-5, 0),
                SingleActivator(LogicalKeyboardKey.arrowRight):
                    _PickerStepIntent(5, 0),
              },
              actions: <Type, Action<Intent>>{
                _PickerStepIntent: CallbackAction<_PickerStepIntent>(
                  onInvoke: (intent) {
                    final delta = dir == TextDirection.rtl
                        ? -intent.dx
                        : intent.dx;
                    _updateHsv(
                      BistreHsv(
                        hue: (_hsv.hue + delta) % 360.0,
                        saturation: _hsv.saturation,
                        value: _hsv.value,
                      ),
                    );
                    return null;
                  },
                ),
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final barSize = Size(constraints.maxWidth, 24);
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (d) =>
                        _onHuePointer(d.localPosition, barSize, dir),
                    onPanDown: (d) =>
                        _onHuePointer(d.localPosition, barSize, dir),
                    onPanUpdate: (d) =>
                        _onHuePointer(d.localPosition, barSize, dir),
                    child: SizedBox(
                      height: 36,
                      child: Center(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: _hueFocused
                                  ? theme.accentBrass
                                  : theme.borderHairline,
                              width: _hueFocused ? 2 : 1,
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: CustomPaint(
                              size: barSize,
                              painter: _HueBarPainter(
                                hue: _hsv.hue,
                                thumbStroke: theme.bgElevated,
                                thumbOuter: theme.inkPrimary,
                                textDirection: dir,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: BistreSpacing.s8),
          Wrap(
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox.square(
                dimension: 28,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: currentColor,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: theme.borderHairline),
                  ),
                ),
              ),
              SizedBox(
                width: 124,
                child: Directionality(
                  textDirection: TextDirection.ltr,
                  child: QuillInput(
                    controller: _hexCtrl,
                    focusNode: _hexFocus,
                    placeholder: l10n.t(L10nKey.placeholderHexColor),
                    maxLines: 1,
                    submitOnEnter: false,
                    onChanged: _onHexInputChanged,
                    onSubmitted: () => _onHexInputChanged(_hexCtrl.text),
                  ),
                ),
              ),
              if (ratio != null)
                InkText(
                  l10n.t(
                    L10nKey.settingsAppearanceContrastRatio,
                    <String, Object?>{'ratio': ratio.toStringAsFixed(1)},
                  ),
                  role: InkTextRole.captionMeta,
                  color: ratio >= 4.5 ? theme.statusOk : theme.statusWarn,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PickerStepIntent extends Intent {
  const _PickerStepIntent(this.dx, this.dy);
  final double dx;
  final double dy;
}

class _SvSquarePainter extends CustomPainter {
  const _SvSquarePainter({
    required this.hsv,
    required this.thumbStroke,
    required this.textDirection,
  });

  final BistreHsv hsv;
  final Color thumbStroke;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final isRtl = textDirection == TextDirection.rtl;
    final horiz = LinearGradient(
      begin: AlignmentDirectional.centerStart,
      end: AlignmentDirectional.centerEnd,
      colors: hsv.svHorizontalColors(),
    );
    canvas.drawRect(
      rect,
      Paint()..shader = horiz.createShader(rect, textDirection: textDirection),
    );

    final vert = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: BistreHsv.svVerticalOverlayColors(),
    );
    canvas.drawRect(rect, Paint()..shader = vert.createShader(rect));

    final xFrac = isRtl ? 1.0 - hsv.saturation : hsv.saturation;
    final yFrac = 1.0 - hsv.value;
    final center = Offset(xFrac * size.width, yFrac * size.height);
    canvas.drawCircle(
      center,
      7,
      Paint()
        ..color = thumbStroke
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2,
    );
  }

  @override
  bool shouldRepaint(_SvSquarePainter oldDelegate) =>
      oldDelegate.hsv != hsv ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.textDirection != textDirection;
}

class _HueBarPainter extends CustomPainter {
  const _HueBarPainter({
    required this.hue,
    required this.thumbStroke,
    required this.thumbOuter,
    required this.textDirection,
  });

  final double hue;
  final Color thumbStroke;
  final Color thumbOuter;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final isRtl = textDirection == TextDirection.rtl;
    final spectrum = LinearGradient(
      begin: AlignmentDirectional.centerStart,
      end: AlignmentDirectional.centerEnd,
      colors: BistreHsv.hueSpectrumColors(),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = spectrum.createShader(rect, textDirection: textDirection),
    );

    final t = (hue / 360.0).clamp(0.0, 1.0);
    final x = (isRtl ? 1.0 - t : t) * size.width;
    final center = Offset(x.clamp(8.0, size.width - 8.0), size.height / 2.0);
    canvas.drawCircle(center, 8, Paint()..color = thumbOuter);
    canvas.drawCircle(center, 6, Paint()..color = thumbStroke);
  }

  @override
  bool shouldRepaint(_HueBarPainter oldDelegate) =>
      oldDelegate.hue != hue ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.thumbOuter != thumbOuter ||
      oldDelegate.textDirection != textDirection;
}
