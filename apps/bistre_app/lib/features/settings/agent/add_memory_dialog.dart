import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_status_mark.dart';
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
  bool _saving = false;
  L10nKey? _submitError;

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
    if (_saving) return;
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() {
        _emptyError = true;
        _submitError = null;
      });
      _focus.requestFocus();
      return;
    }
    setState(() {
      _saving = true;
      _emptyError = false;
      _submitError = null;
    });
    final ctrl = widget.controller;
    ctrl.clearSettingsDiagnostic();
    var ok = false;
    try {
      ok = await ctrl.memoryCronController.addMemoryEntry(
        content: text,
        scope: widget.scope,
        scopeId: widget.scopeId,
      );
    } finally {
      if (mounted) {
        if (ok) {
          widget.onClose();
        } else {
          final diagKey =
              ctrl.settingsDiagnostic?.key ?? ctrl.lastDiagnosticKey;
          setState(() {
            _saving = false;
            _submitError =
                L10nKey.tryFromKey(diagKey) ?? L10nKey.diagInternalError;
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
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
            onPressed: _saving ? null : widget.onClose,
          ),
          EngravedButton(
            key: const Key('memory_add_submit_btn'),
            label: l.t(L10nKey.memoryAddAction),
            primary: true,
            compact: true,
            onPressed: _saving ? null : () => unawaited(_submit()),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      ),
      child: bistreColumn([
        QuillInput(
          key: const Key('memory_modal_input'),
          controller: _ctrl,
          focusNode: _focus,
          placeholder: widget.placeholder,
          semanticsLabel: l.t(L10nKey.memoryAddAction),
          errorText: _emptyError ? l.t(L10nKey.memoryContentRequired) : null,
          minLines: 2,
          inset: true,
          onChanged: (_) => (_emptyError || _submitError != null)
              ? setState(() {
                  _emptyError = false;
                  _submitError = null;
                })
              : null,
          onSubmitted: () => unawaited(_submit()),
        ),
        if (_submitError != null)
          KeyedSubtree(
            key: const Key('memory_error_banner'),
            child: buildDiagnosticBannerSurface(
              t,
              l,
              dotColor: t.statusErr,
              message: l.t(_submitError!),
              reduceMotionOverride: widget.controller.reduceMotionOverride,
              onDismiss: () => setState(() => _submitError = null),
            ),
          ),
      ], spacing: BistreSpacing.s12),
    );
  }
}
