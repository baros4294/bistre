import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
import '../../shell/controller/mcp_permission_helpers.dart';
import '../shared/settings_ledger_widgets.dart'
    show SettingsLtrMetricText, SettingsRubricRow;
import '../shared/settings_rows.dart' show SettingsNoticeBox;
import 'mcp_env_editor.dart';
import 'mcp_token_row.dart';

/// Flat architectural MCP server inspector: semantic status indicator, enabled
/// toggle, discovery/remove actions, default permission, unlimited-item fuzzy
/// tool picker, and vault-backed env/token auth separated by `1 px` hairlines.
class McpServerRow extends StatefulWidget {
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

  @override
  State<McpServerRow> createState() => _McpServerRowState();
}

class _McpServerRowState extends State<McpServerRow> {
  final TextEditingController _toolSearchCtrl = TextEditingController();
  final FocusNode _toolSearchFocus = FocusNode();
  bool _toolsExpanded = false;
  bool _toolSearchFocused = false;
  String _toolQuery = '';
  FuzzySearchIndex<String>? _toolIndex;
  int _toolIndexSig = 0;

  @override
  void initState() {
    super.initState();
    _toolSearchFocus.addListener(_onToolSearchFocus);
  }

  @override
  void didUpdateWidget(covariant McpServerRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.server.id != widget.server.id) {
      _toolSearchCtrl.clear();
      _toolQuery = '';
    }
  }

  @override
  void dispose() {
    _toolSearchFocus.removeListener(_onToolSearchFocus);
    _toolSearchCtrl.dispose();
    _toolSearchFocus.dispose();
    super.dispose();
  }

  void _onToolSearchFocus() {
    if (_toolSearchFocused != _toolSearchFocus.hasFocus) {
      setState(() => _toolSearchFocused = _toolSearchFocus.hasFocus);
    }
  }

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

  Future<void> _copyFailureDetails(McpDiscoveryFailure err) =>
      copyRedactedDiagnostic(
        widget.controller,
        err.diagnosticKey,
        extra: <String>[
          'server=${widget.server.name}',
          'transport=${widget.server.transport}',
          if (widget.server.transport == 'http' &&
              widget.server.url.trim().isNotEmpty)
            'url=${widget.server.url.trim()}',
        ],
        detail: err.detail,
        reason: err.reason,
      );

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
      key: ValueKey('mcp_error_${widget.server.id}'),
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
              onPressed: widget.onDiscover,
            ),
            EngravedButton(
              label: l10n.t(L10nKey.chatFixCopyDetails),
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              compact: true,
              icon: BistreUiIcon.copy,
              iconSize: 13,
              onPressed: () => unawaited(_copyFailureDetails(err)),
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
    String inherited, {
    bool isTool = false,
  }) {
    final override = mcpPermissionOverrideFor(widget.controller, permKey);
    final effective = override == 'inherit' ? inherited : override;
    final rawPolicyColor = switch (effective) {
      'allow' => theme.statusOk,
      'off' => theme.inkMuted,
      _ => theme.accentBrass,
    };
    final policyRailColor = theme.reducedEffects
        ? theme.borderControl
        : rawPolicyColor;
    final policyInk = BistreAccentOption.readableInk(
      rawPolicyColor,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final row = LabelControlLayout(
      gap: 8,
      stackGap: 4,
      label: isTool
          ? bistreRow(
              [
                bistreDot(policyInk, 5),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: InkText(
                    label,
                    role: InkTextRole.codeBlock,
                    color: effective == 'off'
                        ? theme.inkMuted
                        : theme.inkPrimary,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ).exp,
              ],
              spacing: 8,
              max: true,
            )
          : InkText(label, role: InkTextRole.bodyCompact),
      control: BistreDropdown<String>(
        key: ValueKey(key),
        semanticsLabel: label,
        selected: override,
        searchable: true,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onSelected: (v) =>
            unawaited(setMcpPermissionOverride(widget.controller, permKey, v)),
        options: _permOptions(l10n, inherited),
      ),
    );
    if (!isTool) return row;
    return SettingsRubricRow(
      rubricKey: ValueKey<String>('mcp_tool_rail_${widget.server.id}_$label'),
      rubricColor: policyRailColor,
      rubricInset: 4,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 0, 4),
      child: row,
    );
  }

  void _updateServer(EngineMcpServerConfig next) =>
      unawaited(updateMcpServerConfig(widget.controller, next, quiet: true));

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int count,
  ) {
    final s = widget.server;
    final rawStatus = widget.failure != null
        ? theme.statusErr
        : (s.enabled ? theme.statusOk : theme.inkMuted);
    final statusInk = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final railColor = theme.reducedEffects ? theme.borderControl : rawStatus;
    final endpoint = s.transport == 'http'
        ? s.url.trim()
        : <String>[
            s.command.trim(),
            ...s.args,
          ].where((p) => p.isNotEmpty).join(' ');
    final checkedMs = widget.checkedAtMs;
    final checkedClock = checkedMs == null
        ? null
        : l10n.formatClockTime(DateTime.fromMillisecondsSinceEpoch(checkedMs));
    return SettingsRubricRow(
      rubricKey: ValueKey<String>('mcp_server_rail_${s.id}'),
      rubricColor: railColor,
      rubricInset: 4,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 0, 2),
      child: BistreActionRow(
        builder: (_, hovered, focused) => LabelControlLayout(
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
                  if (widget.report != null)
                    SettingsLtrMetricText(
                      'MCP ${widget.report!.negotiatedProtocol}',
                      color: theme.inkMuted,
                    ),
                  if (widget.report != null || count > 0)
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
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                onChanged: (v) => _updateServer(s.copyWith(enabled: v)),
              ),
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(L10nKey.settingsAgentMcpDiscover),
                  compact: true,
                  borderless: true,
                  quiet: true,
                  onPressed: widget.onDiscover,
                ),
              ),
              if (endpoint.isNotEmpty)
                RestAccessibleActions(
                  visible: hovered || focused || isTouchViewport(context),
                  collapseWhenHidden: false,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                  child: AdaptiveTapTarget(
                    compact: true,
                    child: BistreCopyIconButton(
                      key: ValueKey<String>('mcp_copy_endpoint_${s.id}'),
                      size: 13,
                      dimension: 28,
                      semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                      copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                      onCopy: () {
                        BistreHaptics.confirm();
                        unawaited(
                          Clipboard.setData(ClipboardData(text: endpoint)),
                        );
                      },
                    ),
                  ),
                ),
              AdaptiveTapTarget(
                compact: true,
                child: BistreTwoPressConfirmButton.icon(
                  key: ValueKey<String>('mcp_remove_${s.id}'),
                  semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove, {
                    'name': s.name,
                  }),
                  confirmLabel: l10n.t(L10nKey.settingsAgentMcpRemoveConfirm),
                  onConfirmed: () => unawaited(
                    widget.controller.mcpController.removeMcpServer(s.id),
                  ),
                ),
              ),
            ],
            spacing: 8,
            runSpacing: 6,
            center: true,
          ),
        ),
      ),
    );
  }

  Widget _buildToolSearchInput(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String sid,
    int visibleCount,
    int totalCount,
  ) {
    final fill = _toolSearchFocused || theme.reducedEffects
        ? theme.bgElevated
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
    final border = _toolSearchFocused
        ? theme.accentBrass
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
    return bistreRow(
      [
        EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.control,
            borderColor: border,
            borderWidth: _toolSearchFocused ? 1.5 : 1,
          ),
          child: BistreSpacing.xy(8, 5).pad(
            bistreRow([
              BistreUiIcon.search.glyph(
                12,
                _toolSearchFocused ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 6),
              QuillInput(
                key: ValueKey<String>('mcp_tool_search_$sid'),
                controller: _toolSearchCtrl,
                focusNode: _toolSearchFocus,
                placeholder: l10n.t(L10nKey.settingsAgentMcpSearchTools),
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpSearchTools),
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onSubmitted: () {},
                onChanged: (v) => setState(() => _toolQuery = v),
              ).exp,
              if (_toolQuery.isNotEmpty)
                bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  () {
                    _toolSearchCtrl.clear();
                    setState(() => _toolQuery = '');
                  },
                  size: 11,
                  dimension: 22,
                ),
            ], max: true),
          ),
        ).exp,
        SettingsLtrMetricText(
          _toolQuery.trim().isEmpty
              ? '$totalCount'
              : '$visibleCount / $totalCount',
          key: ValueKey<String>('mcp_tool_count_$sid'),
          color: theme.inkMuted,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _buildToolsSection(
    BistreLocalizationController l10n,
    BistreThemeData theme,
    List<String> tools,
  ) {
    final sid = widget.server.id;
    final inherited = effectiveMcpServerPermissionFor(widget.controller, sid);
    final List<String> filtered;
    if (_toolQuery.trim().isEmpty) {
      filtered = tools;
    } else {
      final sig = Object.hashAll(tools);
      if (_toolIndex == null || _toolIndexSig != sig) {
        _toolIndexSig = sig;
        _toolIndex = FuzzySearchIndex<String>(
          tools,
          fieldsOf: (t) => <String>[t],
        );
      }
      filtered = _toolIndex!.search(_toolQuery);
    }
    final label = l10n.t(L10nKey.settingsAgentMcpToolsCount, {
      'count': tools.length,
    });

    Widget buildToolRow(String tool) => BistreSpacing.xy(0, 5).pad(
      _permRow(
        theme,
        l10n,
        'mcp_tool_perm_${sid}_$tool',
        tool,
        mcpToolPermissionKey(sid, tool),
        inherited,
        isTool: true,
      ),
    );

    return bistreColumn([
      AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: ValueKey('mcp_tools_toggle_$sid'),
          expanded: _toolsExpanded,
          semanticsLabel: label,
          onTap: () => setState(() => _toolsExpanded = !_toolsExpanded),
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
                    open: _toolsExpanded,
                    size: 11,
                    color: _toolsExpanded
                        ? theme.accentBrass
                        : theme.inkSecondary,
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                  ),
                  InkText.label(
                    label,
                    color: theme.inkPrimary,
                    tabularFigures: true,
                    singleLine: true,
                  ).exp,
                ],
                spacing: 6,
                max: true,
              ),
            ),
          ),
        ),
      ),
      DisclosureReveal(
        open: _toolsExpanded,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        childBuilder: (_) => BistreSpacing.steb(8, 8, 0, 0).pad(
          DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(
                  color: theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline,
                  width: 1,
                ),
              ),
            ),
            child: BistreSpacing.only(s: 10).pad(
              bistreColumn([
                if (tools.length > 3)
                  _buildToolSearchInput(
                    theme,
                    l10n,
                    sid,
                    filtered.length,
                    tools.length,
                  ),
                if (filtered.isEmpty)
                  BistreLiveStatus.text(
                    l10n.t(L10nKey.commonNoMatches),
                    color: theme.inkMuted,
                    padding: BistreSpacing.xy(4, 8),
                    debounce: BistreLiveStatus.defaultDebounce,
                  )
                else if (filtered.length > 8)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 320),
                    child: ListView.separated(
                      key: ValueKey<String>('mcp_tool_list_$sid'),
                      padding: EdgeInsets.zero,
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) => const FolioDivider(),
                      itemBuilder: (_, index) => buildToolRow(filtered[index]),
                    ),
                  )
                else
                  bistreColumn([
                    for (var i = 0; i < filtered.length; i++) ...[
                      if (i > 0) const FolioDivider(),
                      buildToolRow(filtered[i]),
                    ],
                  ]),
              ], spacing: BistreSpacing.s8),
            ),
          ),
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final s = widget.server;
    final tools = widget.report?.toolNames.isNotEmpty == true
        ? (widget.report!.toolNames.toSet().toList()..sort())
        : cachedMcpToolsFor(ctrl, s.id);
    return bistreColumn([
      _buildHeader(
        theme,
        l10n,
        widget.report?.toolNames.length ?? tools.length,
      ),
      if (widget.failure case final err?) _buildInlineFailure(theme, l10n, err),
      const FolioDivider(),
      _permRow(
        theme,
        l10n,
        'mcp_server_perm_${s.id}',
        l10n.t(L10nKey.settingsAgentMcpServerPerm),
        mcpServerPermissionKey(s.id),
        ctrl.threadWorkspaceController.toolPermissionFor('mcp'),
      ),
      if (tools.isNotEmpty) ...[
        const FolioDivider(),
        _buildToolsSection(l10n, theme, tools),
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
