import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/bistre_selection_controls.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';
import 'ink_primitive_painters.dart';
import 'ink_text_style.dart';
import 'quill_input_helpers.dart';

export '../controls/bistre_interactive.dart' show joinSemanticsLabel;
export 'bistre_panel_header.dart' show BistrePanelHeader;
export 'ink_primitive_painters.dart'
    show
        BistreIconTintScope,
        FolioOverlayController,
        ImeSubmitGuard,
        WaxSealStatus;
export 'ink_text_style.dart' show InkTextRole;
export 'quill_input_helpers.dart'
    show
        BistreTextEditingControllerExt,
        QuillInlineError,
        QuillSelectionGestureDetectorBuilder,
        isImeComposing,
        isPrimaryFocusImeComposing;

/// 1. `BistreScaffold`: Edge-to-edge inset-safe page shell (Android 15/16 compliant).
class BistreScaffold extends StatelessWidget {
  const BistreScaffold({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
  });

  final Widget header, body, footer;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        pad = MediaQuery.paddingOf(context),
        insets = MediaQuery.viewInsetsOf(context);
    return ColoredBox(
      color: theme.bgCanvas,
      child: pad
          .copyWith(
            bottom: insets.bottom > pad.bottom ? insets.bottom : pad.bottom,
          )
          .pad(
            bistreColumn([
              header,
              const FolioDivider(),
              body.exp,
              footer,
            ], max: true),
          ),
    );
  }
}

enum FolioTone { canvas, surface, elevated }

/// 2. `FolioSurface`: Tonal paper container with subtle 1px hairline border.
class FolioSurface extends StatelessWidget {
  const FolioSurface({
    super.key,
    required this.child,
    this.tone = FolioTone.surface,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s12),
    this.borderRadius = BistreRadius.r10,
    this.customBorderRadius,
    this.bordered = true,
    this.boxShadow,
  });

  final Widget child;
  final FolioTone tone;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final BorderRadiusGeometry? customBorderRadius;
  final bool bordered;
  final List<BoxShadow>? boxShadow;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: switch (tone) {
          FolioTone.canvas => theme.bgCanvas,
          FolioTone.surface => theme.bgSurface,
          FolioTone.elevated => theme.bgElevated,
        },
        borderRadius: customBorderRadius ?? BistreRadius.circular(borderRadius),
        border: bordered
            ? Border.all(
                color: tone == FolioTone.elevated && theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
              )
            : null,
        boxShadow: boxShadow,
      ),
      child: padding.pad(child),
    );
  }
}

/// 3. `InkText`: Semantic text primitive bound to Sepia Book typography & contrast tokens.
class InkText extends StatelessWidget {
  const InkText(
    this.data, {
    super.key,
    this.role = InkTextRole.bodyProse,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  });

