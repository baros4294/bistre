import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/android_setup_modals.dart';
import '../shell/schema_settings_sheet.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import '../shell/settings_search.dart' show SettingsDisclosureIds;
import 'agent_sleep_section.dart';
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';
import 'memory_skills_settings_view.dart';
import 'shell_prefix_allowlist_card.dart';
import 'web_search_settings_card.dart';
import 'workspace_hooks_card.dart';

enum _AgentPage {
  workspace,
  mcp,
  background,
  device,
  memory,
  schedules,
  skills,
}

/// Vertical drill-down hub for Agent settings subpages.
class AgentToolsSettingsView extends StatefulWidget {
  const AgentToolsSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<AgentToolsSettingsView> createState() => _AgentToolsSettingsViewState();
}

class _AgentToolsSettingsViewState extends State<AgentToolsSettingsView>
    with
        SettingsControllerListenerMixin<AgentToolsSettingsView>,
        SettingsHubMixin<AgentToolsSettingsView, _AgentPage> {
  late BistreThemeData _t;
  late BistreLocalizationController _l;
  final SettingsTextFields _mcpFields = SettingsTextFields(2);

  String _mcpTransport = 'http';
  bool _registryOpen = false, _discoveringIdBusy = false;
  final _mcpErrors = <L10nKey?>[null, null];

  void _setMcpErrors([L10nKey? a, L10nKey? b]) => setState(() {
    _mcpErrors[0] = a;
    _mcpErrors[1] = b;
  });

  final _mcpOutcomes = <String, McpDiscoveryOutcome>{};

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.agent;
  @override
  void onListenedControllerChanged() {
    if (mounted) _syncTarget();
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  static const _kSleepAnc = <String>[
    'agent.keep_awake',
    'agent.windows_battery',
    'agent.daemon_keep_alive',
    'agent.unattended_policy',
    'agent.android_keep_ready',
    'agent.android_battery',
  ];

  static const _kDeviceAnc = <String>[
    'agent.computer_use',
    'agent.phone_use',
    'agent.termux',
  ];

  @override
  _AgentPage? resolveHubPage(String? sec, String? anc) {
    if (anc != null && anc.isNotEmpty) {
      if (anc == 'agent.skills' || anc == 'agent.app_skills') {
        return _AgentPage.skills;
      }
      if (anc == 'agent.memory') return _AgentPage.memory;
      if (anc == 'agent.automations') return _AgentPage.schedules;
      if (anc == 'agent.mcp' || anc.startsWith('agent.mcp.')) {
        return _AgentPage.mcp;
      }
      if (_kSleepAnc.any((p) => anc == p || anc.startsWith('$p.'))) {
        return _AgentPage.background;
      }
      if (_kDeviceAnc.any((p) => anc == p || anc.startsWith('$p.'))) {
        return _AgentPage.device;
      }
      if (anc.startsWith('agent.')) return _AgentPage.workspace;
    }
    return switch (sec) {
      'workspace' || 'agent' || 'tools' => _AgentPage.workspace,
      'mcp' => _AgentPage.mcp,
      'sleep' || 'background' || 'runtime' => _AgentPage.background,
      'device' => _AgentPage.device,
      'memory' => _AgentPage.memory,
      'schedules' || 'automations' => _AgentPage.schedules,
      'skills' => _AgentPage.skills,
      _ => null,
    };
  }

  @override
  void initState() {
    super.initState();
    _syncTarget(fromInit: true);
    // After the first frame: a refresh can notify the controller, which must never happen
    // while this view is still being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(widget.controller.refreshWorkspaceHooks());
      unawaited(
        widget.controller.threadWorkspaceController
            .refreshShellPrefixAllowlist(),
      );
      if (BistrePowerGuardHost.isAndroid) {
        unawaited(
          widget.controller.hostHandoffController.refreshAndroidHostStates(),
        );
      }
    });
  }

  @override
  void didUpdateWidget(covariant AgentToolsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTarget();
  }

  void _syncTarget({bool fromInit = false}) {
    syncHubTarget(fromInit: fromInit);
    if (!_registryOpen &&
        widget.controller.prefs.pendingSettingsDisclosureId ==
            SettingsDisclosureIds.mcpRegistry) {
      fromInit ? _registryOpen = true : setState(() => _registryOpen = true);
    }
  }

  @override
  void dispose() {
    disposeHub();
    _mcpFields.dispose();
    super.dispose();
  }

  void _openTermuxSetup({bool reinstall = false}) => unawaited(
    showAndroidTermuxSetupModal(
      context,
      controller: widget.controller,
      showReinstallHint: reinstall,
    ),
  );

  Future<void> _requestTermuxGrant() async {
    final res = await widget.controller.hostHandoffController
        .requestAndroidTermuxPermission();
    if (mounted && !res.granted)
      _openTermuxSetup(reinstall: res.status == 'settings_or_reinstall');
  }

  Future<void> _toggleTermuxBridge(bool enabled) async {
    final c = widget.controller;
    await c.setTermuxBridgeEnabled(enabled);
    if (!enabled || !mounted) return;
    await c.hostHandoffController.refreshAndroidHostStates();
    if (!mounted) return;
    final st = c.hostHandoffController.androidTermuxStatus;
    if (!st.installed || !st.permissionDeclared) {
      _openTermuxSetup();
    } else if (!st.permissionGranted) {
      await _requestTermuxGrant();
    }
  }

  Future<void> _togglePhoneUse(bool enabled) async {
    final c = widget.controller;
    await c.applySettingMutation(
      EngineSettingMutation.boolValue('computer_use_enabled', enabled),
      quiet: true,
    );
    if (!enabled || !BistrePowerGuardHost.isAndroid || !mounted) return;
    await c.hostHandoffController.refreshAndroidHostStates();
    if (mounted &&
        !c.hostHandoffController.androidAccessibilityStatus.enabled) {
      unawaited(showAndroidPhoneUseSetupModal(context, controller: c));
    }
  }

  Future<void> _addMcpServer() async {
    final name = _mcpFields.ctrls[0].text.trim(),
        ep = _mcpFields.ctrls[1].text.trim(),
        isHttp = _mcpTransport == 'http';
    final tokens = isHttp
        ? const <String>[]
        : (tokenizeCommandArgs(ep) ?? const <String>[]);
    final nErr = name.isEmpty ? L10nKey.settingsAgentMcpNameRequired : null;
    final tErr = isHttp
        ? (isValidSettingsHttpUrl(ep) ? null : L10nKey.settingsAgentInvalidUrl)
        : (tokens.isEmpty ? L10nKey.settingsAgentMcpInvalidCmd : null);
    if (nErr != null || tErr != null) {
      _setMcpErrors(nErr, tErr);
      _mcpFields.focus[nErr != null ? 0 : 1].requestFocus();
      return;
    }
    if (_mcpErrors[0] != null || _mcpErrors[1] != null) _setMcpErrors();
    final c = widget.controller;
    await c.addMcpServer(
      EngineMcpServerConfig(
        id: uniqueSettingsId('mcp', c.mcpServers.map((s) => s.id)),
        name: name,
        transport: _mcpTransport,
        command: tokens.firstOrNull ?? '',
        args: tokens.length > 1 ? tokens.sublist(1) : const [],
        url: isHttp ? ep : '',
      ),
    );
    if (mounted) {
      for (final f in _mcpFields.ctrls) {
        f.clear();
      }
    }
  }

  Future<void> _discoverServer(EngineMcpServerConfig server) async {
    setState(() => _discoveringIdBusy = true);
    final outcome = await widget.controller.mcpController.discoverMcpServer(
      server,
    );
    if (!mounted) return;
    setState(() {
      _discoveringIdBusy = false;
      final prev = _mcpOutcomes[server.id];
      _mcpOutcomes[server.id] = (
        report: outcome.report ?? prev?.report,
        failure: outcome.report != null ? null : outcome.failure,
      );
    });
  }

  /// Cached width measurement for the per-tool permission section (`TextPainter` memoization).
  Object? _permMeasureKey;
  double _cachedSegWidth = 0, _cachedWidestLabel = 0;

  /// Each tool id core checks, with its name in words.
  static const List<(String, L10nKey)> _kPermissionTools = <(String, L10nKey)>[
    ('read_file', L10nKey.settingsAgentToolReadFile),
    ('edit_file', L10nKey.settingsAgentToolEditFile),
    ('grep', L10nKey.settingsAgentToolGrep),
    ('glob', L10nKey.settingsAgentToolGlob),
    ('shell', L10nKey.settingsAgentToolShell),
    ('web_fetch', L10nKey.settingsAgentToolWebFetch),
    ('web_search', L10nKey.settingsAgentWebSearch),
    ('mcp', L10nKey.settingsAgentToolMcp),
    ('agent_delegate', L10nKey.settingsAgentToolAgentDelegate),
  ];

  Widget _mcpField(int i, L10nKey label, L10nKey ph) => SettingsLabeledInput(
    label: _l.t(label),
    controller: _mcpFields.ctrls[i],
    focusNode: _mcpFields.focus[i],
    placeholder: _l.t(ph),
    errorText: _mcpErrors[i] == null ? null : _l.t(_mcpErrors[i]!),
    technical: i == 1,
    onChanged: (_) =>
        _mcpErrors[i] != null ? setState(() => _mcpErrors[i] = null) : null,
    onSubmitted: () => unawaited(_addMcpServer()),
  );
  static const _kHubItems =
      <(String, BistreUiIcon, L10nKey, L10nKey, _AgentPage)>[
        (
          'agent_hub_workspace',
          BistreUiIcon.folder,
          L10nKey.settingsSubtabAgentWorkspaceTools,
          L10nKey.settingsAgentWorkspaceHubHint,
          _AgentPage.workspace,
        ),
        (
          'agent_hub_mcp',
          BistreUiIcon.mcpPlug,
          L10nKey.settingsSubtabAgentMcp,
          L10nKey.settingsAgentMcpHubHint,
          _AgentPage.mcp,
        ),
        (
          'agent_hub_background',
          BistreUiIcon.awake,
          L10nKey.settingsSubtabAgentBackground,
          L10nKey.settingsAgentBackgroundHubHint,
          _AgentPage.background,
        ),
        (
          'agent_hub_device',
          BistreUiIcon.terminal,
          L10nKey.settingsSubtabAgentDevice,
          L10nKey.settingsAgentDeviceHubHint,
          _AgentPage.device,
        ),
        (
          'agent_hub_memory',
          BistreUiIcon.memory,
          L10nKey.settingsSubtabAgentMemory,
          L10nKey.settingsAgentMemoryHubHint,
          _AgentPage.memory,
        ),
        (
          'agent_hub_schedules',
          BistreUiIcon.refresh,
          L10nKey.settingsSubtabAgentSchedules,
          L10nKey.settingsAgentSchedulesHubHint,
          _AgentPage.schedules,
        ),
        (
          'agent_hub_skills',
          BistreUiIcon.bookOpen,
          L10nKey.skillsHubTitle,
          L10nKey.settingsAgentSkillsHubHint,
          _AgentPage.skills,
        ),
      ];

  @override
  Widget build(BuildContext context) {
    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    return buildHubPageView(
      context,
      hubTitle: L10nKey.settingsTabAgent,
      items: _kHubItems,
      bottom: 32,
      buildPage: (page) => switch (page) {
        _AgentPage.workspace => _buildWorkspaceTab(),
        _AgentPage.mcp => _buildMcpTab(),
        _AgentPage.background => [
          buildAgentSleepSection(context, ctrl: widget.controller, l10n: _l),
        ],
        _AgentPage.device => buildAgentDeviceSection(
          context,
          ctrl: widget.controller,
          l10n: _l,
          onTogglePhoneUse: (v) => unawaited(_togglePhoneUse(v)),
          onToggleTermux: (v) => unawaited(_toggleTermuxBridge(v)),
          onRequestTermuxGrant: () => unawaited(_requestTermuxGrant()),
        ),
        _AgentPage.memory => [
          MemorySkillsSettingsView(
            controller: widget.controller,
            embedded: true,
            section: AgentLibrarySection.memory,
          ),
        ],
        _AgentPage.schedules => [
          MemorySkillsSettingsView(
            controller: widget.controller,
            embedded: true,
            section: AgentLibrarySection.schedules,
          ),
        ],
        _AgentPage.skills => [
          MemorySkillsSettingsView(
            controller: widget.controller,
            embedded: true,
            section: AgentLibrarySection.skills,
          ),
        ],
      },
    );
  }

  Widget _buildWorkspaceFolderRow(String folder) {
    final ctrl = widget.controller;
    final active = ctrl.workspaceRootPath.trim() == folder.trim();
    return (const EdgeInsetsDirectional.only(bottom: 6)).pad(
      bistreRow([
        PressableArea(
          label: folder,
          selected: active,
          onPressed: () => unawaited(
            ctrl.threadWorkspaceController.setActiveWorkspaceFolder(folder),
          ),
          child: bistreRow([
            active
                ? const BistreIcon.accent(BistreUiIcon.folder, size: 13)
                : BistreUiIcon.folder.glyph(13, _t.inkMuted),
            const SizedBox(width: 8),
            OwnDirection(
              text: folder,
              child: InkText(
                folder,
                role: InkTextRole.codeBlock,
                color: active ? _t.inkPrimary : _t.inkSecondary,
                singleLine: true,
              ),
            ).exp,
            if (active) ...[
              const SizedBox(width: 6),
              const BistreIcon.accent(BistreUiIcon.check, size: 12),
            ],
          ], max: true),
        ).exp,
        bistreCloseButton(
          _l.t(L10nKey.settingsAgentRemoveFolder, {'folder': folder}),
          () => unawaited(
            ctrl.threadWorkspaceController.removeWorkspaceFolder(folder),
          ),
          size: 12,
        ),
      ], max: true),
    );
  }

  List<Widget> _buildWorkspaceTab() {
    final tr = _l.t, ctrl = widget.controller;
    return [
      SchemaSettingsSheet(
        controller: ctrl,
        sectionIds: const ['agent.workspace'],
      ),
      BistreSettingsSection(
        anchorKey: 'agent.workspace_dir',
        title: tr(L10nKey.settingsAgentWorkspaceDir),
        children: [
          const EdgeInsetsDirectional.all(16).pad(
            bistreColumn([
              if (ctrl
                  .threadWorkspaceController
                  .activeGitBranch
                  .isNotEmpty) ...[
                WaxSealBadge(
                  label: ctrl.threadWorkspaceController.activeGitBranch,
                ),
                const SizedBox(height: 8),
              ],
              if (ctrl.threadWorkspaceController.workspaceFolders.isEmpty)
                InkText.compact(
                  tr(L10nKey.settingsAgentNoFolders),
                  color: _t.inkMuted,
                )
              else
                for (final folder
                    in ctrl.threadWorkspaceController.workspaceFolders)
                  _buildWorkspaceFolderRow(folder),
              const SizedBox(height: 10),
              bistreWrap(
                [
                  EngravedButton(
                    label:
                        ctrl.threadWorkspaceController.workspaceFolders.isEmpty
                        ? tr(L10nKey.settingsAgentChooseFolder)
                        : tr(L10nKey.settingsAgentAddFolder),
                    compact: true,
                    icon: BistreUiIcon.folder,
                    onPressed: () async {
                      final picked = await BistreDesktopHost.pickLocalFolder(
                        title: tr(L10nKey.settingsAgentWorkspaceDir),
                      );
                      if (picked != null && picked.isNotEmpty) {
                        await ctrl.threadWorkspaceController
                            .addAndActivateWorkspaceFolder(picked);
                      }
                    },
                  ),
                  if (ctrl
                      .threadWorkspaceController
                      .workspaceFolders
                      .isNotEmpty)
                    BistreTwoPressConfirmButton.labeled(
                      key: const Key('agent_workspace_folders_clear'),
                      label: tr(L10nKey.settingsProfileAvatarClear),
                      confirmLabel: tr(
                        L10nKey.settingsAgentShellAllowlistClearConfirm,
                      ),
                      confirmSemanticsLabel: tr(
                        L10nKey.settingsAgentWorkspaceClearConfirm,
                        {
                          'count': ctrl
                              .threadWorkspaceController
                              .workspaceFolders
                              .length,
                        },
                      ),
                      onConfirmed: () => unawaited(
                        ctrl.threadWorkspaceController.clearWorkspaceFolders(),
                      ),
                    ),
                ],
                spacing: 8,
                runSpacing: 6,
              ),
            ], start: true),
          ),
        ],
      ),
      LayoutBuilder(
        builder: (context, constraints) {
          final dir = Directionality.of(context);
          final scaler = MediaQuery.textScalerOf(context);
          const permPairs = [
            ('ask', L10nKey.settingsAgentPermAsk),
            ('allow', L10nKey.settingsAgentPermAllow),
            ('off', L10nKey.settingsAgentPermOff),
          ];
          final mk = Object.hash(
            ctrl.settings.locale,
            dir,
            scaler.scale(14),
            _t.typography,
          );
          if (_permMeasureKey != mk) {
            double mw(L10nKey k, TextStyle s) => measureSingleLineWidth(
              tr(k),
              s,
              textDirection: dir,
              textScaler: scaler,
            );
            final tp = _t.typography, ink = _t.inkPrimary;
            _cachedSegWidth = permPairs.fold(
              72.0,
              (a, p) =>
                  a + mw(p.$2, BistreTypography.captionMeta(ink, config: tp)),
            );
            final ls = BistreTypography.bodyCompact(ink, config: tp);
            _cachedWidestLabel = _kPermissionTools
                .map((p) => mw(p.$2, ls))
                .reduce((a, b) => a > b ? a : b);
            _permMeasureKey = mk;
          }
          final compact =
              _cachedWidestLabel + 16 + _cachedSegWidth >
              constraints.maxWidth - 34;
          return BistreSettingsSection(
            anchorKey: 'agent.permissions',
            title: tr(L10nKey.settingsAgentPermissionsTitle),
            children: [
              for (final (tool, name) in _kPermissionTools)
                BistreSettingRow(
                  key: ValueKey('tool_perm_row_$tool'),
                  label: tr(name),
                  forceStacked: compact ? null : false,
                  trailing: compact
                      ? BistreDropdown<String>(
                          key: ValueKey('tool_perm_dropdown_$tool'),
                          semanticsLabel: tr(name),
                          selected: ctrl.threadWorkspaceController
                              .toolPermissionFor(tool),
                          onSelected: (v) => unawaited(
                            ctrl.threadWorkspaceController.setToolPermission(
                              tool,
                              v,
                            ),
                          ),
                          options: settingsDropdownOptions(_l, permPairs),
                        )
                      : BistreSegmentedControl<String>(
                          semanticsLabel: tr(name),
                          selected: ctrl.threadWorkspaceController
                              .toolPermissionFor(tool),
                          onSelected: (v) => unawaited(
                            ctrl.threadWorkspaceController.setToolPermission(
                              tool,
                              v,
                            ),
                          ),
                          options: settingsSegmentedOptions(_l, permPairs),
                        ),
                ),
            ],
          );
        },
      ),
      ShellPrefixAllowlistCard(controller: ctrl),
      if (ctrl.threadWorkspaceController.workspaceHooks case final hooks?)
        buildWorkspaceHooksCard(
          _l,
          hooks: hooks,
          onAllow: () =>
              unawaited(ctrl.threadWorkspaceController.approveWorkspaceHooks()),
        ),
      WebSearchSettingsCard(controller: ctrl),
    ];
  }

  List<Widget> _buildMcpTab() {
    final tr = _l.t, ctrl = widget.controller, servers = ctrl.mcpServers;
    EngravedButton compactBtn(L10nKey label, VoidCallback onTap) =>
        EngravedButton(label: tr(label), compact: true, onPressed: onTap);
    return [
      BistreSettingAnchor(
        anchorKey: 'agent.mcp',
        borderRadius: BistreRadius.surface,
        child: FolioSurface(
          tone: FolioTone.elevated,
          padding: const EdgeInsetsDirectional.all(18),
          boxShadow: _t.cardShadow,
          child: LayoutBuilder(
            builder: (context, mcpBox) {
              final narrow = mcpBox.maxWidth < BistreBreakpoints.compactPane;
              final secondary = [
                EngravedButton(
                  label: tr(L10nKey.settingsAgentMcpRegistryOpen),
                  compact: true,
                  expanded: _registryOpen,
                  trailing:
                      (_registryOpen
                              ? BistreUiIcon.chevronUp
                              : BistreUiIcon.chevronDown)
                          .glyph(
                            11,
                            _registryOpen ? _t.accentBrass : _t.inkSecondary,
                          ),
                  onPressed: () =>
                      setState(() => _registryOpen = !_registryOpen),
                ),
                compactBtn(
                  L10nKey.settingsAgentImportMcpJson,
                  () =>
                      unawaited(showMcpImportDialog(context, controller: ctrl)),
                ),
              ];
              final isHttp = _mcpTransport == 'http';
              final nameF = _mcpField(
                0,
                L10nKey.settingsAgentMcpNameLabel,
                L10nKey.settingsAgentMcpServerPlaceholder,
              );
              final targetF = _mcpField(
                1,
                isHttp
                    ? L10nKey.settingsAgentMcpUrlLabel
                    : L10nKey.settingsAgentMcpCmdLabel,
                isHttp
                    ? L10nKey.placeholderServerUrl
                    : L10nKey.placeholderMcpCommand,
              );
              return bistreColumn([
                bistreRow(
                  [
                    const BistreIcon.accent(BistreUiIcon.server),
                    SettingsPageHeader(
                      title: tr(L10nKey.settingsAgentMcpTitle),
                      role: InkTextRole.titleMedium,
                    ).exp,
                    if (!narrow) bistreWrap(secondary, spacing: 6),
                  ],
                  spacing: 8,
                  max: true,
                ),
                const SizedBox(height: 12),
                if (servers.isNotEmpty) ...[
                  for (final srv in servers) ...[
                    McpServerRow(
                      controller: ctrl,
                      server: srv,
                      report: _mcpOutcomes[srv.id]?.report,
                      failure: _mcpOutcomes[srv.id]?.failure,
                      onDiscover: _discoveringIdBusy
                          ? null
                          : () => unawaited(_discoverServer(srv)),
                    ),
                    const SizedBox(height: 8),
                  ],
                  const SizedBox(height: 6),
                ],
                BistreSegmentedControl<String>(
                  semanticsLabel: tr(L10nKey.settingsAgentMcpTransport),
                  selected: _mcpTransport,
                  onSelected: (v) => setState(() {
                    _mcpTransport = v;
                    _mcpErrors[0] = _mcpErrors[1] = null;
                  }),
                  options: settingsSegmentedOptions(_l, const [
                    ('http', L10nKey.settingsAgentTransportHttp),
                    ('stdio', L10nKey.settingsAgentTransportStdio),
                  ]),
                ).align(AlignmentDirectional.centerStart),
                if (narrow) ...[
                  const SizedBox(height: 8),
                  BistreActionBar(secondary: secondary),
                ],
                const SizedBox(height: 12),
                if (narrow) ...[
                  nameF,
                  const SizedBox(height: 8),
                  targetF,
                ] else
                  bistreRow(
                    [
                      Expanded(flex: 2, child: nameF),
                      Expanded(flex: 3, child: targetF),
                    ],
                    spacing: 8,
                    max: true,
                    crossAxisAlignment: CrossAxisAlignment.start,
                  ),
                const SizedBox(height: 10),
                EngravedButton(
                  label: tr(L10nKey.settingsAgentMcpAdd),
                  primary: true,
                  compact: true,
                  onPressed: () => unawaited(_addMcpServer()),
                ).align(AlignmentDirectional.centerEnd),
                if (servers.isEmpty && !_registryOpen) ...[
                  const SizedBox(height: 14),
                  const FolioDivider(),
                  _buildMcpEmptyState(),
                ],
                DisclosureReveal(
                  open: _registryOpen,
                  childBuilder: (_) =>
                      const EdgeInsetsDirectional.only(top: 12).pad(
                        BistreSettingAnchor(
                          anchorKey: 'agent.mcp.registry',
                          borderRadius: BistreRadius.control,
                          child: McpRegistryBrowser(controller: ctrl),
                        ),
                      ),
                ),
              ]);
            },
          ),
        ),
      ),
    ];
  }

  Widget _buildMcpEmptyState() =>
      BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
        Center(
          heightFactor: 1,
          child: Column(
            key: const Key('mcp_servers_empty_state'),
            mainAxisSize: MainAxisSize.min,
            children: [
              bistrePanel(
                _t.bgSurface,
                radius: BistreRadius.full,
                border: _t.borderHairline,
                padding: const EdgeInsetsDirectional.all(10),
                child: const BistreIcon.accent(BistreUiIcon.mcpPlug, size: 18),
              ),
              const SizedBox(height: BistreSpacing.s12),
              InkText.label(
                _l.t(L10nKey.settingsAgentMcpEmptyTitle),
                color: _t.inkPrimary,
              ),
              const SizedBox(height: BistreSpacing.s4),
              InkText.caption(
                _l.t(L10nKey.settingsAgentMcpEmptyHint),
                color: _t.inkMuted,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
}
