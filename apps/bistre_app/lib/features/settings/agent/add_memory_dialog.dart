import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Modal dialog for creating a new saved memory entry.
class AddMemoryDialog extends StatefulWidget {
  const AddMemoryDialog({
    super.key,
    required this.controller,
    required this.scope,
    required this.scopeId,
    required this.placeholder,
    required this.onClose,
  });

  final FolioController controller;
  final String scope, scopeId, placeholder;
  final VoidCallback onClose;

  @override
  State<AddMemoryDialog> createState() => _AddMemoryDialogState();
}

class _AddMemoryDialogState extends State<AddMemoryDialog> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _emptyError = false;

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_focus);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _emptyError = true);
      _focus.requestFocus();
      return;
    }
    await widget.controller.memoryCronController.addMemoryEntry(
      content: text,
      scope: widget.scope,
      scopeId: widget.scopeId,
    );
    if (mounted) widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final l = BistreLocalizations.of(context);
    return BistreModalDialog(
      title: l.t(L10nKey.memoryAddAction),
      icon: BistreUiIcon.memory,
      closeLabel: l.t(L10nKey.threadCancel),
      onClose: widget.onClose,
      recessedHeader: true,
      showDivider: true,
      maxWidth: 480,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'add_memory',
      footer: bistreWrap(
        [
          EngravedButton(
            label: l.t(L10nKey.threadCancel),
            compact: true,
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const Key('memory_add_submit_btn'),
            label: l.t(L10nKey.memoryAddAction),
            primary: true,
            compact: true,
            onPressed: () => unawaited(_submit()),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      ),
      child: QuillInput(
        key: const Key('memory_modal_input'),
        controller: _ctrl,
        focusNode: _focus,
        placeholder: widget.placeholder,
        semanticsLabel: l.t(L10nKey.memoryAddAction),
        errorText: _emptyError ? widget.placeholder : null,
        minLines: 2,
        inset: true,
        onChanged: (_) =>
            _emptyError ? setState(() => _emptyError = false) : null,
        onSubmitted: () => unawaited(_submit()),
      ),
    );
  }
}