  const InkText.caption(
    this.data, {
    super.key,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.captionMeta;

  const InkText.label(
    this.data, {
    super.key,
    this.color,
    this.maxLines,
    this.overflow,
    this.softWrap,
    this.singleLine = false,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.labelStrong,
       fontWeight = null,
       textAlign = null;

  const InkText.compact(
    this.data, {
    super.key,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.bodyCompact;

  const InkText.title(
    this.data, {
    super.key,
    this.color,
    this.singleLine = false,
    this.textAlign,
    this.textDirection,
    this.isHeader = true,
    this.tabularFigures = false,
  }) : role = InkTextRole.titleMedium,
       fontWeight = null,
       maxLines = null,
       overflow = null,
       softWrap = null;

  final String data;
  final InkTextRole role;
  final Color? color;
  final FontWeight? fontWeight;
  final int? maxLines;
  final TextOverflow? overflow;
  final bool singleLine, isHeader, tabularFigures;
  final bool? softWrap;
  final TextAlign? textAlign;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      data,
      style: resolveInkTextStyle(
        role,
        BistreTheme.of(context),
        color: color,
        boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
        fontWeight: fontWeight,
        tabularFigures: tabularFigures,
      ),
      maxLines: maxLines ?? (singleLine ? 1 : null),
      overflow: overflow ?? (singleLine ? TextOverflow.ellipsis : null),
      softWrap: softWrap,
      textAlign: textAlign,
      textDirection:
          textDirection ??
          (role == InkTextRole.codeBlock || role == InkTextRole.kbdKey
              ? TextDirection.ltr
              : null),
    );
    return isHeader ? Semantics(header: true, child: text) : text;
  }
}

/// 4. `EngravedButton`: Keyboard-focusable, zero-latency primary/secondary action button.
class EngravedButton extends StatefulWidget {
  const EngravedButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.destructive = false,
    this.tonal = false,
    this.leading,
    this.icon,
    this.iconSize,
    this.iconColor,
    this.trailing,
    this.compact = false,
    this.pill = false,
    this.semanticsLabel,
    this.expanded,
    this.selected,
    this.inMutuallyExclusiveGroup,
    this.focusNode,
  });

  final String label;
  final String? semanticsLabel;
  final Widget? leading, trailing;
  final VoidCallback? onPressed;
  final bool primary, destructive, tonal, compact, pill;
  final BistreUiIcon? icon;
  final double? iconSize;
  final Color? iconColor;
  final bool? expanded, selected, inMutuallyExclusiveGroup;
  final FocusNode? focusNode;

  @override
  State<EngravedButton> createState() => _EngravedButtonState();
}

class _EngravedButtonState extends State<EngravedButton> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        enabled = widget.onPressed != null,
        minH = widget.pill ? 24.0 : (widget.compact ? 34.0 : 38.0),
        tapSize = widget.pill
            ? (isPhoneWidth(context)
                  ? 48.0
                  : (minTapTarget > 44.0 ? minTapTarget : 44.0))
            : minTapTarget;

    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return TapTargetExpander(
      minSize: tapSize,
      child: HoverHint(
        message: widget.semanticsLabel ?? '',
        child: BistreInteractive(
          enabled: enabled,
          focusNode: widget.focusNode,
          showDefaultFocusRing: false,
          onTap: widget.onPressed,
          semanticsLabel: widget.semanticsLabel ?? widget.label,
          expanded: widget.expanded,
          selected: widget.selected,
          inMutuallyExclusiveGroup: widget.inMutuallyExclusiveGroup,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (context, hovered, focused) {
            // Disabled buttons stay legible: no fill, visible outline, muted ink (zero saveLayer).
            final destructiveTint = BistreHsv.blendOver(
              theme.statusErr.withValues(
                alpha: _pressed
                    ? (theme.isDark ? 0.22 : 0.14)
                    : hovered
                    ? (theme.isDark ? 0.16 : 0.10)
                    : (theme.isDark ? 0.10 : 0.05),
              ),
              theme.bgElevated,
            );
            final bg = !enabled
                ? theme.bgElevated.withValues(alpha: 0)
                : widget.primary
                ? (_pressed || hovered
                      ? opaqueStateFill(
                          theme.accentWax,
                          onFill: theme.onAccentWax,
                          amount: _pressed ? 0.14 : 0.07,
                        )
                      : theme.accentWax)
                : widget.destructive
                ? destructiveTint
                : widget.tonal
                ? (hovered || _pressed
                      ? theme.bgElevated
                      : BistreHsv.blendOver(
                          theme.bgCanvas.withValues(
                            alpha: theme.isDark ? 0.55 : 0.65,
                          ),
                          theme.bgSurface,
                        ))
                : (hovered || _pressed
                      ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
                      : theme.bgElevated);
            final baseFg = !enabled
                ? theme.inkMuted
                : widget.primary
                ? theme.onAccentWax
                : widget.destructive
                ? theme.statusErr
                : theme.inkPrimary;
            final fg = !enabled || widget.primary || (!_pressed && !hovered)
                ? baseFg
                : baseFg.withValues(alpha: baseFg.a * (_pressed ? 0.84 : 0.93));
            final outline = !enabled
                ? theme.borderHairline
                : widget.primary
                ? bg
                : widget.destructive
                ? theme.statusErr
                : (widget.tonal || widget.pill) && !theme.reducedEffects
                ? (hovered || _pressed
                      ? theme.borderControl
                      : theme.borderHairline)
                : theme.borderControl;
            final secondaryFocus = focused && !widget.primary;
            final leadingWidget =
                widget.leading ??
                BistreIcon.optional(
                  widget.icon,
                  size: widget.iconSize ?? (widget.compact ? 13 : 14),
                  color:
                      widget.iconColor ??
                      (widget.primary
                          ? fg
                          : widget.destructive
                          ? theme.statusErr
                          : theme.inkSecondary),
                );
            Widget tint(Widget w) =>
                enabled ? w : BistreIconTintScope(color: fg, child: w);
            return Listener(
              onPointerDown: enabled ? (_) => _setPressed(true) : null,
              onPointerUp: (_) => _setPressed(false),
              onPointerCancel: (_) => _setPressed(false),
              child: EaseDecoration(
                decoration: bistreBox(
                  color: bg,
                  radius: widget.pill
                      ? BistreRadius.full
                      : BistreRadius.control,
                  borderColor: secondaryFocus ? theme.accentBrass : outline,
                  borderWidth: secondaryFocus ? 2 : 1,
                  boxShadow: !enabled || !widget.primary
                      ? null
                      : focused
                      ? dualFocusRingShadows(
                          theme,
                          baseShadows: theme.cardShadow,
                        )
                      : theme.cardShadow,
                ),
                child:
                    (widget.pill
                            ? BistreSpacing.xy(10, 3)
                            : BistreSpacing.xy(
                                widget.compact ? 12 : 14,
                                widget.compact
                                    ? 6.0 * textScaleOf(context).clamp(1.0, 2.0)
                                    : 8.0,
                              ))
                        .pad(
                          Center(
                            widthFactor: 1,
                            heightFactor: 1,
                            child: bistreRow([
                              if (leadingWidget != null) ...[
                                tint(leadingWidget),
                                if (widget.label.isNotEmpty)
                                  const SizedBox(width: 7),
                              ],
                              if (widget.label.isNotEmpty)
                                (widget.pill
                                        ? InkText.caption(
                                            widget.label,
                                            color: fg,
                                            fontWeight: FontWeight.w600,
                                            singleLine: true,
                                            softWrap: false,
                                          )
                                        : InkText.label(
                                            widget.label,
                                            color: fg,
                                            singleLine: true,
                                            softWrap: false,
                                          ))
                                    .flexible,
                              if (widget.trailing != null) ...[
                                const SizedBox(width: 6),
                                tint(widget.trailing!),
                              ],
                            ]),
                          ),
                        ),
              ).constrain(minHeight: minH, minWidth: 40),
            );
          },
        ),
      ),
    );
  }
}

