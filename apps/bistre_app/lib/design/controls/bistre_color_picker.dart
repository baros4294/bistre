import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../motion/bistre_motion_widgets.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'press_feedback.dart';

/// Anchored compact color picker popover button (`268 px` wide, zero layout shift).
///
/// Opens a focus-trapped [FolioOverlay] containing [BistreColorPicker] clamped inside the
/// viewport via [PopoverPlacement], mirroring in RTL and dismissing on Escape or outside tap.
class BistreColorPickerButton extends StatefulWidget {
  const BistreColorPickerButton({
    super.key,
    required this.color,
    required this.semanticsLabel,
    required this.onChanged,
    this.onChangeEnd,
    this.contrastAgainst,
    this.alignStart = true,
    this.reduceMotionOverride = false,
    this.triggerBuilder,
  });

  final Color color;
  final String semanticsLabel;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onChangeEnd;
  final Color? contrastAgainst;
  final bool alignStart;
  final bool reduceMotionOverride;

  /// Optional custom trigger widget (such as a surface-token row). Receives `(isOpen, toggle)`.
  final Widget Function(BuildContext context, bool open, VoidCallback toggle)?
  triggerBuilder;

  @override
  State<BistreColorPickerButton> createState() =>
      _BistreColorPickerButtonState();
}

