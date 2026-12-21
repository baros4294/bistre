import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart' show disposeNotifiers;

/// Persists an updated MCP server record via `agent.mcp_servers`, letting core seal any
/// submitted `env` values into `LocalSecretVault` while stripping plaintext values from heap.
Future<void> updateMcpServerConfig(
  FolioController ctrl,
  EngineMcpServerConfig updated, {
  bool quiet = false,
}) async {
  final wire = ctrl.catalog.mcpServers
      .map((s) => s.id == updated.id ? updated : s)
      .toList(growable: false);
  final sanitized = updated.withoutPlaintextEnv();
  await ctrl.guardVoid(() async {
    await ctrl.gateway.setKvMeta(
      'agent.mcp_servers',
      jsonEncode(wire.map((s) => s.toJson()).toList(growable: false)),
    );
    ctrl.catalog.mcpServers = ctrl.catalog.mcpServers
        .map((s) => s.id == updated.id ? sanitized : s)
        .toList(growable: false);
    if (!quiet) ctrl.showToast(L10nKey.toastSettingsSaved);
    ctrl.notify();
  });
}

/// Per-server stdio environment variable configuration editor for an MCP server.
/// Values are masked on entry and sealed into the OS vault by core on save.
class McpEnvEditor extends StatefulWidget {
  const McpEnvEditor({
    super.key,
    required this.controller,
    required this.server,
  });

  final FolioController controller;
  final EngineMcpServerConfig server;

  @override
  State<McpEnvEditor> createState() => _McpEnvEditorState();
}

class _McpEnvEditorState extends State<McpEnvEditor> {
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _valCtrl = TextEditingController();
  final FocusNode _keyFocus = FocusNode();
  final FocusNode _valFocus = FocusNode();
  bool _editing = false;
  bool _keyInvalid = false;
  bool _valInvalid = false;

  @override
  void didUpdateWidget(covariant McpEnvEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.server.id != widget.server.id) {
      _keyCtrl.clear();
      _valCtrl.clear();
      _editing = _keyInvalid = _valInvalid = false;
    }
  }

  @override
  void dispose() {
    disposeNotifiers([_keyCtrl, _valCtrl, _keyFocus, _valFocus]);
    super.dispose();
  }

  List<String> get _configuredKeys {
    final keys = <String>{
      ...widget.server.envSecretKeys,
      ...widget.server.env.keys,
    }.toList()..sort();
    return keys;
  }

  void _clearError({bool key = true, bool val = true}) {
    if (!(key && _keyInvalid) && !(val && _valInvalid)) return;
    setState(() {
      if (key) _keyInvalid = false;
      if (val) _valInvalid = false;
    });
  }

  Future<void> _addVariable() async {
    final key = _keyCtrl.text.trim();
    final value = _valCtrl.text;
    if (key.isEmpty || value.isEmpty) {
      setState(() {
        _keyInvalid = key.isEmpty;
        _valInvalid = value.isEmpty;
      });
      return;
    }
    _clearError();
    final next = widget.server.copyWith(
      env: <String, String>{...widget.server.env, key: value},
    );
    await updateMcpServerConfig(widget.controller, next);
    if (!mounted) return;
    _keyCtrl.clear();
    _valCtrl.clear();
    _keyFocus.requestFocus();
  }

  Future<void> _removeVariable(String key) async {
    final nextKeys = widget.server.envSecretKeys
        .where((k) => k != key)
        .toList(growable: false);
    final next = widget.server.copyWith(
      env: <String, String>{key: ''},
      envSecretKeys: nextKeys,
    );
    await updateMcpServerConfig(widget.controller, next);
  }

  Widget _buildCollapsed(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> keys,
  ) => Wrap(
    spacing: 8,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (keys.isNotEmpty)
        InkText(
          l10n.t(L10nKey.settingsAgentMcpEnvCount, <String, Object?>{
            'count': keys.length,
          }),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
      EngravedButton(
        label: l10n.t(L10nKey.settingsAgentMcpEnvEdit),
        onPressed: () {
          setState(() => _editing = true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _keyFocus.requestFocus();
          });
        },
      ),
    ],
  );

  Widget _buildKeyRow(BistreLocalizationController l10n, String key) => Padding(
    padding: const EdgeInsetsDirectional.only(bottom: 4),
    child: Row(
      children: [
        Expanded(
          child: InkText(
            key,
            role: InkTextRole.codeBlock,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 8),
        BistreIconButton(
          icon: BistreUiIcon.trash,
          size: 14,
          dimension: 40,
          semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvRemove, {
            'name': key,
          }),
          onPressed: () => unawaited(_removeVariable(key)),
        ),
      ],
    ),
  );

  Widget _buildEditorActions(BistreLocalizationController l10n) => Wrap(
    spacing: 8,
    runSpacing: 6,
    children: [
      EngravedButton(
        label: l10n.t(L10nKey.settingsAgentMcpEnvAdd),
        primary: true,
        onPressed: () => unawaited(_addVariable()),
      ),
      EngravedButton(
        label: l10n.t(L10nKey.settingsAgentMcpEnvDone),
        onPressed: () {
          _keyCtrl.clear();
          _valCtrl.clear();
          setState(() => _editing = _keyInvalid = _valInvalid = false);
        },
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final keys = _configuredKeys;
    if (!_editing) return _buildCollapsed(theme, l10n, keys);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.settingsAgentMcpEnvEdit),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: 2),
        InkText(
          l10n.t(L10nKey.settingsAgentMcpEnvHint),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
        if (keys.isNotEmpty) ...[
          const SizedBox(height: 6),
          for (final key in keys) _buildKeyRow(l10n, key),
        ],
        const SizedBox(height: 6),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: QuillInput(
                controller: _keyCtrl,
                focusNode: _keyFocus,
                placeholder: l10n.t(L10nKey.settingsAgentMcpEnvKeyPlaceholder),
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvKeyLabel),
                errorText: _keyInvalid
                    ? l10n.t(L10nKey.settingsAgentMcpEnvRequired)
                    : null,
                maxLines: 1,
                onChanged: (_) => _clearError(val: false),
                onSubmitted: _valFocus.requestFocus,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: QuillInput(
                controller: _valCtrl,
                focusNode: _valFocus,
                placeholder: l10n.t(L10nKey.settingsAgentMcpEnvValPlaceholder),
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvValLabel),
                errorText: _valInvalid
                    ? l10n.t(L10nKey.settingsAgentMcpEnvRequired)
                    : null,
                maxLines: 1,
                obscureText: true,
                onChanged: (_) => _clearError(key: false),
                onSubmitted: () => unawaited(_addVariable()),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _buildEditorActions(l10n),
      ],
    );
  }
}
