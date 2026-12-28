import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_color_picker_painters.dart';
import 'bistre_focus_ring.dart';
import 'press_feedback.dart';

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
  final bool alignStart, reduceMotionOverride;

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

  Color _swatchBorderColor(BistreThemeData theme, bool open) {
    if (theme.reducedEffects) return theme.borderControl;
    if (open) return theme.accentBrass;
    final visibleOnElevated =
        BistreAccentOption.contrastRatio(
          theme.borderControl,
          theme.bgElevated,
        ) >=
        3.0;
    final visibleOnSwatch =
        BistreAccentOption.contrastRatio(theme.borderControl, widget.color) >=
        3.0;
    return visibleOnElevated && visibleOnSwatch
        ? theme.borderControl
        : theme.inkSecondary;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: _buildPopover,
      builder: (context, open) => widget.triggerBuilder != null
          ? widget.triggerBuilder!(context, open, _popover.toggle)
          : AdaptiveTapTarget(
              child: HoverHint(
                message: widget.semanticsLabel,
                child: PressFeedback(
                  enabled: !widget.reduceMotionOverride,
                  child: PressableArea(
                    label: widget.semanticsLabel,
                    expanded: open,
                    borderRadius: BistreRadius.chip,
                    onPressed: _popover.toggle,
                    child: SizedBox.square(
                      dimension: 28,
                      child: bistrePanel(
                        widget.color,
                        radius: BistreRadius.chip,
                        border: _swatchBorderColor(theme, open),
                        borderWidth: open ? 2 : 1,
                      ),
                    ),
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildPopover(BuildContext context) => BistreAnchoredPopover(
    anchorContext: this.context,
    link: _link,
    onDismiss: _popover.hide,
    preferredWidth: 268,
    preferredMaxHeight: 380,
    minAboveBeforeFlip: 310,
    alignStart: widget.alignStart,
    reduceMotionOverride: widget.reduceMotionOverride,
    surfaceKey: const ValueKey('bistre_color_picker_popover'),
    verticalGap: 6,
    scrollable: true,
    child: BistreColorPicker(
      color: widget.color,
      contrastAgainst: widget.contrastAgainst,
      compact: true,
      onChanged: widget.onChanged,
      onChangeEnd: widget.onChangeEnd,
    ),
  );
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
  bool _svFocused = false,
      _hueFocused = false,
      _lightnessFocused = false,
      _hexInvalid = false;
  bool _frameEmitScheduled = false;
  String? _pendingFrameHex;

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
        if (!_hexFocus.hasFocus && !isImeComposing(_hexCtrl.value)) {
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
    setState(() {
      _hsv = clamped;
      _hexInvalid = false;
    });
    if (!_hexFocus.hasFocus && !isImeComposing(_hexCtrl.value)) {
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
        if (mounted && emit != null) widget.onChanged(emit);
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
    if (parsed == null) {
      if (_hexInvalid) setState(() => _hexInvalid = false);
      return;
    }
    final next = BistreHsv.fromColor(parsed);
    final hex = next.toHex();
    setState(() {
      _hsv = next;
      _hexInvalid = false;
    });
    widget.onChanged(hex);
    widget.onChangeEnd?.call(hex);
  }

  void _onHexInputSubmitted() {
    final parsed = BistreAccentOption.tryParseHex(_hexCtrl.text);
    if (parsed == null) {
      setState(() => _hexInvalid = true);
      return;
    }
    _onHexInputChanged(_hexCtrl.text);
  }

  BistreHsv _hsvWith({double? hue, double? sat, double? val}) => BistreHsv(
    hue: hue ?? _hsv.hue,
    saturation: sat ?? _hsv.saturation,
    value: val ?? _hsv.value,
  );

  double _normX(Offset local, Size size, TextDirection dir) {
    final raw = (local.dx / size.width).clamp(0.0, 1.0);
    return dir == TextDirection.rtl ? 1.0 - raw : raw;
  }

  void _onSvPointer(
    Offset local,
    Size size,
    TextDirection dir, {
    required bool coalesce,
    bool commit = false,
  }) {
    if (size.width <= 0 || size.height <= 0) return;
    _updateHsv(
      _hsvWith(
        sat: _normX(local, size, dir),
        val: (1.0 - (local.dy / size.height)).clamp(0.0, 1.0),
      ),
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
    _updateHsv(
      _hsvWith(hue: _normX(local, size, dir) * 360.0),
      coalesce: coalesce,
      commit: commit,
    );
  }

  void _stepHue(double delta) => _updateHsv(
    _hsvWith(hue: (_hsv.hue + delta) % 360.0),
    coalesce: false,
    commit: true,
  );

  void _applyOklchLightness(
    double nextL, {
    required bool coalesce,
    bool commit = false,
  }) {
    final oklch = BistreHsv.oklchFromColor(_hsv.toColor());
    final nextColor = BistreHsv.oklchToColor(
      oklch.withLightness(nextL.clamp(0.0, 1.0)),
    );
    _updateHsv(
      BistreHsv.fromColor(nextColor),
      coalesce: coalesce,
      commit: commit,
    );
  }

  void _onLightnessPointer(
    Offset local,
    Size size,
    TextDirection dir, {
    required bool coalesce,
    bool commit = false,
  }) {
    if (size.width <= 0) return;
    _applyOklchLightness(
      _normX(local, size, dir),
      coalesce: coalesce,
      commit: commit,
    );
  }

  Widget _buildOklchLightnessBar(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    BistreOklch oklch,
    TextDirection dir,
  ) {
    final pct = (oklch.l * 100.0).round();
    return Semantics(
      slider: true,
      label: l10n.t(L10nKey.settingsAppearanceColorLightness),
      value: '$pct%',
      increasedValue: '${(pct + 5).clamp(0, 100)}%',
      decreasedValue: '${(pct - 5).clamp(0, 100)}%',
      onIncrease: () =>
          _applyOklchLightness(oklch.l + 0.05, coalesce: false, commit: true),
      onDecrease: () =>
          _applyOklchLightness(oklch.l - 0.05, coalesce: false, commit: true),
      child: FocusableActionDetector(
        key: const ValueKey<String>('color_picker_oklch_lightness'),
        onShowFocusHighlight: (v) => setState(() => _lightnessFocused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowLeft): _PickerStepIntent(
            -0.02,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.arrowRight): _PickerStepIntent(
            0.02,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.pageDown): _PickerStepIntent(
            -0.10,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.pageUp): _PickerStepIntent(
            0.10,
            0,
          ),
          SingleActivator(LogicalKeyboardKey.home): _PickerStepIntent(-2, 0),
          SingleActivator(LogicalKeyboardKey.end): _PickerStepIntent(2, 0),
        },
        actions: <Type, Action<Intent>>{
          _PickerStepIntent: CallbackAction<_PickerStepIntent>(
            onInvoke: (intent) {
              if (intent.dx.abs() >= 2) {
                _applyOklchLightness(
                  intent.dx < 0 ? 0.0 : 1.0,
                  coalesce: false,
                  commit: true,
                );
                return null;
              }
              final step = dir == TextDirection.rtl ? -intent.dx : intent.dx;
              _applyOklchLightness(
                oklch.l + step,
                coalesce: false,
                commit: true,
              );
              return null;
            },
          ),
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final barSize = Size(constraints.maxWidth, 16);
            return _buildDragSurface(
              onPointer: (pos, {required coalesce, commit = false}) =>
                  _onLightnessPointer(
                    pos,
                    barSize,
                    dir,
                    coalesce: coalesce,
                    commit: commit,
                  ),
              child: AdaptiveTapTarget(
                child: SizedBox(
                  height: isTouchPlatform || isTouchViewport(context) ? 48 : 30,
                  child: _buildGradientTrack(
                    theme,
                    radius: BistreRadius.pill,
                    focused: _lightnessFocused,
                    size: barSize,
                    bg: OklchLightnessPainter(
                      chroma: oklch.c,
                      hue: oklch.h,
                      textDirection: dir,
                    ),
                    fg: OklchThumbPainter(
                      lightness: oklch.l,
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

  BistreHsv _steppedValue(double delta) =>
      _hsvWith(val: (_hsv.value + delta).clamp(0.0, 1.0));

  void _commitValueStep(double delta) =>
      _updateHsv(_steppedValue(delta), coalesce: false, commit: true);

  Widget _buildGradientTrack(
    BistreThemeData theme, {
    required double radius,
    double innerInset = 0,
    required bool focused,
    required Size size,
    required CustomPainter bg,
    required CustomPainter fg,
  }) => BistreFocusWithinRing(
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

  Widget _buildDragSurface({
    required void Function(Offset pos, {required bool coalesce, bool commit})
    onPointer,
    required Widget child,
  }) => GestureDetector(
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
      onPointerCancel: (_) => _finishDrag(),
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final currentColor = _hsv.toColor();
    final oklch = BistreHsv.oklchFromColor(currentColor);
    final thumbStroke = BistreHsv.pickerThumbStroke(currentColor);
    final against = widget.contrastAgainst;
    final ratio = against == null
        ? null
        : BistreAccentOption.contrastRatio(currentColor, against);
    final apcaLc = against == null
        ? null
        : BistreAccentOption.apcaAbsLc(currentColor, against);
    final padHeight = widget.compact ? 120.0 : 136.0;

    final content = bistreColumn([
      Semantics(
        slider: true,
        label: l10n.t(L10nKey.settingsAppearanceColorSv),
        value: _hsv.toHex(),
        increasedValue: _steppedValue(0.05).toHex(),
        decreasedValue: _steppedValue(-0.05).toHex(),
        onIncrease: () => _commitValueStep(0.05),
        onDecrease: () => _commitValueStep(-0.05),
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
                  _hsvWith(
                    sat: _hsv.saturation + dx,
                    val: _hsv.value + intent.dy,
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
              return _buildDragSurface(
                onPointer: (pos, {required coalesce, commit = false}) =>
                    _onSvPointer(
                      pos,
                      padSize,
                      dir,
                      coalesce: coalesce,
                      commit: commit,
                    ),
                child: _buildGradientTrack(
                  theme,
                  radius: BistreRadius.r8,
                  innerInset: 1,
                  focused: _svFocused,
                  size: padSize,
                  bg: SvGradientPainter(hue: _hsv.hue, textDirection: dir),
                  fg: SvThumbPainter(
                    saturation: _hsv.saturation,
                    value: _hsv.value,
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
      ),
      const SizedBox(height: BistreSpacing.s8),
      Semantics(
        slider: true,
        label: l10n.t(L10nKey.settingsAppearanceColorHue),
        value: '${_hsv.hue.round()}',
        increasedValue: '${((_hsv.hue + 5) % 360).round()}',
        decreasedValue: '${((_hsv.hue - 5 + 360) % 360).round()}',
        onIncrease: () => _stepHue(5),
        onDecrease: () => _stepHue(-5),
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
            SingleActivator(LogicalKeyboardKey.pageDown): _PickerStepIntent(
              -30,
              0,
            ),
            SingleActivator(LogicalKeyboardKey.pageUp): _PickerStepIntent(
              30,
              0,
            ),
            SingleActivator(LogicalKeyboardKey.home): _PickerStepIntent(
              -360,
              0,
            ),
            SingleActivator(LogicalKeyboardKey.end): _PickerStepIntent(360, 0),
          },
          actions: <Type, Action<Intent>>{
            _PickerStepIntent: CallbackAction<_PickerStepIntent>(
              onInvoke: (intent) {
                if (intent.dx.abs() >= 360) {
                  _updateHsv(
                    _hsvWith(hue: intent.dx < 0 ? 0.0 : 359.0),
                    coalesce: false,
                    commit: true,
                  );
                  return null;
                }
                _stepHue(dir == TextDirection.rtl ? -intent.dx : intent.dx);
                return null;
              },
            ),
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              final barSize = Size(constraints.maxWidth, 18);
              return _buildDragSurface(
                onPointer: (pos, {required coalesce, commit = false}) =>
                    _onHuePointer(
                      pos,
                      barSize,
                      dir,
                      coalesce: coalesce,
                      commit: commit,
                    ),
                child: AdaptiveTapTarget(
                  child: SizedBox(
                    height: isTouchPlatform || isTouchViewport(context)
                        ? 48
                        : 36,
                    child: _buildGradientTrack(
                      theme,
                      radius: BistreRadius.pill,
                      focused: _hueFocused,
                      size: barSize,
                      bg: HueSpectrumPainter(textDirection: dir),
                      fg: HueThumbPainter(
                        hue: _hsv.hue,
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
      ),
      const SizedBox(height: BistreSpacing.s4),
      _buildOklchLightnessBar(context, theme, l10n, oklch, dir),
      const SizedBox(height: BistreSpacing.s8),
      bistreWrap(
        [
          SizedBox.square(
            dimension: 26,
            child: bistrePanel(
              currentColor,
              border: theme.borderControl,
              radius: BistreRadius.chip,
            ),
          ),
          SizedBox(
            width: textScaledWidth(context, 108).clamp(108.0, 168.0),
            child: QuillInput(
              controller: _hexCtrl,
              focusNode: _hexFocus,
              placeholder: l10n.t(L10nKey.placeholderHexColor),
              semanticsLabel: l10n.t(L10nKey.settingsAppearanceHexColorLabel),
              hasError: _hexInvalid,
              maxLines: 1,
              compact: true,
              submitOnEnter: false,
              textDirection: TextDirection.ltr,
              onChanged: _onHexInputChanged,
              onSubmitted: _onHexInputSubmitted,
            ),
          ),
          if (ratio != null)
            KeyedSubtree(
              key: const ValueKey<String>('color_picker_contrast_ledger'),
              child: Semantics(
                label: l10n.t(L10nKey.settingsAppearanceContrastRatio, {
                  'ratio': ratio.toStringAsFixed(1),
                }),
                child: BistreColorContrastLedger(ratio: ratio, apcaLc: apcaLc),
              ),
            ),
        ],
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s4,
        center: true,
      ),
      const SizedBox(height: BistreSpacing.s4),
      Directionality(
        textDirection: TextDirection.ltr,
        child: InkText.caption(
          'L ${(oklch.l * 100).round()}% · C ${oklch.c.toStringAsFixed(2)} · H ${oklch.h.round()}°',
          key: const ValueKey<String>('color_picker_oklch_readout'),
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
      ),
      if (_hexInvalid)
        QuillInlineError(
          message: l10n.t(L10nKey.settingsAppearanceInvalidHexColor),
        ),
    ]);

    if (widget.compact) return content;
    return FolioSurface(child: content);
  }
}

class _PickerStepIntent extends Intent {
  const _PickerStepIntent(this.dx, this.dy);
  final double dx, dy;
}