/// 5. `WaxSealBadge`: Status seal conveying meaning by engraved glyph + text (never color alone).
class WaxSealBadge extends StatelessWidget {
  const WaxSealBadge({
    super.key,
    required this.label,
    this.status = WaxSealStatus.ok,
    this.tabularFigures = false,
  });

  final String label;
  final WaxSealStatus status;
  final bool tabularFigures;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = switch (status) {
      WaxSealStatus.ok => theme.statusOk,
      WaxSealStatus.warn => theme.statusWarn,
      WaxSealStatus.error => theme.statusErr,
      WaxSealStatus.neutral => theme.inkSecondary,
    };
    final fill = BistreHsv.blendOver(
      accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
      theme.bgSurface,
    );
    final border = theme.reducedEffects
        ? accent
        : accent.withValues(alpha: theme.isDark ? 0.42 : 0.34);

    return Semantics(
      label: label,
      child: bistrePanel(
        fill,
        radius: BistreRadius.full,
        border: border,
        padding: BistreSpacing.xy(10, 4),
        child: bistreRow([
          CustomPaint(
            size: const Size.square(10),
            painter: SealGlyphPainter(color: accent, status: status),
          ),
          InkText.caption(
            label,
            color: accent,
            singleLine: true,
            tabularFigures: tabularFigures,
          ).flexible,
        ], spacing: BistreSpacing.s8),
      ),
    );
  }
}

/// 6. `QuillInput`: Pure `EditableText` composer safe for Vietnamese Telex/VNI & CJK IMEs.
class QuillInput extends StatefulWidget {
  const QuillInput({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.semanticsLabel,
    required this.onSubmitted,
    this.onChanged,
    this.maxLines = 5,
    this.minLines = 1,
    this.placeholderMaxLines,
    this.submitOnEnter = true,
    this.obscureText = false,
    this.frameless = false,
    this.showFocusBorder = true,
    this.compact = false,
    this.tonal = false,
    this.inset = false,
    this.onTapOutside,
    this.tapRegionGroupId = EditableText,
    this.errorText,
    this.hasError = false,
    this.contentInsertionConfiguration,
    this.leading,
    this.trailing,
    this.textDirection,
    this.technical = false,
  }) : assert(
         semanticsLabel != '',
         'QuillInput requires a non-empty semanticsLabel.',
       );

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder, semanticsLabel;
  final VoidCallback onSubmitted;
  final ValueChanged<String>? onChanged;
  final int maxLines, minLines;
  final int? placeholderMaxLines;
  final bool submitOnEnter, obscureText, frameless, compact, tonal, inset;
  final bool hasError, showFocusBorder, technical;
  final TapRegionCallback? onTapOutside;
  final Object tapRegionGroupId;
  final String? errorText;
  final ContentInsertionConfiguration? contentInsertionConfiguration;
  final Widget? leading, trailing;
  final TextDirection? textDirection;

