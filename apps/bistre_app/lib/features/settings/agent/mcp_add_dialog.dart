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

enum _McpTransport {
  http('http'),
  stdio('stdio');

  const _McpTransport(this.wireValue);
  final String wireValue;

  static _McpTransport fromWireValue(String value) =>
      value == stdio.wireValue ? stdio : http;
}

enum _McpAddField { name, endpoint }

class _AddMcpServerDialogState extends State<_AddMcpServerDialog> {
  final SettingsTextFields _fields = SettingsTextFields(2);
  final List<L10nKey?> _errors = <L10nKey?>[null, null];
  _McpTransport _transport = _McpTransport.http;
  bool _saving = false;
  L10nKey? _submitError;

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_fields.focus[_McpAddField.name.index]);
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _setErrors([L10nKey? nameError, L10nKey? endpointError]) => setState(() {
    _errors[_McpAddField.name.index] = nameError;
    _errors[_McpAddField.endpoint.index] = endpointError;
  });

  Future<void> _submit() async {
    if (_saving) return;
    final name = _fields.ctrls[_McpAddField.name.index].text.trim();
    final endpoint = _fields.ctrls[_McpAddField.endpoint.index].text.trim();
    final nameErr = name.isEmpty ? L10nKey.settingsAgentMcpNameRequired : null;
    final (tokens, endpointErr) = switch (_transport) {
      _McpTransport.http => (
        const <String>[],
        isValidSettingsHttpUrl(endpoint)
            ? null
            : L10nKey.settingsAgentInvalidUrl,
      ),
      _McpTransport.stdio => () {
        final parsed = tokenizeCommandArgs(endpoint) ?? const <String>[];
        return (
          parsed,
          parsed.isEmpty ? L10nKey.settingsAgentMcpInvalidCmd : null,
        );
      }(),
    };
    if (nameErr != null || endpointErr != null) {
      _setErrors(nameErr, endpointErr);
      final target = nameErr != null
          ? _McpAddField.name
          : _McpAddField.endpoint;
      _fields.focus[target.index].requestFocus();
      return;
    }
    setState(() {
      _saving = true;
      _submitError = null;
      _errors[0] = _errors[1] = null;
    });
    final c = widget.controller;
    c.clearDiagnostic();
    c.clearSettingsDiagnostic();
    var ok = false;
    try {
      ok = await c.addMcpServer(
        EngineMcpServerConfig(
          id: uniqueSettingsId('mcp', c.mcpServers.map((s) => s.id)),
          name: name,
          transport: _transport.wireValue,
          command: tokens.firstOrNull ?? '',
          args: tokens.length > 1 ? tokens.sublist(1) : const [],
          url: _transport == _McpTransport.http ? endpoint : '',
        ),
      );
    } finally {
      if (mounted) {
        if (ok) {
          widget.onClose();
        } else {
          final diagKey = c.settingsDiagnostic?.key ?? c.lastDiagnosticKey;
          setState(() {
            _saving = false;
            _submitError =
                L10nKey.tryFromKey(diagKey) ?? L10nKey.diagInternalError;
          });
        }
      }
    }
  }

  Widget _field(
    BistreLocalizationController l10n,
    _McpAddField field,
    L10nKey label,
    L10nKey placeholder,
  ) {
    final idx = field.index;
    final (inputKey, technical) = switch (field) {
      _McpAddField.name => ('mcp_name_input', false),
      _McpAddField.endpoint => ('mcp_endpoint_input', true),
    };
    return SettingsLabeledInput(
      inputKey: ValueKey<String>(inputKey),
      label: l10n.t(label),
      controller: _fields.ctrls[idx],
      focusNode: _fields.focus[idx],
      placeholder: l10n.t(placeholder),
      errorText: _errors[idx] == null ? null : l10n.t(_errors[idx]!),
      technical: technical,
      onChanged: (_) {
        if (_errors[idx] != null || _submitError != null) {
          setState(() {
            _errors[idx] = null;
            _submitError = null;
          });
        }
      },
      onSubmitted: () => unawaited(_submit()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final (endpointLabel, endpointPlaceholder) = switch (_transport) {
      _McpTransport.http => (
        L10nKey.settingsAgentMcpUrlLabel,
        L10nKey.placeholderServerUrl,
      ),
      _McpTransport.stdio => (
        L10nKey.settingsAgentMcpCmdLabel,
        L10nKey.placeholderMcpCommand,
      ),
    };
    return BistreModalDialog(
      title: l10n.t(L10nKey.settingsAgentMcpAdd),
      icon: BistreUiIcon.mcpPlug,
      closeLabel: l10n.t(L10nKey.threadCancel),
      onClose: _saving ? null : widget.onClose,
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
              onPressed: _saving ? null : widget.onClose,
            ),
          ),
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              key: const Key('mcp_add_submit_btn'),
              label: l10n.t(L10nKey.settingsAgentMcpAdd),
              primary: true,
              compact: true,
              onPressed: _saving ? null : () => unawaited(_submit()),
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      ),
      child: SingleChildScrollView(
        child: bistreColumn([
          BistreSegmentedControl<String>(
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpTransport),
            selected: _transport.wireValue,
            onSelected: (v) => setState(() {
              _transport = _McpTransport.fromWireValue(v);
              _errors[0] = _errors[1] = null;
              _submitError = null;
            }),
            options: [
              BistreSegmentedOption(
                value: _McpTransport.http.wireValue,
                label: l10n.t(L10nKey.settingsAgentTransportHttp),
              ),
              BistreSegmentedOption(
                value: _McpTransport.stdio.wireValue,
                label: l10n.t(L10nKey.settingsAgentTransportStdio),
              ),
            ],
          ).align(AlignmentDirectional.centerStart),
          _field(
            l10n,
            _McpAddField.name,
            L10nKey.settingsAgentMcpNameLabel,
            L10nKey.settingsAgentMcpServerPlaceholder,
          ),
          _field(
            l10n,
            _McpAddField.endpoint,
            endpointLabel,
            endpointPlaceholder,
          ),
          if (_submitError != null)
            KeyedSubtree(
              key: const Key('mcp_add_error_banner'),
              child: buildDiagnosticBannerSurface(
                theme,
                l10n,
                dotColor: theme.statusErr,
                message: l10n.t(_submitError!),
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                onDismiss: () => setState(() => _submitError = null),
              ),
            ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
