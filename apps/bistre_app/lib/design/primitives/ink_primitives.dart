import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/bistre_selection_controls.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart' show TapTargetExpander, minTapTarget;
import 'ink_primitive_painters.dart';

export 'ink_primitive_painters.dart'
    show
        BistreIconTintScope,
        FolioOverlayController,
        ImeSubmitGuard,
        WaxSealStatus;

/// True while an OS IME (Vietnamese Telex/VNI, CJK, Korean Hangul) holds a non-empty
/// active composing range. Ignores collapsed placeholder ranges.
bool isImeComposing(TextEditingValue value) =>
    value.composing.isValid && !value.composing.isCollapsed;

/// Whether the currently focused `EditableText` has an active IME composition.
bool isPrimaryFocusImeComposing() {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null || !ctx.mounted) return false;
  final editable = ctx.findAncestorWidgetOfExactType<EditableText>();
  return editable != null && isImeComposing(editable.controller.value);
}

class QuillSelectionGestureDetectorBuilder
    extends TextSelectionGestureDetectorBuilder {
  QuillSelectionGestureDetectorBuilder({
    required super.delegate,
    required FocusNode Function() focusNode,
  }) : _focusNode = focusNode;

  final FocusNode Function() _focusNode;

  @override
  void onSingleTapUp(TapDragUpDetails details) {
    super.onSingleTapUp(details);
    final node = _focusNode();
    if (!node.hasFocus) node.requestFocus();
  }
}

/// 1. `BistreScaffold`: Edge-to-edge inset-safe page shell (Android 15/16 compliant).
class BistreScaffold extends StatelessWidget {
  const BistreScaffold({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
  });

  final Widget header;
  final Widget body;
  final Widget footer;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final pad = MediaQuery.paddingOf(context);
    final insets = MediaQuery.viewInsetsOf(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final bottomAvoidance = insets.bottom > pad.bottom
        ? insets.bottom
        : pad.bottom;

    return ColoredBox(
      color: theme.bgCanvas,
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          top: pad.top,
          start: isRtl ? pad.right : pad.left,
          end: isRtl ? pad.left : pad.right,
          bottom: bottomAvoidance,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            const FolioDivider(),
            Expanded(child: body),
            footer,
          ],
        ),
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
    this.borderRadius = 10,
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
    final color = switch (tone) {
      FolioTone.canvas => theme.bgCanvas,
      FolioTone.surface => theme.bgSurface,
      FolioTone.elevated => theme.bgElevated,
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        borderRadius: customBorderRadius ?? BorderRadius.circular(borderRadius),
        border: bordered ? Border.all(color: theme.borderHairline) : null,
        boxShadow: boxShadow,
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

enum InkTextRole {
  titleLarge,
  titleMedium,
  bodyProse,
  bodyCompact,
  labelStrong,
  captionMeta,
  codeBlock,
}

/// 3. `InkText`: Semantic text primitive bound to Sepia Book typography & contrast tokens.
class InkText extends StatelessWidget {
  const InkText(
    this.data, {
    super.key,
    this.role = InkTextRole.bodyProse,
    this.color,
    this.maxLines,
    this.overflow,
    this.softWrap,
    this.textAlign,
  });

  final String data;
  final InkTextRole role;
  final Color? color;
  final int? maxLines;
  final TextOverflow? overflow;
  final bool? softWrap;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final baseColor =
        color ??
        switch (role) {
          InkTextRole.captionMeta => theme.inkMuted,
          InkTextRole.labelStrong => theme.inkSecondary,
          _ => theme.inkPrimary,
        };
    final cfg = theme.typography;
    final styleBuilder = switch (role) {
      InkTextRole.titleLarge => BistreTypography.titleLarge,
      InkTextRole.titleMedium => BistreTypography.titleMedium,
      InkTextRole.bodyProse => BistreTypography.bodyProse,
      InkTextRole.bodyCompact => BistreTypography.bodyCompact,
      InkTextRole.labelStrong => BistreTypography.labelStrong,
      InkTextRole.captionMeta => BistreTypography.captionMeta,
      InkTextRole.codeBlock => BistreTypography.codeBlock,
    };
    final style = styleBuilder(baseColor, config: cfg);

    final boldText = MediaQuery.maybeBoldTextOf(context) ?? false;
    final effectiveStyle = !boldText
        ? style
        : style.copyWith(
            fontWeight: switch (style.fontWeight) {
              FontWeight.w400 || null => FontWeight.w600,
              FontWeight.w500 => FontWeight.w700,
              final other => other,
            },
          );

    return Text(
      data,
      style: effectiveStyle,
      maxLines: maxLines,
      overflow: overflow,
      softWrap: softWrap,
      textAlign: textAlign,
    );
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
    this.leading,
    this.trailing,
    this.compact = false,
    this.semanticsLabel,
    this.expanded,
  });

  final String label;

  /// A small mark after the label, such as the chevron of a picker that opens a list.
  final Widget? trailing;

