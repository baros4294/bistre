import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
import '../../shell/controller/mcp_permission_helpers.dart';
import '../shared/settings_ledger_widgets.dart'
    show
        SettingsLtrMetricText,
        SettingsRubricRow,
        resolvePermissionPolicyRailColor;
import '../shared/settings_rows.dart' show SettingsNoticeBox;
import 'mcp_env_editor.dart';
import 'mcp_token_row.dart';
import 'mcp_tools_section.dart';

/// Flat architectural MCP server inspector: semantic status indicator, enabled
/// toggle, discovery/remove actions, default permission, unlimited-item fuzzy
/// tool picker, and vault-backed env/token auth separated by `1 px` hairlines.
class McpServerRow extends StatelessWidget {
  const McpServerRow({
    super.key,
    required this.controller,
    required this.server,
    required this.report,
    this.failure,
    this.checkedAtMs,
    required this.onDiscover,
  });

  final FolioController controller;
  final EngineMcpServerConfig server;
  final EngineMcpDiscoveryReport? report;
  final McpDiscoveryFailure? failure;
  final int? checkedAtMs;
  final VoidCallback? onDiscover;

  static List<BistreDropdownOption<String>> _permOptions(
    BistreLocalizationController l10n,
    String inherited,
  ) => [
    BistreDropdownOption(
      value: 'inherit',
      label: l10n.t(L10nKey.settingsAgentPermInheritEffective, {
        'mode': l10n.t(switch (inherited) {
          'allow' => L10nKey.settingsAgentPermAllow,
          'off' => L10nKey.settingsAgentPermOff,
          _ => L10nKey.settingsAgentPermAsk,
        }),
      }),
    ),
    for (final (v, k) in const [
      ('ask', L10nKey.settingsAgentPermAsk),
      ('allow', L10nKey.settingsAgentPermAllow),
      ('off', L10nKey.settingsAgentPermOff),
    ])
      BistreDropdownOption(value: v, label: l10n.t(k)),
  ];

  double _measureDropdownWidth(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Iterable<String> inheritedModes,
  ) {
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.captionMeta(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: dir == TextDirection.rtl,
    );
    var widest = 0.0;
    for (final mode in inheritedModes.toSet()) {
      for (final opt in _permOptions(l10n, mode)) {
        widest = math.max(
          widest,
          measureSingleLineWidth(
            opt.label,
            style,
            textDirection: dir,
            textScaler: scaler,
          ),
        );
      }
    }
    return (widest + 42.0).ceilToDouble();
  }