  @override
  State<QuillInput> createState() => _QuillInputState();
}

class _QuillInputState extends State<QuillInput>
    implements TextSelectionGestureDetectorBuilderDelegate {
  final GlobalKey<EditableTextState> _editableTextKey =
      GlobalKey<EditableTextState>();
  final BistreSelectionControls _selectionControls = BistreSelectionControls();
  late final TextSelectionGestureDetectorBuilder
  _selectionGestureDetectorBuilder = QuillSelectionGestureDetectorBuilder(
    delegate: this,
    focusNode: () => widget.focusNode,
  );
  bool _focused = false, _wasEmpty = true;
  late final IdleCursorController _idleCursor = IdleCursorController(
    onChanged: _refreshIfMounted,
  );
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();

  void _refreshIfMounted() {
    if (mounted) setState(() {});
  }

  @override
  GlobalKey<EditableTextState> get editableTextKey => _editableTextKey;

  @override
  bool get forcePressEnabled => false;

  @override
  bool get selectionEnabled => true;

  @override
  void initState() {
    super.initState();
    assert(
      widget.semanticsLabel.trim().isNotEmpty,
      'QuillInput requires a non-empty semanticsLabel.',
    );
    _focused = widget.focusNode.hasFocus;
    _wasEmpty = widget.controller.text.isEmpty;
    _imeGuard.observeComposing(isImeComposing(widget.controller.value));
    widget.focusNode.addListener(_onFocusChange);
    widget.controller.addListener(_onControllerChange);
    _idleCursor.wake(focused: _focused);
  }

  @override
  void didUpdateWidget(QuillInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
      _onFocusChange();
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChange);
      widget.controller.addListener(_onControllerChange);
      _imeGuard
        ..reset()
        ..observeComposing(isImeComposing(widget.controller.value));
    }
    _wasEmpty = widget.controller.text.isEmpty;
  }

  @override
  void dispose() {
    _idleCursor.dispose();
    _imeGuard.reset();
    widget.focusNode.removeListener(_onFocusChange);
    widget.controller.removeListener(_onControllerChange);
    super.dispose();
  }

  void _onFocusChange() {
    if (_focused == widget.focusNode.hasFocus) return;
    _focused = widget.focusNode.hasFocus;
    _idleCursor.wake(focused: _focused);
    _refreshIfMounted();
  }

  void _onControllerChange() {
    _imeGuard.observeComposing(isImeComposing(widget.controller.value));
    _idleCursor.wake(focused: _focused);
    // Only the placeholder visibility depends on empty/non-empty; skip rebuilds on ordinary typing.
    final isEmpty = widget.controller.text.isEmpty;
    if (isEmpty != _wasEmpty) setState(() => _wasEmpty = isEmpty);
  }

  KeyEventResult _handleKeyEvent(FocusNode _, KeyEvent event) =>
      handleQuillSubmitKeyEvent(
        event: event,
        value: widget.controller.value,
        submitOnEnter: widget.submitOnEnter,
        imeGuard: _imeGuard,
        onWakeCursor: () => _idleCursor.wake(focused: _focused),
        onSubmitted: widget.onSubmitted,
      );

  Widget _buildFramedSurface(
    BistreThemeData theme,
    Widget surface, {
    required bool hasError,
    required double vPad,
    required bool hasLeading,
    required bool hasTrailing,
  }) {
    final softInset = widget.inset && !theme.reducedEffects;
    final fill = !_focused && softInset
        ? (widget.tonal
              ? BistreHsv.blendOver(
                  theme.bgCanvas.withValues(alpha: theme.isDark ? 0.58 : 0.72),
                  theme.bgSurface,
                )
              : BistreHsv.blendOver(
                  theme.bgCanvas.withValues(alpha: theme.isDark ? 0.55 : 0.65),
                  theme.bgElevated,
                ))
        : (widget.tonal && !_focused && !theme.reducedEffects
              ? BistreHsv.blendOver(
                  theme.bgCanvas.withValues(alpha: theme.isDark ? 0.68 : 0.78),
                  theme.bgSurface,
                )
              : theme.bgElevated);
    final ringColor = hasError ? theme.statusErr : theme.accentBrass;
    final focusShadow = _focused && !theme.reducedEffects
        ? <BoxShadow>[
            BoxShadow(
              color: ringColor.withValues(
                alpha: softInset
                    ? (theme.isDark ? 0.26 : 0.18)
                    : (theme.isDark ? 0.16 : 0.10),
              ),
              blurRadius: softInset ? 6 : 8,
              spreadRadius: softInset ? 1.5 : 0,
            ),
          ]
        : null;
    final restingBorder = softInset
        ? theme.borderHairline
        : theme.borderControl;
    final decoration = bistreBox(
      color: fill,
      radius: BistreRadius.card,
      borderColor: hasError
          ? theme.statusErr
          : (_focused ? theme.accentBrass : restingBorder),
      borderWidth: _focused ? 1.5 : 1,
      boxShadow: focusShadow,
    );
    final padded = BistreSpacing.only(
      s: hasLeading ? 10 : BistreSpacing.s12,
      e: hasTrailing ? BistreSpacing.s4 : BistreSpacing.s12,
      t: vPad,
      b: vPad,
    ).pad(surface);
    return widget.inset
        ? EaseDecoration(decoration: decoration, child: padded)
        : DecoratedBox(decoration: decoration, child: padded);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isEmpty = _wasEmpty = widget.controller.text.isEmpty;
    // A one-line field always submits on Enter (`submitOnEnter` only shapes the
    // multi-line composer, where Enter may also add a line).
    final singleLine = widget.obscureText || widget.maxLines == 1;
    final editorStack = Stack(
      alignment: !widget.obscureText && widget.minLines > 1
          ? AlignmentDirectional.topStart
          : AlignmentDirectional.centerStart,
      children: [
        if (isEmpty)
          QuillPlaceholder(
            text: widget.placeholder,
            maxLines: widget.obscureText
                ? 1
                : (widget.placeholderMaxLines ?? widget.maxLines),
          ),
        Semantics(
          label: widget.semanticsLabel,
          child: EditableText(
            key: _editableTextKey,
            controller: widget.controller,
            focusNode: widget.focusNode,
            style: BistreTypography.bodyProse(
              theme.inkPrimary,
              config: theme.typography,
            ),
            cursorColor: theme.accentWax,
            backgroundCursorColor: theme.bgSurface,
            showCursor: _idleCursor.visible,
            selectionColor: theme.selectionFill,
            selectionControls: _selectionControls,
            contextMenuBuilder: buildBistreEditableContextMenu,
            rendererIgnoresPointer: true,
            mouseCursor: MouseCursor.defer,
            textDirection:
                widget.textDirection ??
                (widget.technical ? TextDirection.ltr : null),
            maxLines: widget.obscureText ? 1 : widget.maxLines,
            minLines: widget.obscureText ? 1 : widget.minLines,
            obscureText: widget.obscureText,
            keyboardType: widget.obscureText
                ? TextInputType.visiblePassword
                : singleLine
                ? TextInputType.text
                : TextInputType.multiline,
            textInputAction: singleLine
                ? TextInputAction.done
                : TextInputAction.newline,
            enableSuggestions: !widget.obscureText && !widget.technical,
            autocorrect: !widget.obscureText && !widget.technical,
            onChanged: widget.onChanged,
            onSubmitted: singleLine
                ? (_) {
                    if (!isImeComposing(widget.controller.value) &&
                        !_imeGuard.recentlyEndedComposing()) {
                      widget.onSubmitted();
                    }
                  }
                : null,
            onTapOutside: widget.onTapOutside,
            groupId: widget.tapRegionGroupId,
            contentInsertionConfiguration: widget.contentInsertionConfiguration,
          ),
        ),
      ],
    );

    Widget wrapEditor(Widget child) => Listener(
      onPointerDown: (_) => _idleCursor.wake(focused: _focused),
      child: MouseRegion(
        cursor: SystemMouseCursors.text,
        child: _selectionGestureDetectorBuilder.buildGestureDetector(
          behavior: HitTestBehavior.opaque,
          child: child,
        ),
      ),
    );

    final vPad = widget.compact ? 7.0 : 10.0;
    final leading = widget.leading, trailing = widget.trailing;
    Widget surface = leading == null && trailing == null
        ? editorStack
        : bistreRow(
            [
              if (leading != null) leading,
              wrapEditor(editorStack).exp,
              if (trailing != null) trailing,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          );
    final err = widget.errorText;
    final hasError = widget.hasError || (err != null && err.isNotEmpty);
    if (!widget.frameless) {
      surface = _buildFramedSurface(
        theme,
        surface,
        hasError: hasError,
        vPad: vPad,
        hasLeading: leading != null,
        hasTrailing: trailing != null,
      );
    } else if (_focused && widget.showFocusBorder) {
      surface = buildQuillFramelessFocusBorder(surface, theme.accentBrass);
    }
    if (leading == null && trailing == null) surface = wrapEditor(surface);

    final field = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleKeyEvent,
      child: surface,
    );
    if (err == null || err.isEmpty) return field;
    return bistreColumn([field, QuillInlineError(message: err)]);
  }
}

