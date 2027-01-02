import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../../platform/target_platform.dart' show kTargetIsLinux;
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';
import '../shared/settings_search.dart' show SettingsDisclosureIds;
import '../shell/android_setup_modals.dart';
import 'agent_workspace_sections.dart';
import 'android_termux_bridge_card.dart';
import 'mcp_add_dialog.dart';
import 'mcp_directory_workspace.dart';
import 'memory_skills_settings_view.dart';
import 'shell_prefix_allowlist_card.dart';
import 'web_search_settings_card.dart';
import 'workspace_hooks_card.dart';

enum _AgentPage { workspace, mcp, background, memory, schedules, skills }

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
  final FocusNode _mcpAddBtnFocus = FocusNode();
  bool _registryOpen = false, _discoveringIdBusy = false;
  final _mcpOutcomes = <String, McpDiscoveryOutcome>{};
  final _mcpCheckedAtMs = <String, int>{};
  bool Function()? _mcpBackHandler;

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.agent;
  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _syncTarget();
    setState(() {});
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  @override
  bool Function()? get registeredBackHandler =>
      () => _mcpBackHandler?.call() ?? false;

  static const _kBackgroundAnc = <String>[
    'agent.keep_awake',
    'agent.windows_battery',
    'agent.daemon_keep_alive',
    'agent.unattended_policy',
    'agent.android_keep_ready',
    'agent.android_battery',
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
      if (_kBackgroundAnc.any((p) => anc == p || anc.startsWith('$p.'))) {
        return _AgentPage.background;
      }
      if (anc.startsWith('agent.')) return _AgentPage.workspace;
    }
    return switch (sec) {
      'workspace' || 'agent' || 'tools' => _AgentPage.workspace,
      'mcp' => _AgentPage.mcp,
      'sleep' || 'background' || 'runtime' || 'device' => _AgentPage.background,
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        widget.controller.threadWorkspaceController.refreshWorkspaceHooks(),
      );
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
    _mcpAddBtnFocus.dispose();
    super.dispose();
  }

  void _openTermuxSetup({bool reinstall = false}) {
    if (!BistrePowerGuardHost.isAndroid) return;
    unawaited(
      showAndroidTermuxSetupModal(
        context,
        controller: widget.controller,
        showReinstallHint: reinstall,
      ),
    );
  }

  Future<void> _requestTermuxGrant() async {
    final res = await widget.controller.hostHandoffController
        .requestAndroidTermuxPermission();
    if (mounted && !res.granted) {
      _openTermuxSetup(reinstall: res.status == 'settings_or_reinstall');
    }
  }

  Future<void> _toggleTermuxBridge(bool enabled) async {
    final c = widget.controller;
    await c.settingsController.setTermuxBridgeEnabled(enabled);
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

  Future<void> _openAddMcpDialog() async {
    await showAddMcpServerDialog(context, controller: widget.controller);
    if (mounted) restoreFocusNextFrame(_mcpAddBtnFocus);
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
      _mcpCheckedAtMs[server.id] = DateTime.now().millisecondsSinceEpoch;
    });
  }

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
    final l10n = BistreLocalizations.of(context);
    return buildHubPageView(
      context,
      items: _kHubItems,
      bottom: 32,
      buildPage: (page) => switch (page) {
        _AgentPage.workspace => _buildWorkspaceTab(l10n),
        _AgentPage.mcp => _buildMcpTab(),
        _AgentPage.background => _buildBackgroundTab(context, l10n),
        _AgentPage.memory => _embeddedLibrary(AgentLibrarySection.memory),
        _AgentPage.schedules => _embeddedLibrary(AgentLibrarySection.schedules),
        _AgentPage.skills => _embeddedLibrary(AgentLibrarySection.skills),
      },
    );
  }

  List<Widget> _embeddedLibrary(AgentLibrarySection section) => <Widget>[
    MemorySkillsSettingsView(
      controller: widget.controller,
      embedded: true,
      section: section,
    ),
  ];

  List<Widget> _buildBackgroundTab(
    BuildContext context,
    BistreLocalizationController l10n,
  ) {
    final ctrl = widget.controller, tr = l10n.t;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    final hideComputerUse =
        kTargetIsLinux &&
        (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty;
    Widget phoneUseRow() => settingsToggleRow(
      key: const ValueKey('agent_phone_use_row'),
      anchorKey: isAndroid ? 'agent.phone_use' : 'agent.computer_use',
      label: tr(
        isAndroid
            ? L10nKey.settingsAgentPhoneUse
            : L10nKey.settingsAgentComputerUse,
      ),
      description: tr(
        isAndroid
            ? L10nKey.settingsAgentPhoneUseHint
            : L10nKey.settingsAgentComputerUseHint,
      ),
      value: ctrl.uiPrefs.computerUseEnabled,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (v) => unawaited(_togglePhoneUse(v)),
      bottom: !isAndroid
          ? null
          : (ctrl.hostHandoffController.androidAccessibilityStatus.enabled
                    ? BistreStatusNote(
                        label: tr(L10nKey.settingsAgentPhoneUseEnabled),
                      )
                    : EngravedButton(
                        label: tr(L10nKey.settingsAgentPhoneUseSetup),
                        compact: true,
                        onPressed: () => unawaited(
                          showAndroidPhoneUseSetupModal(
                            context,
                            controller: ctrl,
                          ),
                        ),
                      ))
                .align(AlignmentDirectional.centerStart),
    );
    return <Widget>[
      SchemaSettingsSheet(
        controller: ctrl,
        sectionIds: const ['agent.sleep'],
        excludeRowIds: <String>{
          if (!ctrl.session.powerStatus.daemonConnected)
            'daemon_keep_alive_when_active',
          if (isAndroid) 'android_keep_ready',
        },
        sectionExtraChildren: {
          if (isAndroid)
            'agent.sleep': buildAndroidPowerSettingsRows(ctrl, l10n),
        },
      ),
      SchemaSettingsSheet(
        controller: ctrl,
        sectionIds: const ['agent.device'],
        excludeRowIds: isAndroid
            ? const {'termux_bridge_enabled'}
            : const <String>{},
        customRowBuilders: {
          if (!hideComputerUse) 'computer_use_enabled': (_) => phoneUseRow(),
        },
        sectionExtraChildren: {
          if (isAndroid) 'agent.device': [phoneUseRow()],
        },
      ),
      if (isAndroid)
        AndroidTermuxBridgeCard(
          controller: ctrl,
          onToggle: (v) => unawaited(_toggleTermuxBridge(v)),
          onRequestGrant: () => unawaited(_requestTermuxGrant()),
        ),
    ];
  }

  List<Widget> _buildWorkspaceTab(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    return <Widget>[
      bistreColumn([
        BistreSettingsSection(
          children: [
            SchemaSettingsSheet(
              controller: ctrl,
              sectionIds: const ['agent.workspace'],
              wrapInSection: false,
            ),
          ],
        ),
        AgentWorkspaceFoldersSection(controller: ctrl),
        ShellPrefixAllowlistCard(controller: ctrl),
        if (ctrl.threadWorkspaceController.workspaceHooks case final hooks?)
          buildWorkspaceHooksCard(
            l10n,
            hooks: hooks,
            onAllow: () => unawaited(
              ctrl.threadWorkspaceController.approveWorkspaceHooks(),
            ),
          ),
        WebSearchSettingsCard(controller: ctrl),
      ], spacing: 20),
      AgentToolPermissionsSection(controller: ctrl),
    ];
  }

  List<Widget> _buildMcpTab() => <Widget>[
    McpDirectoryWorkspace(
      controller: widget.controller,
      outcomes: _mcpOutcomes,
      checkedAtMs: _mcpCheckedAtMs,
      discoveringBusy: _discoveringIdBusy,
      registryOpen: _registryOpen,
      addBtnFocus: _mcpAddBtnFocus,
      onOpenAdd: () => unawaited(_openAddMcpDialog()),
      onToggleRegistry: () => setState(() => _registryOpen = !_registryOpen),
      onDiscoverServer: (srv) => unawaited(_discoverServer(srv)),
      onRegisterBackHandler: (h) => _mcpBackHandler = h,
    ),
  ];
}