  Widget _buildInlineFailure(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    McpDiscoveryFailure err,
  ) {
    final reason = err.reason?.trim();
    final msg = l10n.hasKey(err.diagnosticKey)
        ? l10n.tRawKey(err.diagnosticKey)
        : l10n.t(L10nKey.diagMcpRequestFailed);
    final errInk = BistreAccentOption.readableInk(
      theme.statusErr,
      <Color>[theme.bgCanvas, theme.bgSurface],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return SettingsNoticeBox(
      key: ValueKey('mcp_error_${server.id}'),
      isError: true,
      child: LabelControlLayout(
        gap: BistreSpacing.s8,
        label: bistreColumn([
          InkText.caption(msg, color: errInk),
          if (reason != null && reason.isNotEmpty)
            InkText.caption(l10n.isolate(reason), color: theme.inkSecondary),
        ], start: true),
        control: bistreWrap(
          [
            EngravedButton(
              label: l10n.t(L10nKey.settingsAgentMcpRetry),
              compact: true,
              onPressed: onDiscover,
            ),
            EngravedButton(
              label: l10n.t(L10nKey.chatFixCopyDetails),
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              compact: true,
              icon: BistreUiIcon.copy,
              iconSize: 13,
              onPressed: () => unawaited(
                copyRedactedDiagnostic(
                  controller,
                  err.diagnosticKey,
                  extra: <String>[
                    'server=${server.name}',
                    'transport=${server.transport}',
                    if (server.transport == 'http' &&
                        server.url.trim().isNotEmpty)
                      'url=${server.url.trim()}',
                  ],
                  detail: err.detail,
                  reason: err.reason,
                ),
              ),
            ),
          ],
          spacing: 6,
          center: true,
        ),
      ),
    );
  }

  Widget _permRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String key,
    String label,
    String permKey,
    String inherited,
    double dropdownWidth, {
    bool isTool = false,
  }) {
    final override = mcpPermissionOverrideFor(controller, permKey);
    final effective = override == 'inherit' ? inherited : override;
    final row = LabelControlLayout(
      gap: 8,
      stackGap: 4,
      label: isTool
          ? Directionality(
              textDirection: TextDirection.ltr,
              child: InkText(
                label,
                role: InkTextRole.codeBlock,
                color: effective == 'off' ? theme.inkMuted : theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            )
          : InkText(label, role: InkTextRole.bodyCompact),
      control: SizedBox(
        width: dropdownWidth,
        child: BistreDropdown<String>(
          key: ValueKey(key),
          semanticsLabel: label,
          selected: override,
          expand: true,
          searchable: true,
          reduceMotionOverride: controller.reduceMotionOverride,
          onSelected: (v) =>
              unawaited(setMcpPermissionOverride(controller, permKey, v)),
          options: _permOptions(l10n, inherited),
        ),
      ),
    );
    if (!isTool) return row;
    return SettingsRubricRow(
      rubricKey: ValueKey<String>('mcp_tool_rail_${server.id}_$label'),
      rubricColor: resolvePermissionPolicyRailColor(theme, effective),
      rubricInset: 4,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 0, 4),
      child: row,
    );
  }

