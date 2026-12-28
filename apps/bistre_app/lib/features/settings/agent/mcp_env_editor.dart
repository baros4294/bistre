import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart'
    show updateMcpServerConfig;
import '../shared/settings_helpers.dart' show SettingsTextFields;
import '../shared/settings_ledger_widgets.dart' show SettingsRubricRow;

export '../../shell/controller/mcp_permission_helpers.dart'
    show updateMcpServerConfig;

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
  final SettingsTextFields _fields = SettingsTextFields(2);
  bool _editing = false, _keyInvalid = false, _valInvalid = false;

  @override
  void didUpdateWidget(covariant McpEnvEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.server.id != widget.server.id) {
      _fields.clear();
      _editing = _keyInvalid = _valInvalid = false;
    }
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  List<String> get _configuredKeys => <String>{
    ...widget.server.envSecretKeys,
    ...widget.server.env.keys,
  }.toList()..sort();

  Future<void> _addVariable() async {
    final key = _fields.ctrls[0].text.trim(), value = _fields.ctrls[1].text;
    if (key.isEmpty || value.isEmpty) {
      return setState(() {
        _keyInvalid = key.isEmpty;
        _valInvalid = value.isEmpty;
      });
    }
    if (_keyInvalid || _valInvalid) {
      setState(() => _keyInvalid = _valInvalid = false);
    }
    await updateMcpServerConfig(
      widget.controller,
      widget.server.copyWith(env: {...widget.server.env, key: value}),
    );
    if (!mounted) return;
    _fields.clear();
    _fields.focus[0].requestFocus();
  }

  Future<void> _removeVariable(String key) => updateMcpServerConfig(
    widget.controller,
    widget.server.copyWith(
      env: {key: ''},
      envSecretKeys: widget.server.envSecretKeys
          .where((k) => k != key)
          .toList(),
    ),
  );

  Widget _buildKeyRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String key,
  ) => SettingsRubricRow(
    rubricColor: theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass.withValues(alpha: 0.55),
    rubricInset: 4,
    padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 0, 6),
    child: LabelControlLayout(
      gap: 8,
      stackGap: 4,
      label: Directionality(
        textDirection: TextDirection.ltr,
        child: InkText(key, role: InkTextRole.codeBlock, singleLine: true),
      ),
      control: AdaptiveTapTarget(
        compact: true,
        child: BistreTwoPressConfirmButton.icon(
          key: ValueKey<String>('mcp_env_remove_${widget.server.id}_$key'),
          dimension: 40,
          semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvRemove, {
            'name': key,
          }),
          confirmLabel: l10n.t(L10nKey.settingsAgentMcpEnvRemoveConfirm),
          onConfirmed: () => unawaited(_removeVariable(key)),
        ),
      ),
    ),
  );

  Widget _buildInputs(BistreLocalizationController l10n) => bistreRow(
    [
      QuillInput(
        controller: _fields.ctrls[0],
        focusNode: _fields.focus[0],
        placeholder: l10n.t(L10nKey.settingsAgentMcpEnvKeyPlaceholder),
        semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvKeyLabel),
        errorText: _keyInvalid
            ? l10n.t(L10nKey.settingsAgentMcpEnvRequired)
            : null,
        maxLines: 1,
        inset: true,
        textDirection: TextDirection.ltr,
        onChanged: (_) =>
            _keyInvalid ? setState(() => _keyInvalid = false) : null,
        onSubmitted: _fields.focus[1].requestFocus,
      ).exp,
      QuillInput(
        controller: _fields.ctrls[1],
        focusNode: _fields.focus[1],
        placeholder: l10n.t(L10nKey.settingsAgentMcpEnvValPlaceholder),
        semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvValLabel),
        errorText: _valInvalid
            ? l10n.t(L10nKey.settingsAgentMcpEnvRequired)
            : null,
        maxLines: 1,
        obscureText: true,
        inset: true,
        textDirection: TextDirection.ltr,
        onChanged: (_) =>
            _valInvalid ? setState(() => _valInvalid = false) : null,
        onSubmitted: () => unawaited(_addVariable()),
      ).exp,
    ],
    spacing: 8,
    max: true,
    crossAxisAlignment: CrossAxisAlignment.start,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        keys = _configuredKeys,
        reduceMotion = widget.controller.reduceMotionOverride;
    return bistreColumn([
      AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: ValueKey<String>('mcp_env_toggle_${widget.server.id}'),
          expanded: _editing,
          semanticsLabel: l10n.t(L10nKey.settingsAgentMcpEnvEdit),
          onTap: () {
            final opening = !_editing;
            if (!opening) _fields.clear();
            setState(() {
              _editing = opening;
              if (!opening) _keyInvalid = _valInvalid = false;
            });
            if (opening) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _fields.focus[0].requestFocus();
              });
            }
          },
          builder: (_, hovered, focused) => EaseDecoration(
            decoration: bistreBox(
              color: hovered ? theme.hoverTint : null,
              radius: BistreRadius.chip,
              borderColor: focused
                  ? theme.accentBrass
                  : (theme.reducedEffects ? theme.borderControl : null),
              borderWidth: focused ? 1.5 : 1,
            ),
            child: BistreSpacing.xy(4, 6).pad(
              bistreRow(
                [
                  VSyncDisclosureChevron(
                    open: _editing,
                    size: 11,
                    color: _editing ? theme.accentBrass : theme.inkSecondary,
                    reduceMotionOverride: reduceMotion,
                  ),
                  InkText.label(
                    l10n.t(L10nKey.settingsAgentMcpEnvEdit),
                    color: theme.inkPrimary,
                    singleLine: true,
                  ),
                  if (keys.isNotEmpty)
                    InkText.caption(
                      l10n.t(L10nKey.settingsAgentMcpEnvCount, {
                        'count': keys.length,
                      }),
                      color: theme.inkMuted,
                      tabularFigures: true,
                      singleLine: true,
                    ).flexible,
                ],
                spacing: 6,
                max: true,
              ),
            ),
          ),
        ),
      ),
      if (_editing)
        FolioFadeSlide(
          duration: BistreMotion.micro,
          reduceMotionOverride: reduceMotion,
          child: BistreSpacing.only(t: 8).pad(
            bistreColumn([
              InkText.caption(
                l10n.t(L10nKey.settingsAgentMcpEnvHint),
                color: theme.inkMuted,
              ),
              if (keys.isNotEmpty) ...[
                const SizedBox(height: 6),
                const FolioDivider(),
                for (var i = 0; i < keys.length; i++) ...[
                  if (i > 0) const FolioDivider(),
                  _buildKeyRow(theme, l10n, keys[i]),
                ],
                const FolioDivider(),
              ],
              const SizedBox(height: 8),
              _buildInputs(l10n),
              const SizedBox(height: 8),
              bistreWrap(
                [
                  AdaptiveTapTarget(
                    compact: true,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentMcpEnvAdd),
                      primary: true,
                      compact: true,
                      onPressed: () => unawaited(_addVariable()),
                    ),
                  ),
                  AdaptiveTapTarget(
                    compact: true,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentMcpEnvDone),
                      compact: true,
                      borderless: true,
                      quiet: true,
                      onPressed: () {
                        _fields.clear();
                        setState(
                          () => _editing = _keyInvalid = _valInvalid = false,
                        );
                      },
                    ),
                  ),
                ],
                spacing: 8,
                runSpacing: 6,
              ),
            ]),
          ),
        ),
    ]);
  }
}
