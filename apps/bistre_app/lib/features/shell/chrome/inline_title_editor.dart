import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Footer action row in [ModelPickerPopover] to open Provider Settings.
class ManageProvidersRow extends StatefulWidget {
  const ManageProvidersRow({
    super.key,
    required this.label,
    required this.onTap,
  });

  final String label;
  final VoidCallback onTap;

  @override
  State<ManageProvidersRow> createState() => _ManageProvidersRowState();
}

class _ManageProvidersRowState extends State<ManageProvidersRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      button: true,
      label: widget.label,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _hovered ? theme.hoverTint : null,
                borderRadius: BistreRadius.control,
                border: _focused
                    ? Border.all(color: theme.accentBrass, width: 1.8)
                    : null,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    BistreIcon(
                      BistreUiIcon.settings,
                      size: 14,
                      color: theme.accentBrass,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: InkText(
                        widget.label,
                        role: InkTextRole.labelStrong,
                        color: theme.accentBrass,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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

/// The chat title in the header, renamed in place (2a-2c).
///
/// Enter, a click elsewhere, or moving focus away saves; Esc cancels and restores the title,
/// handled here before the shell's own Esc (which may stop a reply). The editor belongs to
/// one chat: the shell keys it by chat id (and Settings), so switching chats or opening
/// Settings ends an edit without saving it anywhere. The box fits the title, up to 420 px.
class InlineTitleEditor extends StatefulWidget {
  const InlineTitleEditor({
    super.key,
    required this.title,
    required this.placeholder,
    required this.onRename,
    required this.displayBuilder,
  });

  final String title;
  final String placeholder;
  final ValueChanged<String> onRename;

  /// The title at rest; calls the given callback to start editing.
  final Widget Function(BuildContext context, VoidCallback startEditing)
  displayBuilder;

  @override
  State<InlineTitleEditor> createState() => _InlineTitleEditorState();
}

class _InlineTitleEditorState extends State<InlineTitleEditor> {
  static const double _maxWidth = 420;

  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode(debugLabel: 'title-rename');
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChange);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChange);
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _start() {
    _ctrl.value = TextEditingValue(
      text: widget.title,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: widget.title.length,
      ),
    );
    setState(() => _editing = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editing) _focus.requestFocus();
    });
  }

  void _onFocusChange() {
    if (_editing && !_focus.hasFocus) _commit();
  }

  void _commit() {
    if (!_editing) return;
    final next = _ctrl.text.trim();
    setState(() => _editing = false);
    if (next.isNotEmpty && next != widget.title) widget.onRename(next);
  }

  void _cancel() {
    if (!_editing) return;
    setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_editing) return widget.displayBuilder(context, _start);
    return Flexible(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _maxWidth),
        child: IntrinsicWidth(
          child: Focus(
            // Esc never reaches the shell from here.
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape &&
                  !_ctrl.value.composing.isValid) {
                _cancel();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: QuillInput(
              controller: _ctrl,
              focusNode: _focus,
              placeholder: widget.placeholder,
              maxLines: 1,
              compact: true,
              onSubmitted: _commit,
              onTapOutside: (_) => _commit(),
            ),
          ),
        ),
      ),
    );
  }
}
