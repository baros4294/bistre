import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_color_picker_controls.dart';
import 'press_feedback.dart';

export 'bistre_color_picker_controls.dart' show BistreColorContrastLedger;

/// Anchored compact color picker popover button (`268 px` wide, zero layout shift).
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
  final Widget Function(BuildContext context, bool open, VoidCallback toggle)?
  triggerBuilder;

  @override
  State<BistreColorPickerButton> createState() =>
      _BistreColorPickerButtonState();
}

class _BistreColorPickerButtonState extends State<BistreColorPickerButton> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  void dispose() {
    _popover.dispose();
    super.dispose();
  }

  Color _swatchBorderColor(BistreThemeData theme, bool open) {
    if (theme.reducedEffects) return theme.borderControl;
    if (open) return theme.accentBrass;
    final onElevated =
        BistreAccentOption.contrastRatio(
          theme.borderControl,
          theme.bgElevated,
        ) >=
        3.0;
    final onSwatch =
        BistreAccentOption.contrastRatio(theme.borderControl, widget.color) >=
        3.0;
    return onElevated && onSwatch ? theme.borderControl : theme.inkSecondary;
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
                      child: DecoratedBox(
                        decoration: bistreBox(
                          color: widget.color,
                          radius: BistreRadius.chip,
                          borderColor: _swatchBorderColor(theme, open),
                          boxShadow: open && !theme.reducedEffects
                              ? [
                                  BoxShadow(
                                    color: theme.accentBrass,
                                    spreadRadius: 1.0,
                                  ),
                                ]
                              : null,
                        ),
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

/// Pure-widgets interactive HSV + OKLCH color picker (2D SV pad, hue bar, OKLCH lightness, hex).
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
  final ValueChanged<String>? onChangeEnd;
  final Color? contrastAgainst;
  final bool compact;

  @override
  State<BistreColorPicker> createState() => _BistreColorPickerState();
}

class _BistreColorPickerState extends State<BistreColorPicker> {
  late BistreHsv _hsv;
  final TextEditingController _hexCtrl = TextEditingController();
  final FocusNode _hexFocus = FocusNode();
  bool _hexInvalid = false, _frameEmitScheduled = false;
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
    if (oldWidget.color == widget.color) return;
    if (BistreHsv.colorToHex(widget.color) == _hsv.toHex()) return;
    _hsv = BistreHsv.fromColor(widget.color);
    if (!_hexFocus.hasFocus && !isImeComposing(_hexCtrl.value)) {
      _hexCtrl.text = _hsv.toHex();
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
    if (BistreAccentOption.tryParseHex(_hexCtrl.text) == null) {
      setState(() => _hexInvalid = true);
      return;
    }
    _onHexInputChanged(_hexCtrl.text);
  }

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

  Widget _buildHexAndContrastRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color currentColor,
  ) {
    final against = widget.contrastAgainst;
    final ratio = against == null
        ? null
        : BistreAccentOption.contrastRatio(currentColor, against);
    final apcaLc = against == null
        ? null
        : BistreAccentOption.apcaAbsLc(currentColor, against);
    final darkBg = against != null && against.computeLuminance() < 0.18;
    return bistreWrap(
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
        if (ratio != null && against != null)
          KeyedSubtree(
            key: const ValueKey<String>('color_picker_contrast_ledger'),
            child: Semantics(
              label: l10n.t(L10nKey.settingsAppearanceContrastRatio, {
                'ratio': ratio.toStringAsFixed(1),
              }),
              child: bistreRow([
                bistrePanel(
                  against,
                  radius: const BorderRadius.all(
                    Radius.circular(BistreRadius.r4),
                  ),
                  border: theme.borderHairline,
                  padding: BistreSpacing.xy(5, 2),
                  child: InkText.caption(
                    'Aa',
                    color: currentColor,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                ),
                BistreColorContrastLedger(
                  ratio: ratio,
                  apcaLc: apcaLc,
                  isDarkSurface: darkBg,
                ),
              ], spacing: 6),
            ),
          ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final currentColor = _hsv.toColor();
    final oklch = BistreHsv.oklchFromColor(currentColor);
    final content = bistreColumn([
      BistreColorSvPad(
        hsv: _hsv,
        height: widget.compact ? 120.0 : 136.0,
        semanticsLabel: l10n.t(L10nKey.settingsAppearanceColorSv),
        onHsvChanged: _updateHsv,
        onPointerCancel: _finishDrag,
      ),
      const SizedBox(height: BistreSpacing.s8),
      BistreColorLinearSlider(
        semanticsLabel: l10n.t(L10nKey.settingsAppearanceColorHue),
        value: _hsv.hue,
        max: 360.0,
        endValue: 359.0,
        smallStep: 5,
        largeStep: 30,
        semanticStep: 5,
        wrap: true,
        barHeight: 18,
        desktopHitHeight: 36,
        formatValue: (v) => '${v.round()}',
        bgPainter: LinearSpectrumPainter(
          colors: BistreHsv.hueSpectrumColors(),
          textDirection: dir,
        ),
        onValueChanged: (h, {required coalesce, commit = false}) => _updateHsv(
          BistreHsv(hue: h, saturation: _hsv.saturation, value: _hsv.value),
          coalesce: coalesce,
          commit: commit,
        ),
        onPointerCancel: _finishDrag,
      ),
      const SizedBox(height: BistreSpacing.s4),
      BistreColorLinearSlider(
        detectorKey: const ValueKey<String>('color_picker_oklch_lightness'),
        semanticsLabel: l10n.t(L10nKey.settingsAppearanceColorLightness),
        value: oklch.l,
        max: 1.0,
        smallStep: 0.02,
        largeStep: 0.10,
        semanticStep: 0.05,
        barHeight: 16,
        desktopHitHeight: 30,
        formatValue: (v) => '${(v * 100.0).round().clamp(0, 100)}%',
        bgPainter: LinearSpectrumPainter(
          colors: BistreHsv.oklchLightnessRampColors(oklch.c, oklch.h),
          textDirection: dir,
        ),
        onValueChanged: _applyOklchLightness,
        onPointerCancel: _finishDrag,
      ),
      const SizedBox(height: BistreSpacing.s8),
      _buildHexAndContrastRow(context, theme, l10n, currentColor),
      const SizedBox(height: BistreSpacing.s4),
      Directionality(
        textDirection: TextDirection.ltr,
        child: bistrePanel(
          theme.recessedSurfaceOn(theme.bgElevated),
          radius: const BorderRadius.all(Radius.circular(BistreRadius.r4)),
          padding: BistreSpacing.xy(8, 4),
          child: InkText.caption(
            'OKLCH  L ${(oklch.l * 100).round()}%  C ${oklch.c.toStringAsFixed(2)}  H ${oklch.h.round()}°',
            key: const ValueKey<String>('color_picker_oklch_readout'),
            color: theme.inkSecondary,
            tabularFigures: true,
            singleLine: true,
          ),
        ),
      ),
      if (_hexInvalid)
        QuillInlineError(
          message: l10n.t(L10nKey.settingsAppearanceInvalidHexColor),
        ),
    ]);
    return widget.compact ? content : FolioSurface(child: content);
  }
}