class _BistreColorPickerButtonState extends State<BistreColorPickerButton> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  bool _open = false;

  void _toggle() {
    if (_open) {
      _close();
    } else {
      setState(() => _open = true);
      _popover.show();
    }
  }

  void _close() {
    if (_open) {
      setState(() => _open = false);
    }
    _popover.hide();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final Widget trigger = widget.triggerBuilder != null
        ? widget.triggerBuilder!(context, _open, _toggle)
        : TapTargetExpander(
            minSize: minTapTarget,
            child: HoverHint(
              message: widget.semanticsLabel,
              child: PressFeedback(
                child: PressableArea(
                  label: widget.semanticsLabel,
                  borderRadius: const BorderRadius.all(Radius.circular(999)),
                  onPressed: _toggle,
                  child: SizedBox.square(
                    dimension: 28,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: widget.color,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _open
                              ? theme.accentBrass
                              : theme.borderHairline,
                          width: _open ? 2 : 1.2,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(link: _link, child: trigger),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final width = PopoverPlacement.popoverWidthFor(context, 268);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: widget.alignStart,
    );
    final isPhone = isPhoneWidth(context);
    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: 320,
      minAboveBeforeFlip: 270,
    );
    final targetAnchor =
        (widget.alignStart
                ? (vertical.openBelow
                      ? AlignmentDirectional.bottomStart
                      : AlignmentDirectional.topStart)
                : (vertical.openBelow
                      ? AlignmentDirectional.bottomEnd
                      : AlignmentDirectional.topEnd))
            .resolve(dir);
    final followerAnchor =
        (widget.alignStart
                ? (vertical.openBelow
                      ? AlignmentDirectional.topStart
                      : AlignmentDirectional.bottomStart)
                : (vertical.openBelow
                      ? AlignmentDirectional.topEnd
                      : AlignmentDirectional.bottomEnd))
            .resolve(dir);

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _close,
            child: isPhone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.45))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor: targetAnchor,
          followerAnchor: followerAnchor,
          offset: Offset(shift, vertical.openBelow ? 6 : -6),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.04 : 0.04),
            fade: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: FocusScope(
              autofocus: true,
              child: Focus(
                autofocus: true,
                onKeyEvent: (_, event) {
                  if (event is KeyDownEvent &&
                      event.logicalKey == LogicalKeyboardKey.escape) {
                    _close();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: width,
                    maxWidth: width,
                    maxHeight: vertical.maxHeight,
                  ),
                  child: FolioSurface(
                    key: const ValueKey<String>('bistre_color_picker_popover'),
                    tone: FolioTone.elevated,
                    borderRadius: 12,
                    boxShadow: theme.floatingShadow,
                    child: SingleChildScrollView(
                      child: BistreColorPicker(
                        color: widget.color,
                        contrastAgainst: widget.contrastAgainst,
                        compact: true,
                        onChanged: widget.onChanged,
                        onChangeEnd: widget.onChangeEnd,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Pure-widgets interactive HSV color picker (2D saturation-value pad + hue bar + hex input).
///
/// Separates static gradient painters (`RepaintBoundary`) from thumb overlays so pointer drags
/// never recreate `LinearGradient` shaders, and coalesces drag emissions to display vsync.
/// Zero raw `Color`/`HSVColor` constructors: all color-space math and gradient stops come
/// from [BistreHsv] and [BistreAccentOption] in `bistre_theme.dart`.
class BistreColorPicker extends StatefulWidget {
  const BistreColorPicker({
    super.key,
    required this.color,
    required this.onChanged,
    this.onChangeEnd,
    this.contrastAgainst,
    this.compact = false,
  });

  final Color color;
  final ValueChanged<String> onChanged;

  /// Fired once when a drag finishes, a keyboard step commits, or a valid hex is typed.
  final ValueChanged<String>? onChangeEnd;
  final Color? contrastAgainst;

  /// When true, omits the outer `FolioSurface` chrome (for embedding inside a popover).
  final bool compact;

  @override
  State<BistreColorPicker> createState() => _BistreColorPickerState();
}

class _BistreColorPickerState extends State<BistreColorPicker> {
  late BistreHsv _hsv;
  final TextEditingController _hexCtrl = TextEditingController();
  final FocusNode _hexFocus = FocusNode();
  bool _svFocused = false;
  bool _hueFocused = false;
  String? _pendingFrameHex;
  bool _frameEmitScheduled = false;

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
    _pendingFrameHex = null;
    _hexCtrl.dispose();
    _hexFocus.dispose();
    super.dispose();
  }

  void _updateHsv(
    BistreHsv next, {
    required bool coalesce,
    bool commit = false,
  }) {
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
    if (!coalesce) {
      _pendingFrameHex = null;
      widget.onChanged(hex);
      if (commit) widget.onChangeEnd?.call(hex);
      return;
    }
    _pendingFrameHex = hex;
    if (!_frameEmitScheduled) {
      _frameEmitScheduled = true;
      SchedulerBinding.instance.scheduleFrameCallback((_) {
        _frameEmitScheduled = false;
        final emit = _pendingFrameHex;
        _pendingFrameHex = null;
        if (mounted && emit != null) {
          widget.onChanged(emit);
        }
      });
    }
  }

  void _finishDrag() {
    final hex = _pendingFrameHex ?? _hsv.toHex();
    _pendingFrameHex = null;
    widget.onChanged(hex);
    widget.onChangeEnd?.call(hex);
  }

  void _onHexInputChanged(String raw) {
    final parsed = BistreAccentOption.tryParseHex(raw);
    if (parsed == null) return;
    final next = BistreHsv.fromColor(parsed);
    final hex = next.toHex();
    setState(() => _hsv = next);
    widget.onChanged(hex);
    widget.onChangeEnd?.call(hex);
  }

  void _onSvPointer(
    Offset local,
    Size size,
    TextDirection dir, {
    required bool coalesce,
    bool commit = false,
  }) {
    if (size.width <= 0 || size.height <= 0) return;
    final rawX = (local.dx / size.width).clamp(0.0, 1.0);
    final sat = dir == TextDirection.rtl ? 1.0 - rawX : rawX;
    final val = (1.0 - (local.dy / size.height)).clamp(0.0, 1.0);
    _updateHsv(
      BistreHsv(hue: _hsv.hue, saturation: sat, value: val),
      coalesce: coalesce,
      commit: commit,
    );
  }

  void _onHuePointer(
    Offset local,
    Size size,
    TextDirection dir, {
    required bool coalesce,
    bool commit = false,
  }) {
    if (size.width <= 0) return;
    final rawX = (local.dx / size.width).clamp(0.0, 1.0);
    final t = dir == TextDirection.rtl ? 1.0 - rawX : rawX;
    _updateHsv(
      BistreHsv(hue: t * 360.0, saturation: _hsv.saturation, value: _hsv.value),
      coalesce: coalesce,
      commit: commit,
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
    final padHeight = widget.compact ? 120.0 : 136.0;

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          label: l10n.t(L10nKey.settingsAppearanceColorSv),
          value: _hsv.toHex(),
          child: FocusableActionDetector(
            onShowFocusHighlight: (v) => setState(() => _svFocused = v),
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.arrowLeft): _PickerStepIntent(
                -0.05,
                0,
              ),
              SingleActivator(LogicalKeyboardKey.arrowRight): _PickerStepIntent(
                0.05,
                0,
              ),
              SingleActivator(LogicalKeyboardKey.arrowUp): _PickerStepIntent(
                0,
                0.05,
              ),
              SingleActivator(LogicalKeyboardKey.arrowDown): _PickerStepIntent(
                0,
                -0.05,
              ),
            },
            actions: <Type, Action<Intent>>{
              _PickerStepIntent: CallbackAction<_PickerStepIntent>(
                onInvoke: (intent) {
                  final dx = dir == TextDirection.rtl ? -intent.dx : intent.dx;
                  _updateHsv(
                    BistreHsv(
                      hue: _hsv.hue,
                      saturation: _hsv.saturation + dx,
                      value: _hsv.value + intent.dy,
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
                final padSize = Size(constraints.maxWidth, padHeight);
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) {},
                  onPanUpdate: (_) {},
                  onPanEnd: (_) {},
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (e) => _onSvPointer(
                      e.localPosition,
                      padSize,
                      dir,
                      coalesce: false,
                    ),
                    onPointerMove: (e) => _onSvPointer(
                      e.localPosition,
                      padSize,
                      dir,
                      coalesce: true,
                    ),
                    onPointerUp: (e) {
                      _onSvPointer(
                        e.localPosition,
                        padSize,
                        dir,
                        coalesce: false,
                        commit: true,
                      );
                    },
                    onPointerCancel: (_) => _finishDrag(),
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
                        child: SizedBox(
                          width: padSize.width,
                          height: padSize.height,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              // Gradient layer repaints only when hue changes.
                              RepaintBoundary(
                                child: CustomPaint(
                                  size: padSize,
                                  painter: _SvGradientPainter(
                                    hue: _hsv.hue,
                                    textDirection: dir,
                                  ),
                                ),
                              ),
                              CustomPaint(
                                size: padSize,
                                painter: _SvThumbPainter(
                                  saturation: _hsv.saturation,
                                  value: _hsv.value,
                                  thumbStroke: thumbStroke,
                                  textDirection: dir,
                                ),
                              ),
                            ],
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
        Semantics(
          label: l10n.t(L10nKey.settingsAppearanceColorHue),
          value: '${_hsv.hue.round()}',
          child: FocusableActionDetector(
            onShowFocusHighlight: (v) => setState(() => _hueFocused = v),
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.arrowLeft): _PickerStepIntent(
                -5,
                0,
              ),
              SingleActivator(LogicalKeyboardKey.arrowRight): _PickerStepIntent(
                5,
                0,
              ),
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
                    coalesce: false,
                    commit: true,
                  );
                  return null;
                },
              ),
            },
            child: LayoutBuilder(
              builder: (context, constraints) {
                final barSize = Size(constraints.maxWidth, 18);
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) {},
                  onPanUpdate: (_) {},
                  onPanEnd: (_) {},
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (e) => _onHuePointer(
                      e.localPosition,
                      barSize,
                      dir,
                      coalesce: false,
                    ),
                    onPointerMove: (e) => _onHuePointer(
                      e.localPosition,
                      barSize,
                      dir,
                      coalesce: true,
                    ),
                    onPointerUp: (e) {
                      _onHuePointer(
                        e.localPosition,
                        barSize,
                        dir,
                        coalesce: false,
                        commit: true,
                      );
                    },
                    onPointerCancel: (_) => _finishDrag(),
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
                            child: SizedBox(
                              width: barSize.width,
                              height: barSize.height,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  // Static rainbow spectrum: cached once on GPU.
                                  RepaintBoundary(
                                    child: CustomPaint(
                                      size: barSize,
                                      painter: _HueSpectrumPainter(
                                        textDirection: dir,
                                      ),
                                    ),
                                  ),
                                  CustomPaint(
                                    size: barSize,
                                    painter: _HueThumbPainter(
                                      hue: _hsv.hue,
                                      thumbStroke: theme.bgElevated,
                                      thumbOuter: theme.inkPrimary,
                                      textDirection: dir,
                                    ),
                                  ),
                                ],
                              ),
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
              dimension: 26,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: currentColor,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: theme.borderHairline),
                ),
              ),
            ),
            SizedBox(
              width: 112,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: QuillInput(
                  controller: _hexCtrl,
                  focusNode: _hexFocus,
                  placeholder: l10n.t(L10nKey.placeholderHexColor),
                  maxLines: 1,
                  compact: true,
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
    );

    if (widget.compact) return content;
    return FolioSurface(child: content);
  }
}

class _PickerStepIntent extends Intent {
  const _PickerStepIntent(this.dx, this.dy);
  final double dx;
  final double dy;
}

class _SvGradientPainter extends CustomPainter {
  const _SvGradientPainter({required this.hue, required this.textDirection});

  final double hue;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final hsv = BistreHsv(hue: hue, saturation: 1, value: 1);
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
  }

  @override
  bool shouldRepaint(_SvGradientPainter oldDelegate) =>
      oldDelegate.hue != hue || oldDelegate.textDirection != textDirection;
}

class _SvThumbPainter extends CustomPainter {
  const _SvThumbPainter({
    required this.saturation,
    required this.value,
    required this.thumbStroke,
    required this.textDirection,
  });

  final double saturation;
  final double value;
  final Color thumbStroke;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final isRtl = textDirection == TextDirection.rtl;
    final xFrac = isRtl ? 1.0 - saturation : saturation;
    final yFrac = 1.0 - value;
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
  bool shouldRepaint(_SvThumbPainter oldDelegate) =>
      oldDelegate.saturation != saturation ||
      oldDelegate.value != value ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.textDirection != textDirection;
}

class _HueSpectrumPainter extends CustomPainter {
  const _HueSpectrumPainter({required this.textDirection});

  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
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
  }

  @override
  bool shouldRepaint(_HueSpectrumPainter oldDelegate) =>
      oldDelegate.textDirection != textDirection;
}

class _HueThumbPainter extends CustomPainter {
  const _HueThumbPainter({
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
    final isRtl = textDirection == TextDirection.rtl;
    final t = (hue / 360.0).clamp(0.0, 1.0);
    final x = (isRtl ? 1.0 - t : t) * size.width;
    final center = Offset(x.clamp(8.0, size.width - 8.0), size.height / 2.0);
    canvas.drawCircle(center, 7.5, Paint()..color = thumbOuter);
    canvas.drawCircle(center, 5.5, Paint()..color = thumbStroke);
  }

  @override
  bool shouldRepaint(_HueThumbPainter oldDelegate) =>
      oldDelegate.hue != hue ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.thumbOuter != thumbOuter ||
      oldDelegate.textDirection != textDirection;
}