  void _updateServer(EngineMcpServerConfig next) =>
      unawaited(updateMcpServerConfig(controller, next, quiet: true));

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int count,
  ) {
    final s = server;
    final rawStatus = failure != null
        ? theme.statusErr
        : (s.enabled ? theme.statusOk : theme.inkMuted);
    final statusInk = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final endpoint = s.transport == 'http'
        ? s.url.trim()
        : [s.command.trim(), ...s.args].where((p) => p.isNotEmpty).join(' ');
    final checkedClock = checkedAtMs == null
        ? null
        : l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(checkedAtMs!),
          );
    return SettingsRubricRow(
      rubricKey: ValueKey<String>('mcp_server_rail_${s.id}'),
      rubricColor: theme.reducedEffects ? theme.borderControl : rawStatus,
      rubricInset: 4,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 0, 2),
      child: LabelControlLayout(
        label: bistreColumn(
          [
            bistreRow(
              [
                bistreDot(statusInk, 6),
                InkText(s.name, role: InkTextRole.labelStrong).exp,
              ],
              spacing: 8,
              max: true,
            ),
            bistreWrap(
              [
                SettingsLtrMetricText(
                  s.transport.toUpperCase(),
                  color: statusInk,
                  fontWeight: FontWeight.w500,
                ),
                if (report != null)
                  SettingsLtrMetricText(
                    'MCP ${report!.negotiatedProtocol}',
                    color: theme.inkMuted,
                  ),
                if (report != null || count > 0)
                  InkText.caption(
                    l10n.t(L10nKey.settingsAgentMcpToolsCount, {
                      'count': count,
                    }),
                    color: theme.inkMuted,
                    singleLine: true,
                    tabularFigures: true,
                  ),
                if (checkedClock != null)
                  SettingsLtrMetricText(
                    checkedClock,
                    key: ValueKey<String>('mcp_checked_at_${s.id}'),
                    color: theme.inkMuted,
                  ),
              ],
              spacing: 10,
              runSpacing: 2,
              center: true,
            ),
            if (endpoint.isNotEmpty)
              Directionality(
                textDirection: TextDirection.ltr,
                child: InkText(
                  endpoint,
                  key: ValueKey<String>('mcp_endpoint_readout_${s.id}'),
                  role: InkTextRole.codeBlock,
                  color: theme.inkMuted,
                  singleLine: true,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          spacing: 3,
          start: true,
        ),
        control: bistreWrap(
          [
            BistreSwitch(
              key: ValueKey('mcp_enabled_${s.id}'),
              value: s.enabled,
              semanticsLabel: s.name,
              reduceMotionOverride: controller.reduceMotionOverride,
              onChanged: (v) => _updateServer(s.copyWith(enabled: v)),
            ),
            AdaptiveTapTarget(
              compact: true,
              child: EngravedButton(
                label: l10n.t(L10nKey.settingsAgentMcpDiscover),
                compact: true,
                borderless: true,
                quiet: true,
                padding: BistreSpacing.xy(6, 6),
                onPressed: onDiscover,
              ),
            ),
            if (endpoint.isNotEmpty)
              AdaptiveTapTarget(
                compact: true,
                child: BistreCopyIconButton(
                  key: ValueKey<String>('mcp_copy_endpoint_${s.id}'),
                  size: 14,
                  dimension: 28,
                  semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                  copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                  onCopy: () {
                    BistreHaptics.confirm();
                    unawaited(Clipboard.setData(ClipboardData(text: endpoint)));
                  },
                ),
              ),
            AdaptiveTapTarget(
              compact: true,
              child: BistreTwoPressConfirmButton.icon(
                key: ValueKey<String>('mcp_remove_${s.id}'),
                iconSize: 14,
                dimension: 28,
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove, {
                  'name': s.name,
                }),
                confirmLabel: l10n.t(L10nKey.settingsAgentMcpRemoveConfirm),
                onConfirmed: () =>
                    unawaited(controller.mcpController.removeMcpServer(s.id)),
              ),
            ),
          ],
          spacing: 4,
          runSpacing: 6,
          center: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller, s = server;
    final tools = report?.toolNames.isNotEmpty == true
        ? (report!.toolNames.toSet().toList()..sort())
        : cachedMcpToolsFor(ctrl, s.id);
    final serverInherited = ctrl.threadWorkspaceController.toolPermissionFor(
      'mcp',
    );
    final toolInherited = effectiveMcpServerPermissionFor(ctrl, s.id);
    final dropdownWidth = _measureDropdownWidth(context, theme, l10n, <String>[
      serverInherited,
      toolInherited,
    ]);
    return bistreColumn([
      _buildHeader(theme, l10n, report?.toolNames.length ?? tools.length),
      if (failure case final err?) _buildInlineFailure(theme, l10n, err),
      const FolioDivider(),
      _permRow(
        theme,
        l10n,
        'mcp_server_perm_${s.id}',
        l10n.t(L10nKey.settingsAgentMcpServerPerm),
        mcpServerPermissionKey(s.id),
        serverInherited,
        dropdownWidth,
      ),
      if (tools.isNotEmpty) ...[
        const FolioDivider(),
        McpToolsDisclosureSection(
          serverId: s.id,
          tools: tools,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          rowBuilder: (tool) => BistreSpacing.xy(0, 5).pad(
            _permRow(
              theme,
              l10n,
              'mcp_tool_perm_${s.id}_$tool',
              tool,
              mcpToolPermissionKey(s.id, tool),
              toolInherited,
              dropdownWidth,
              isTool: true,
            ),
          ),
        ),
      ],
      const FolioDivider(),
      if (s.transport == 'stdio')
        McpEnvEditor(
          key: ValueKey('mcp_env_${s.id}'),
          controller: ctrl,
          server: s,
        )
      else
        McpTokenRow(
          key: ValueKey(s.id),
          controller: ctrl,
          serverId: s.id,
          authMode: s.authMode,
          onAuthModeChanged: (m) => _updateServer(s.copyWith(authMode: m)),
        ),
    ], spacing: BistreSpacing.s12);
  }
}
