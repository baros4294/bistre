import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';

/// Opens the modal sheet for adding a new MCP server (HTTP or stdio).
Future<void> showAddMcpServerDialog(
  BuildContext context, {
  required FolioController controller,
}) => pushBistreModal(
  context,
  (onClose) => _AddMcpServerDialog(controller: controller, onClose: onClose),
);

class _AddMcpServerDialog extends StatefulWidget {
  const _AddMcpServerDialog({required this.controller, required this.onClose});

  final FolioController controller;
  final VoidCallback onClose;

  @override
  State<_AddMcpServerDialog> createState() => _AddMcpServerDialogState();
}

class _AddMcpServerDialogState extends State<_AddMcpServerDialog> {
  final SettingsTextFields _fields = SettingsTextFields(2);
  final List<L10nKey?> _errors = <L10nKey?>[null, null];
  String _transport = 'http';

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_fields.focus[0]);
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _setErrors([L10nKey? a, L10nKey? b]) => setState(() {
    _errors[0] = a;
    _errors[1] = b;
  });

  Future<void> _submit() async {
    final name = _fields.ctrls[0].text.trim();
    final ep = _fields.ctrls[1].text.trim();
    final isHttp = _transport == 'http';
    final tokens = isHttp
        ? const <String>[]
        : (tokenizeCommandArgs(ep) ?? const <String>[]);
    final nErr = name.isEmpty ? L10nKey.settingsAgentMcpNameRequired : null;
    final tErr = isHttp
        ? (isValidSettingsHttpUrl(ep) ? null : L10nKey.settingsAgentInvalidUrl)
        : (tokens.isEmpty ? L10nKey.settingsAgentMcpInvalidCmd : null);
    if (nErr != null || tErr != null) {
      _setErrors(nErr, tErr);
      _fields.focus[nErr != null ? 0 : 1].requestFocus();
      return;
    }
    if (_errors[0] != null || _errors[1] != null) _setErrors();
    final c = widget.controller;
    await c.addMcpServer(
      EngineMcpServerConfig(
        id: uniqueSettingsId('mcp', c.mcpServers.map((s) => s.id)),
        name: name,
        transport: _transport,
        command: tokens.firstOrNull ?? '',
        args: tokens.length > 1 ? tokens.sublist(1) : const [],
        url: isHttp ? ep : '',
      ),
    );
    if (mounted) widget.onClose();
  }

  Widget _field(
    BistreLocalizationController l10n,
    int i,
    L10nKey label,
    L10nKey ph,
  ) => SettingsLabeledInput(
    inputKey: ValueKey<String>(
      i == 0 ? 'mcp_name_input' : 'mcp_endpoint_input',
    ),
    label: l10n.t(label),
    controller: _fields.ctrls[i],
    focusNode: _fields.focus[i],
    placeholder: l10n.t(ph),
    errorText: _errors[i] == null ? null : l10n.t(_errors[i]!),
    technical: i == 1,
    onChanged: (_) =>
        _errors[i] != null ? setState(() => _errors[i] = null) : null,
    onSubmitted: () => unawaited(_submit()),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final isHttp = _transport == 'http';
    return BistreModalDialog(
      title: l10n.t(L10nKey.settingsAgentMcpAdd),
      icon: BistreUiIcon.mcpPlug,
      closeLabel: l10n.t(L10nKey.threadCancel),
      onClose: widget.onClose,
      recessedHeader: true,
      maxWidth: 480,
      maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'add_mcp_server',
      footer: bistreWrap(
        [
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              label: l10n.t(L10nKey.threadCancel),
              compact: true,
              onPressed: widget.onClose,
            ),
          ),
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              key: const Key('mcp_add_submit_btn'),
              label: l10n.t(L10nKey.settingsAgentMcpAdd),
              primary: true,
              compact: true,
              onPressed: () => unawaited(_submit()),
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
      ),
      child: SingleChildScrollView(
        child: bistreColumn([
          BistreSegmentedControl<String>(
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpTransport),
            selected: _transport,
            onSelected: (v) => setState(() {
              _transport = v;
              _errors[0] = _errors[1] = null;
            }),
            options: settingsSegmentedOptions(l10n, const [
              ('http', L10nKey.settingsAgentTransportHttp),
              ('stdio', L10nKey.settingsAgentTransportStdio),
            ]),
          ).align(AlignmentDirectional.centerStart),
          _field(
            l10n,
            0,
            L10nKey.settingsAgentMcpNameLabel,
            L10nKey.settingsAgentMcpServerPlaceholder,
          ),
          _field(
            l10n,
            1,
            isHttp
                ? L10nKey.settingsAgentMcpUrlLabel
                : L10nKey.settingsAgentMcpCmdLabel,
            isHttp
                ? L10nKey.placeholderServerUrl
                : L10nKey.placeholderMcpCommand,
          ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