  /// A fuller name when [label] is shortened (e.g. `Auto` for `Thinking: Auto`): screen
  /// readers announce it and a hover hint shows it.
  final String? semanticsLabel;
  final VoidCallback? onPressed;
  final bool primary;
  final bool destructive;
  final Widget? leading;
  final bool compact;
  final bool? expanded;

  @override
  State<EngravedButton> createState() => _EngravedButtonState();
}

class _EngravedButtonState extends State<EngravedButton> {
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  void _invoke() {
    widget.onPressed?.call();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = widget.onPressed != null;
    // Disabled buttons stay legible: no fill, but a visible outline and muted ink (never just
    // a faded primary fill). Modulate colors directly so hover/press allocate zero `saveLayer`.
    final alphaScale = !enabled
        ? 1.0
        : _pressed
        ? 0.84
        : _hovered
        ? 0.93
        : 1.0;
    final baseBg = !enabled
        ? theme.bgElevated.withValues(alpha: 0)
        : widget.primary
        ? theme.accentWax
        : (_hovered || _pressed
              ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
              : theme.bgElevated);
    final bg = alphaScale == 1.0 || !widget.primary
        ? baseBg
        : baseBg.withValues(alpha: baseBg.a * alphaScale);
    final baseFg = !enabled
        ? theme.inkMuted
        : widget.primary
        ? theme.onAccentWax
        : widget.destructive
        ? theme.statusErr
        : theme.inkPrimary;
    final fg = alphaScale == 1.0
        ? baseFg
        : baseFg.withValues(alpha: baseFg.a * alphaScale);
    final outline = !enabled
        ? theme.borderHairline
        : widget.primary
        ? bg
        : widget.destructive
        ? theme.statusErr
        : theme.borderControl;
    Widget tint(Widget w) =>
        enabled ? w : BistreIconTintScope(color: fg, child: w);
    final minH = widget.compact ? 34.0 : 38.0;

    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: widget.semanticsLabel ?? '',
        child: PressFeedback(
          enabled: enabled,
          child: Semantics(
            button: true,
            enabled: enabled,
            label: widget.semanticsLabel ?? widget.label,
            expanded: widget.expanded,
            child: FocusableActionDetector(
              enabled: enabled,
              mouseCursor: enabled
                  ? SystemMouseCursors.click
                  : SystemMouseCursors.basic,
              // Focus highlight fires only in keyboard (traditional) highlight mode, so the brass ring
              // never appears after a pointer click.
              onShowFocusHighlight: (v) => setState(() => _focused = v),
              onShowHoverHighlight: (v) => setState(() => _hovered = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    _invoke();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                onTapDown: enabled
                    ? (_) => setState(() => _pressed = true)
                    : null,
                onTapUp: enabled
                    ? (_) {
                        setState(() => _pressed = false);
                        _invoke();
                      }
                    : null,
                onTapCancel: () => setState(() => _pressed = false),
                child: DefaultSelectionStyle.merge(
                  mouseCursor: MouseCursor.defer,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: minH, minWidth: 40),
                    child: EaseDecoration(
                      decoration: BoxDecoration(
                        color: bg,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: _focused ? theme.accentBrass : outline,
                          width: _focused ? 2 : 1,
                        ),
                        boxShadow: enabled && widget.primary
                            ? theme.cardShadow
                            : null,
                      ),
                      child: Padding(
                        padding: EdgeInsetsDirectional.symmetric(
                          horizontal: widget.compact ? 12 : 14,
                          vertical: widget.compact ? 6 : 8,
                        ),
                        child: Center(
                          widthFactor: 1,
                          heightFactor: 1,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.leading != null) ...[
                                tint(widget.leading!),
                                if (widget.label.isNotEmpty)
                                  const SizedBox(width: 7),
                              ],
                              if (widget.label.isNotEmpty)
                                Flexible(
                                  child: InkText(
                                    widget.label,
                                    role: InkTextRole.labelStrong,
                                    color: fg,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              if (widget.trailing != null) ...[
                                const SizedBox(width: 6),
                                tint(widget.trailing!),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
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
  });

  final String label;
  final WaxSealStatus status;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = switch (status) {
      WaxSealStatus.ok => theme.statusOk,
      WaxSealStatus.warn => theme.statusWarn,
      WaxSealStatus.error => theme.statusErr,
      WaxSealStatus.neutral => theme.inkSecondary,
    };

    return Semantics(
      label: label,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgSurface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: accent),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s12,
            vertical: 6,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CustomPaint(
                size: const Size.square(10),
                painter: SealGlyphPainter(color: accent, status: status),
              ),
              const SizedBox(width: BistreSpacing.s8),
              Flexible(
                child: InkText(
                  label,
                  role: InkTextRole.captionMeta,
                  color: accent,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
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
    required this.onSubmitted,
    this.onChanged,
    this.maxLines = 5,
    this.minLines = 1,
    this.submitOnEnter = true,
    this.obscureText = false,
    this.frameless = false,
    this.compact = false,
    this.onTapOutside,
    this.tapRegionGroupId = EditableText,
    this.semanticsLabel,
    this.contentInsertionConfiguration,
    this.trailing,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final VoidCallback onSubmitted;
  final ValueChanged<String>? onChanged;
  final int maxLines;
  final int minLines;
  final bool submitOnEnter;
  final bool obscureText;
  final bool frameless;
  final bool compact;
  final TapRegionCallback? onTapOutside;
  final Object tapRegionGroupId;
  final String? semanticsLabel;
  final ContentInsertionConfiguration? contentInsertionConfiguration;
  final Widget? trailing;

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

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    _idleCursor.wake(focused: _focused);
    if (event.logicalKey != LogicalKeyboardKey.enter) {
      return KeyEventResult.ignored;
    }
    // Never intercept Enter while an IME composition (Vietnamese/CJK) is active.
    if (isImeComposing(widget.controller.value)) {
      return KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance;
    if (keys.isShiftPressed) return KeyEventResult.ignored;
    // Ctrl+Enter (Cmd+Enter) always submits; plain Enter only when [submitOnEnter].
    if (!widget.submitOnEnter &&
        !keys.isControlPressed &&
        !keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (_imeGuard.recentlyEndedComposing()) {
      return KeyEventResult.handled;
    }
    widget.onSubmitted();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isEmpty = widget.controller.text.isEmpty;
    _wasEmpty = isEmpty;

    final topAlign = !widget.obscureText && widget.minLines > 1;
    final wrapsPlaceholder = !widget.obscureText && widget.maxLines > 1;
    // A one-line field always submits on Enter (`submitOnEnter` only shapes the
    // multi-line composer, where Enter may also add a line).
    final singleLine = widget.obscureText || widget.maxLines == 1;
    final editorStack = Stack(
      alignment: topAlign
          ? AlignmentDirectional.topStart
          : AlignmentDirectional.centerStart,
      children: [
        if (isEmpty)
          IgnorePointer(
            // The field carries the name; the drawn placeholder is not read twice.
            child: ExcludeSemantics(
              child: InkText(
                widget.placeholder,
                role: InkTextRole.bodyCompact,
                color: theme.inkMuted,
                maxLines: wrapsPlaceholder ? widget.maxLines : 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        Semantics(
          label: widget.semanticsLabel ?? widget.placeholder,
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
            enableSuggestions: !widget.obscureText,
            autocorrect: !widget.obscureText,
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
    final trailing = widget.trailing;
    Widget surface = trailing == null
        ? editorStack
        : Row(
            children: [
              Expanded(child: wrapEditor(editorStack)),
              const SizedBox(width: BistreSpacing.s4),
              trailing,
            ],
          );
    if (!widget.frameless) {
      surface = DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: _focused ? theme.accentBrass : theme.borderControl,
            width: _focused ? 1.8 : 1,
          ),
        ),
        child: Padding(
          padding: EdgeInsetsDirectional.only(
            start: BistreSpacing.s12,
            end: trailing == null ? BistreSpacing.s12 : BistreSpacing.s4,
            top: vPad,
            bottom: vPad,
          ),
          child: surface,
        ),
      );
    }
    if (trailing == null) surface = wrapEditor(surface);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleKeyEvent,
      child: surface,
    );
  }
}

/// 7. `FolioDivider`: Subtle 1px translucent hairline divider.
class FolioDivider extends StatelessWidget {
  const FolioDivider({super.key, this.vertical = false});

  final bool vertical;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SizedBox(
      width: vertical ? 1 : double.infinity,
      height: vertical ? double.infinity : 1,
      child: ColoredBox(color: theme.borderHairline),
    );
  }
}

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics & focus ring.
class InkChip extends StatelessWidget {
  const InkChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.semanticsLabel,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final String? semanticsLabel;

  /// Drawn before the label (a format chip's shape).
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return TapTargetExpander(
      minSize: minTapTarget,
      child: BistreInteractive(
        onTap: onSelected,
        selected: selected,
        semanticsLabel: semanticsLabel ?? label,
        pressScale: 0.96,
        hoverScale: 1.012,
        builder: (context, _, focused) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36, minWidth: 36),
          child: EaseDecoration(
            decoration: BoxDecoration(
              color: selected ? theme.bgElevated : theme.bgSurface,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: focused || selected
                    ? theme.accentBrass
                    : theme.borderControl,
                width: focused ? 2 : 1,
              ),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: BistreSpacing.s12,
                vertical: 6,
              ),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (leading case final lead?) ...[
                      lead,
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: InkText(
                        label,
                        role: InkTextRole.captionMeta,
                        color: selected ? theme.inkPrimary : theme.inkSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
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
  Widget build(BuildContext context) {
    return OverlayPortal(
      controller: controller,
      overlayChildBuilder: (ctx) => Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape &&
              !isPrimaryFocusImeComposing()) {
            controller.hide();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: switch (controller) {
          final FolioOverlayController c => FolioOverlayFade(
            controller: c,
            child: overlayBuilder(ctx),
          ),
          _ => overlayBuilder(ctx),
        },
      ),
      child: child,
    );
  }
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

  final String assetPath;
  final String semanticsLabel;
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
