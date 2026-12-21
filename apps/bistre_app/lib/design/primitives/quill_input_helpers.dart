import 'package:flutter/gestures.dart';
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
