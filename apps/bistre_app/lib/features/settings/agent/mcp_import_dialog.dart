import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/android_setup_modals.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';

/// Opens the MCP JSON import dialog supporting both pasted `mcpServers` JSON and local file picking.
Future<void> showMcpImportDialog(
  BuildContext context, {
  required FolioController controller,
}) => pushSettingsModal(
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
  void dispose() {
    disposeNotifiers(<ChangeNotifier>[_jsonCtrl, _jsonFocus]);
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
    await _runImport(() => widget.controller.importMcpJsonText(raw));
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
    await _runImport(() => widget.controller.importMcpJsonFile(picked));
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return buildSettingsModalDialog(
      context,
      controller: widget.controller,
      title: l10n.t(L10nKey.settingsAgentImportMcpJson),
      onClose: widget.onClose,
      maxWidthCap: 520,
      maxHeightFactor: 0.82,
      body: [
        InkText(
          l10n.t(L10nKey.settingsAgentMcpImportHint),
          role: InkTextRole.bodyCompact,
          color: theme.inkMuted,
        ),
        const SizedBox(height: BistreSpacing.s12),
        QuillInput(
          key: const ValueKey<String>('mcp_import_json_input'),
          controller: _jsonCtrl,
          focusNode: _jsonFocus,
          placeholder: l10n.t(L10nKey.settingsAgentMcpImportPlaceholder),
          semanticsLabel: l10n.t(L10nKey.settingsAgentImportMcpJson),
          minLines: 6,
          maxLines: 12,
          submitOnEnter: false,
          onChanged: _clearError,
          onSubmitted: () => unawaited(_importPasted()),
        ),
        if (_error case final err?) SettingsInlineError(message: l10n.t(err)),
      ],
      actions: [
        EngravedButton(
          label: l10n.t(L10nKey.settingsAgentMcpImportChooseFile),
          compact: true,
          onPressed: _busy ? null : () => unawaited(_importFromFile()),
        ),
        EngravedButton(
          label: l10n.t(L10nKey.settingsAgentMcpImportAction),
          primary: true,
          compact: true,
          onPressed: _busy ? null : () => unawaited(_importPasted()),
        ),
      ],
    );
  }
}
