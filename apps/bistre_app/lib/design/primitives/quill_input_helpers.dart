import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_text.dart';

/// True while an OS IME (Vietnamese Telex/VNI, CJK, Korean Hangul) holds a non-empty
/// active composing range. Ignores collapsed placeholder ranges.
bool isImeComposing(TextEditingValue value) =>
    value.composing.isValid && !value.composing.isCollapsed;

/// Convenience text updates for [TextEditingController].
extension BistreTextEditingControllerExt on TextEditingController {
  /// Sets [text] with a collapsed caret at the end, or inserts at the cursor when [atCursor].
  void setTextCollapsed(String text, {bool atCursor = false}) {
    final current = value;
    value = atCursor
        ? current.replaced(
            current.selection.isValid
                ? current.selection
                : TextSelection.collapsed(offset: current.text.length),
            text,
          )
        : TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          );
  }
}

/// Whether the currently focused `EditableText` has an active IME composition.
bool isPrimaryFocusImeComposing() {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null || !ctx.mounted) return false;
  final editable = ctx.findAncestorWidgetOfExactType<EditableText>();
  return editable != null && isImeComposing(editable.controller.value);
}

/// Guards against desktop IMEs (`ibus`/`fcitx5`/Windows TSF) collapsing `composing`
/// right before dispatching `KeyDownEvent(Enter)` and against stale post-clear IME
/// deltas re-inserting freshly sent text immediately after a Send-tap.
class ImeSubmitGuard {
  ImeSubmitGuard({
    this.windowMs = 60,
    this.staleClearWindowMs = 400,
    int Function()? nowMs,
  }) : _nowMs = nowMs;

  final int windowMs, staleClearWindowMs;
  final int Function()? _nowMs;
  bool _wasComposing = false;
  int? _endedMs;
  ({String text, int ms})? _cleared;
  Timer? _endedTimer, _clearedTimer;

  int get _now => _nowMs?.call() ?? 0;

  bool _fresh(int stampMs, int limitMs) {
    final elapsed = _nowMs == null ? 0 : _nowMs() - stampMs;
    return elapsed >= 0 && elapsed <= limitMs;
  }

  Timer? _armTimer(Timer? prev, int ms, VoidCallback onExpire) {
    prev?.cancel();
    return _nowMs == null ? Timer(Duration(milliseconds: ms), onExpire) : null;
  }

  void observeComposing(bool active) {
    if (_wasComposing && !active) {
      _endedMs = _now;
      _endedTimer = _armTimer(_endedTimer, windowMs, () => _endedMs = null);
    }
    _wasComposing = active;
  }

  void reset() {
    _wasComposing = false;
    _endedMs = null;
    _cleared = null;
    _endedTimer?.cancel();
    _clearedTimer?.cancel();
    _endedTimer = _clearedTimer = null;
  }

  bool recentlyEndedComposing() {
    final end = _endedMs;
    if (end != null && _fresh(end, windowMs)) return true;
    _endedMs = null;
    return false;
  }

  void armStaleClear(String sentText) {
    if (sentText.isEmpty) return;
    _cleared = (text: sentText, ms: _now);
    _clearedTimer = _armTimer(
      _clearedTimer,
      staleClearWindowMs,
      () => _cleared = null,
    );
  }

  /// True when [text] is a stale IME delta re-inserting freshly sent text right after clear.
  bool consumeStaleClearedText(String text) {
    final c = _cleared;
    if (c == null) return false;
    if (!_fresh(c.ms, staleClearWindowMs)) {
      _cleared = null;
      return false;
    }
    if (text.isEmpty) return false;
    _cleared = null;
    _clearedTimer?.cancel();
    _clearedTimer = null;
    return text == c.text;
  }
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
  if (keys.isShiftPressed || keys.isAltPressed) return KeyEventResult.ignored;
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
    this.textDirection,
  });

  final String text;
  final int maxLines;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    // The field carries the name; the drawn placeholder is not read twice.
    child: ExcludeSemantics(
      child: InkText.compact(
        text,
        color: BistreTheme.of(context).inkMuted,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        textDirection: textDirection,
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
    return const EdgeInsetsDirectional.only(top: 6).pad(
      Semantics(
        liveRegion: true,
        child: InkText.caption(message, color: theme.statusErr),
      ),
    );
  }
}

/// Foreground 2 px bottom focus indicator for a frameless [QuillInput] without an outer ring.
Widget buildQuillFramelessFocusBorder(Widget child, Color color) =>
    DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: color, width: 2)),
      ),
      child: child,
    );
