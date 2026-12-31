import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// The chat title in the header, renamed in place (2a-2c).
///
/// Enter, a click elsewhere, or moving focus away saves; Esc cancels and restores the title,
/// handled here before the shell's own Esc (which may stop a reply). The editor belongs to
/// one chat: the shell keys it by chat id, so switching chats ends an edit without saving it
/// anywhere while visiting Settings preserves it. The box fits the title, up to 420 px.
class InlineTitleEditor extends StatefulWidget {
  const InlineTitleEditor({
    super.key,
    required this.title,
    required this.placeholder,
    required this.onRename,
    required this.displayBuilder,
  });

  final String title, placeholder;
  final ValueChanged<String> onRename;

  /// The title at rest; calls the given callback to start editing and attaches the focus node.
  final Widget Function(
    BuildContext context,
    VoidCallback startEditing,
    FocusNode focusNode,
  )
  displayBuilder;

  @override
  State<InlineTitleEditor> createState() => _InlineTitleEditorState();
}

class _InlineTitleEditorState extends State<InlineTitleEditor> {
  static const double _maxWidth = 420;

  TextEditingController? _ctrl;
  FocusNode? _focus;
  final List<ChangeNotifier> _pendingDispose = <ChangeNotifier>[];
  final FocusNode _triggerFocus = FocusNode(debugLabel: 'title-rename-trigger');
  bool _editing = false;

  void _releaseEditorControllers({required bool defer}) {
    final focus = _focus;
    final ctrl = _ctrl;
    _focus = null;
    _ctrl = null;
    focus?.removeListener(_onFocusChange);
    if (!defer) {
      focus?.dispose();
      ctrl?.dispose();
      return;
    }
    if (focus != null) _pendingDispose.add(focus);
    if (ctrl != null) _pendingDispose.add(ctrl);
    if (_pendingDispose.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _flushPendingDispose(),
      );
    }
  }

  void _flushPendingDispose() {
    if (_pendingDispose.isEmpty) return;
    final items = List<ChangeNotifier>.of(_pendingDispose);
    _pendingDispose.clear();
    for (final item in items) {
      item.dispose();
    }
  }

  @override
  void dispose() {
    _releaseEditorControllers(defer: false);
    _flushPendingDispose();
    _triggerFocus.dispose();
    super.dispose();
  }

  void _start() {
    final ctrl = _ctrl ??= TextEditingController();
    final focus = _focus ??= FocusNode(debugLabel: 'title-rename')
      ..addListener(_onFocusChange);
    ctrl.value = TextEditingValue(
      text: widget.title,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: widget.title.length,
      ),
    );
    setState(() => _editing = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editing) focus.requestFocus();
    });
  }

  void _onFocusChange() {
    if (_editing && !(_focus?.hasFocus ?? false)) {
      _finish(commit: true, onlyIfUnclaimed: true);
    }
  }

  void _finish({required bool commit, bool onlyIfUnclaimed = false}) {
    if (!_editing) return;
    final next = _ctrl?.text.trim() ?? '';
    _releaseEditorControllers(defer: true);
    setState(() => _editing = false);
    restoreFocusNextFrame(_triggerFocus, onlyIfUnclaimed: onlyIfUnclaimed);
    if (commit && next.isNotEmpty && next != widget.title) {
      widget.onRename(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl, focus = _focus;
    if (!_editing || ctrl == null || focus == null) {
      return widget.displayBuilder(context, _start, _triggerFocus);
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 140, maxWidth: _maxWidth),
      child: Focus(
        // Esc never reaches the shell from here.
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape &&
              !isImeComposing(ctrl.value)) {
            _finish(commit: false);
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: widget.placeholder,
          semanticsLabel: widget.placeholder,
          maxLines: 1,
          compact: true,
          onSubmitted: () => _finish(commit: true),
          onTapOutside: (_) => _finish(commit: true, onlyIfUnclaimed: true),
        ),
      ),
    ).flexible;
  }
}
