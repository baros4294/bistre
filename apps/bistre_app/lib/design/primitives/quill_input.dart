import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
import '../controls/press_feedback.dart';
import '../motion/scroll_edge_fade.dart';
import '../overlays/bistre_selection_controls.dart';
import '../theme/bistre_decorations.dart'
    show FolioCarvedWell, folioRecessedFill;
import '../theme/bistre_theme.dart';
import 'quill_input_helpers.dart';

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
    this.showInlineError = true,
    this.hasError = false,
    this.contentInsertionConfiguration,
    this.leading,
    this.trailing,
    this.textDirection,
    this.technical = false,
    this.scrollEdgeFade = false,
    this.scrollEdgeFadeColor,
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
  final bool hasError,
      showFocusBorder,
      showInlineError,
      technical,
      scrollEdgeFade;
  final TapRegionCallback? onTapOutside;
  final Object tapRegionGroupId;
  final String? errorText;
  final ContentInsertionConfiguration? contentInsertionConfiguration;
  final Widget? leading, trailing;
  final TextDirection? textDirection;
  final Color? scrollEdgeFadeColor;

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
  bool _focused = false, _hovered = false, _wasEmpty = true;
  ScrollController? _scrollController;
  late final IdleCursorController _idleCursor = IdleCursorController(
    onChanged: _refreshIfMounted,
  );
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();

  bool get _needsEdgeFade =>
      widget.scrollEdgeFade && !widget.obscureText && widget.maxLines > 1;

  void _syncScrollController() {
    if (_needsEdgeFade) {
      _scrollController ??= ScrollController();
    } else {
      _scrollController?.dispose();
      _scrollController = null;
    }
  }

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
    _syncScrollController();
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
    _syncScrollController();
    _wasEmpty = widget.controller.text.isEmpty;
  }

  @override
  void dispose() {
    _idleCursor.dispose();
    _imeGuard.reset();
    _scrollController?.dispose();
    _scrollController = null;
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
    final Color baseFill;
    if (!_focused && (softInset || (widget.tonal && !theme.reducedEffects))) {
      final alpha = softInset
          ? (widget.tonal
                ? (theme.isDark ? 0.58 : 0.72)
                : (theme.isDark ? 0.55 : 0.65))
          : (theme.isDark ? 0.68 : 0.78);
      baseFill = BistreHsv.blendOver(
        theme.bgCanvas.withValues(alpha: alpha),
        widget.tonal ? theme.bgSurface : theme.bgElevated,
      );
    } else if (!_focused && !theme.reducedEffects) {
      baseFill = folioRecessedFill(theme, host: theme.bgElevated);
    } else {
      baseFill = theme.bgElevated;
    }
    final fill = !_focused && _hovered
        ? oklchSurfaceState(baseFill, theme, hovered: true)
        : baseFill;
    final ringColor = hasError
        ? theme.statusErr
        : calibratedFocusRingColor(theme);
    final focusShadow = _focused
        ? <BoxShadow>[
            BoxShadow(
              color: theme.reducedEffects
                  ? ringColor
                  : ringColor.withValues(
                      alpha: softInset
                          ? (theme.isDark ? 0.34 : 0.24)
                          : (theme.isDark ? 0.28 : 0.20),
                    ),
              spreadRadius: theme.reducedEffects ? 1.5 : 1.25,
            ),
          ]
        : null;
    final restingBorder = _hovered
        ? theme.borderControl
        : (softInset ? theme.borderHairline : theme.borderControl);
    final focusBorder = theme.reducedEffects ? ringColor : theme.accentBrass;
    final effectiveBorder = hasError
        ? theme.statusErr
        : (_focused ? focusBorder : restingBorder);
    final padded = BistreSpacing.only(
      s: hasLeading ? 10 : BistreSpacing.s12,
      e: hasTrailing ? BistreSpacing.s4 : BistreSpacing.s12,
      t: vPad,
      b: vPad,
    ).pad(surface);
    final Widget framed = !_focused && !theme.reducedEffects
        ? FolioCarvedWell(
            fill: fill,
            borderColor: effectiveBorder,
            depth: widget.compact ? 0.95 : 1.05,
            child: padded,
          )
        : widget.inset
        ? EaseDecoration(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.card,
              borderColor: effectiveBorder,
              boxShadow: focusShadow,
            ),
            child: padded,
          )
        : DecoratedBox(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.card,
              borderColor: effectiveBorder,
              boxShadow: focusShadow,
            ),
            child: padded,
          );
    return MouseRegion(
      opaque: false,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: framed,
    );
  }

  Widget _buildEditorStack(BistreThemeData theme, {required bool isEmpty}) {
    // A one-line field always submits on Enter (`submitOnEnter` only shapes the
    // multi-line composer, where Enter may also add a line).
    final singleLine = widget.obscureText || widget.maxLines == 1;
    final effectiveDir =
        widget.textDirection ??
        (widget.technical
            ? TextDirection.ltr
            : Directionality.maybeOf(context));
    final Widget editable = Semantics(
      label: widget.semanticsLabel,
      child: EditableText(
        key: _editableTextKey,
        controller: widget.controller,
        focusNode: widget.focusNode,
        scrollController: _scrollController,
        style: BistreTypography.bodyProse(
          theme.inkPrimary,
          config: theme.typography,
          isRtl: effectiveDir == TextDirection.rtl,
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
    );
    final ambientDir = Directionality.maybeOf(context) ?? TextDirection.ltr;
    final caretAtPlaceholderStart =
        _focused && (effectiveDir ?? ambientDir) == ambientDir;
    final placeholder = QuillPlaceholder(
      text: widget.placeholder,
      maxLines: widget.obscureText
          ? 1
          : (widget.placeholderMaxLines ?? widget.maxLines),
    );
    return Stack(
      alignment: !widget.obscureText && widget.minLines > 1
          ? AlignmentDirectional.topStart
          : AlignmentDirectional.centerStart,
      children: [
        if (isEmpty)
          caretAtPlaceholderStart
              ? const EdgeInsetsDirectional.only(start: 6).pad(placeholder)
              : placeholder,
        if (_scrollController != null)
          ScrollEdgeFade(
            fadeColor: widget.scrollEdgeFadeColor ?? theme.bgElevated,
            controller: _scrollController,
            child: editable,
          )
        else
          editable,
      ],
    );
  }

  Widget _wrapEditor(Widget child) => Listener(
    onPointerDown: (_) => _idleCursor.wake(focused: _focused),
    child: MouseRegion(
      cursor: SystemMouseCursors.text,
      child: _selectionGestureDetectorBuilder.buildGestureDetector(
        behavior: HitTestBehavior.opaque,
        child: child,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isEmpty = _wasEmpty = widget.controller.text.isEmpty;
    final editorStack = _buildEditorStack(theme, isEmpty: isEmpty);
    final vPad = widget.compact ? 7.0 : 10.0;
    final leading = widget.leading, trailing = widget.trailing;
    Widget surface = leading == null && trailing == null
        ? editorStack
        : bistreRow(
            [?leading, _wrapEditor(editorStack).exp, ?trailing],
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
    if (leading == null && trailing == null) surface = _wrapEditor(surface);

    final field = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleKeyEvent,
      child: surface,
    );
    if (!widget.showInlineError || err == null || err.isEmpty) return field;
    return bistreColumn([field, QuillInlineError(message: err)]);
  }
}
