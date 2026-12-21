import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_primitives.dart';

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

/// Handles Enter / Ctrl+Enter submission for [QuillInput] without breaking IME composition.
KeyEventResult handleQuillSubmitKeyEvent({
  required KeyEvent event,
  required TextEditingValue value,
  required bool submitOnEnter,
  required ImeSubmitGuard imeGuard,
  required VoidCallback onWakeCursor,
  required VoidCallback onSubmitted,
}) {
  if (event is! KeyDownEvent) return KeyEventResult.ignored;
  onWakeCursor();
  // Never intercept Enter while an IME composition (Vietnamese/CJK) is active.
  if (event.logicalKey != LogicalKeyboardKey.enter || isImeComposing(value)) {
    return KeyEventResult.ignored;
  }
  final keys = HardwareKeyboard.instance;
  if (keys.isShiftPressed) return KeyEventResult.ignored;
  // Ctrl+Enter (Cmd+Enter) always submits; plain Enter only when [submitOnEnter].
  if (!submitOnEnter && !keys.isControlPressed && !keys.isMetaPressed) {
    return KeyEventResult.ignored;
  }
  if (imeGuard.recentlyEndedComposing()) return KeyEventResult.handled;
  onSubmitted();
  return KeyEventResult.handled;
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

/// Non-interactive placeholder drawn behind an empty [QuillInput].
class QuillPlaceholder extends StatelessWidget {
  const QuillPlaceholder({
    super.key,
    required this.text,
    required this.maxLines,
  });

  final String text;
  final int maxLines;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    // The field carries the name; the drawn placeholder is not read twice.
    child: ExcludeSemantics(
      child: InkText(
        text,
        role: InkTextRole.bodyCompact,
        color: BistreTheme.of(context).inkMuted,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      ),
    ),
  );
}

/// Accessible live-region inline validation error rendered beneath a [QuillInput].
class QuillInlineError extends StatelessWidget {
  const QuillInlineError({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 6),
      child: Semantics(
        liveRegion: true,
        child: InkText(
          message,
          role: InkTextRole.captionMeta,
          color: theme.statusErr,
        ),
      ),
    );
  }
}