/// 7. `FolioDivider`: Subtle 1px translucent hairline divider.
class FolioDivider extends StatelessWidget {
  const FolioDivider({super.key, this.vertical = false});

  final bool vertical;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: vertical ? 1 : double.infinity,
    height: vertical ? double.infinity : 1,
    child: ColoredBox(color: BistreTheme.of(context).borderHairline),
  );
}

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics & focus ring.
class InkChip extends StatelessWidget {
  const InkChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.semanticsLabel,
    this.tooltip,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final String? semanticsLabel, tooltip;

  /// Drawn before the label (a format chip's shape).
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: tooltip ?? semanticsLabel ?? label,
        child: BistreInteractive(
          onTap: onSelected,
          selected: selected,
          semanticsLabel: semanticsLabel ?? label,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (context, hovered, _) => EaseDecoration(
            decoration: bistreBox(
              color: selected
                  ? theme.bgElevated
                  : (hovered
                        ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                        : theme.bgSurface),
              borderColor: selected
                  ? theme.accentBrass
                  : (hovered || theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline),
              borderWidth: selected ? 1.5 : 1,
              radius: BistreRadius.control,
              boxShadow: selected ? theme.cardShadow : null,
            ),
            child: BistreSpacing.xy(BistreSpacing.s12, 6).pad(
              Center(
                widthFactor: 1,
                heightFactor: 1,
                child: bistreRow([
                  if (leading case final lead?) lead,
                  InkText.caption(
                    label,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ).flexible,
                ], spacing: 6),
              ),
            ),
          ).constrain(minHeight: 36, minWidth: 36),
        ),
      ),
    );
  }
}

