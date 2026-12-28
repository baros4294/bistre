import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';

/// Opens the MCP JSON import dialog supporting both pasted `mcpServers` JSON and local file picking.
Future<void> showMcpImportDialog(
  BuildContext context, {
  required FolioController controller,
}) => pushBistreModal(
  context,
  (onClose) => _McpImportDialog(controller: controller, onClose: onClose),
);

class _McpImportDialog extends StatefulWidget {
  const _McpImportDialog({required this.controller, required this.onClose});

  final FolioController controller;
  final VoidCallback onClose;

  @override
  State<_McpImportDialog> createState() => _McpImportDialogState();
}

class _McpImportDialogState extends State<_McpImportDialog> {
  final TextEditingController _jsonCtrl = TextEditingController();
  final FocusNode _jsonFocus = FocusNode();
  bool _busy = false;
  L10nKey? _error;

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_jsonFocus);
  }

  @override
  void dispose() {
    disposeNotifiers([_jsonCtrl, _jsonFocus]);
    super.dispose();
  }

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  Future<void> _runImport(Future<int> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final count = await action();
    if (!mounted) return;
    if (count > 0) {
      widget.onClose();
      return;
    }
    setState(() {
      _busy = false;
      _error = L10nKey.settingsAgentMcpImportError;
    });
  }

  Future<void> _importPasted() async {
    if (_busy) return;
    final raw = _jsonCtrl.text;
    if (raw.trim().isEmpty) {
      setState(() => _error = L10nKey.settingsAgentMcpImportError);
      return;
    }
    await _runImport(
      () => widget.controller.mcpController.importMcpJsonText(raw),
    );
  }

  Future<void> _importFromFile() async {
    if (_busy) return;
    final l10n = BistreLocalizations.of(context);
    final picked = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsAgentImportMcpJson),
      filterLabel: l10n.t(L10nKey.fileFilterJson),
      filterSpec: '*.json',
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    await _runImport(
      () => widget.controller.mcpController.importMcpJsonFile(picked),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreModalDialog(
      title: l10n.t(L10nKey.settingsAgentImportMcpJson),
      icon: BistreUiIcon.mcpPlug,
      closeLabel: l10n.t(L10nKey.threadCancel),
      onClose: _busy ? null : widget.onClose,
      recessedHeader: true,
      maxWidth: 520,
      maxHeight: MediaQuery.sizeOf(context).height * 0.82,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'import_mcp_json',
      footer: bistreWrap(
        [
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              label: l10n.t(L10nKey.settingsAgentMcpImportChooseFile),
              compact: true,
              onPressed: _busy ? null : () => unawaited(_importFromFile()),
            ),
          ),
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              label: l10n.t(L10nKey.settingsAgentMcpImportAction),
              primary: true,
              compact: true,
              onPressed: _busy ? null : () => unawaited(_importPasted()),
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      ),
      child: SingleChildScrollView(
        child: bistreColumn([
          InkText.compact(
            l10n.t(L10nKey.settingsAgentMcpImportHint),
            color: theme.inkMuted,
          ),
          const SizedBox(height: BistreSpacing.s12),
          QuillInput(
            key: const ValueKey('mcp_import_json_input'),
            controller: _jsonCtrl,
            focusNode: _jsonFocus,
            placeholder: l10n.t(L10nKey.settingsAgentMcpImportPlaceholder),
            semanticsLabel: l10n.t(L10nKey.settingsAgentImportMcpJson),
            errorText: _error == null ? null : l10n.t(_error!),
            minLines: 6,
            maxLines: 12,
            submitOnEnter: false,
            textDirection: TextDirection.ltr,
            onChanged: _clearError,
            onSubmitted: () => unawaited(_importPasted()),
          ),
        ]),
      ),
    );
  }
}