/// 9. `FolioOverlay`: `OverlayPortal`-backed modal/popover with Escape dismissal. With a
/// [FolioOverlayController] it fades out on close.
class FolioOverlay extends StatelessWidget {
  const FolioOverlay({
    super.key,
    required this.controller,
    required this.overlayBuilder,
    required this.child,
  });

  final OverlayPortalController controller;
  final WidgetBuilder overlayBuilder;
  final Widget child;

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: controller,
    overlayChildBuilder: (ctx) =>
        buildFolioOverlayChild(ctx, controller, overlayBuilder),
    child: child,
  );
}

/// 10. `EngravedIcon`: Resolution-independent GPU `ui.Picture` renderer for pre-compiled
/// `.vec` (`vector_graphics`) icons. Draws crisp mathematical vector paths directly at
/// native display DPR (avoiding `VectorGraphic`'s default low-res raster cache & bilinear blur)
/// while supporting both monochrome ink tinting and full-color AI lab marks.
class EngravedIcon extends StatelessWidget {
  const EngravedIcon({
    super.key,
    required this.assetPath,
    required this.semanticsLabel,
    this.size = 28,
    this.color,
  });

  final String assetPath, semanticsLabel;
  final double size;
  final Color? color;

  /// Releases cached exact-DPR tinted icon textures (called on OS memory pressure).
  static void clearRasterCache() => clearEngravedVectorRasterCache();

  @override
  Widget build(BuildContext context) => EngravedVectorPicture(
    assetPath: assetPath,
    semanticsLabel: semanticsLabel,
    size: size,
    color: color,
  );
}
