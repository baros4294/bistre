import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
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
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import '../shell/settings_search_registry.dart' show SettingsDisclosureIds;
import '../shell/settings_sub_tab_bar.dart';
import 'android_termux_bridge_card.dart';
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';
import 'memory_skills_settings_view.dart';
import 'web_search_settings_card.dart';
import 'workspace_hooks_card.dart';

/// Dedicated Agent, Workspace Tools, MCP Server Manager, and Android Termux Bridge settings tab.
class AgentToolsSettingsView extends StatefulWidget {
  const AgentToolsSettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AgentToolsSettingsView> createState() => _AgentToolsSettingsViewState();
}

class _AgentToolsSettingsViewState extends State<AgentToolsSettingsView>
    with SettingsSubTabMixin<AgentToolsSettingsView, AgentSubTab> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _mcpNameCtrl = TextEditingController();
  final FocusNode _mcpNameFocus = FocusNode();
  final TextEditingController _mcpUrlCtrl = TextEditingController();
  final FocusNode _mcpUrlFocus = FocusNode();

  String _mcpTransport = 'http';
  bool _registryOpen = false;
  bool _discoveringIdBusy = false;
  L10nKey? _mcpError;
  final Map<String, EngineMcpDiscoveryReport> _mcpReports = {};

  @override
  FolioController get subTabController => widget.controller;
  @override
  ScrollController get subTabScroll => _scrollCtrl;
  @override
  AgentSubTab get initialSubTab => AgentSubTab.workspace;
  @override
  AgentSubTab? resolveSubTab({String? sectionKey, String? anchorKey}) =>
      resolveAgentSubTab(sectionKey: sectionKey, anchorKey: anchorKey);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _syncTarget(fromInit: true);
    // After the first frame: a refresh can notify the controller, which must never happen
    // while this view is still being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(widget.controller.refreshWorkspaceHooks());
      if (BistrePowerGuardHost.isAndroid) {
        unawaited(widget.controller.refreshAndroidHostStates());
      }
    });
  }

  @override
  void didUpdateWidget(covariant AgentToolsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    _syncTarget();
  }

  void _onControllerChanged() {
    if (mounted) _syncTarget();
  }

  void _syncTarget({bool fromInit = false}) {
    syncSubTabTarget(fromInit: fromInit);
    if (!_registryOpen &&
        widget.controller.prefs.pendingSettingsDisclosureId ==
            SettingsDisclosureIds.mcpRegistry) {
      if (fromInit) {
        _registryOpen = true;
      } else {
        setState(() => _registryOpen = true);
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    disposeNotifiers(<ChangeNotifier>[
      _scrollCtrl,
      _mcpNameCtrl,
      _mcpNameFocus,
      _mcpUrlCtrl,
      _mcpUrlFocus,
    ]);
    super.dispose();
  }

  Future<void> _requestTermuxGrant() async {
    final res = await widget.controller.requestAndroidTermuxPermission();
    if (!mounted || res.granted) return;
    unawaited(
      showAndroidTermuxSetupModal(
        context,
        controller: widget.controller,
        showReinstallHint: res.status == 'settings_or_reinstall',
      ),
    );
  }

  Future<void> _toggleTermuxBridge(bool enabled) async {
    await widget.controller.setTermuxBridgeEnabled(enabled);
    if (!enabled || !mounted) return;
    await widget.controller.refreshAndroidHostStates();
    if (!mounted) return;
    final status = widget.controller.androidTermuxStatus;
    if (status.installed &&
        status.permissionDeclared &&
        !status.permissionGranted) {
      await _requestTermuxGrant();
      return;
    }
    if (!status.installed || !status.permissionDeclared) {
      unawaited(
        showAndroidTermuxSetupModal(context, controller: widget.controller),
      );
    }
  }

  Future<void> _togglePhoneUse(bool enabled) async {
    await widget.controller.saveUiPrefs(
      widget.controller.uiPrefs.copyWith(computerUseEnabled: enabled),
      quiet: true,
    );
    if (!enabled || !BistrePowerGuardHost.isAndroid || !mounted) return;
    await widget.controller.refreshAndroidHostStates();
    if (!mounted) return;
    if (!widget.controller.androidAccessibilityStatus.enabled) {
      unawaited(
        showAndroidPhoneUseSetupModal(context, controller: widget.controller),
      );
    }
  }

  Future<void> _addMcpServer() async {
    final name = _mcpNameCtrl.text.trim();
    final endpoint = _mcpUrlCtrl.text.trim();
    if (name.isEmpty || endpoint.isEmpty) {
      setState(() => _mcpError = L10nKey.diagValidationInvalidInput);
      return;
    }
    List<String> tokens = const <String>[];
    if (_mcpTransport == 'http') {
      if (!isValidSettingsHttpUrl(endpoint)) {
        setState(() => _mcpError = L10nKey.settingsAgentInvalidUrl);
        return;
      }
    } else {
      final parsed = tokenizeCommandArgs(endpoint);
      if (parsed == null) {
        setState(() => _mcpError = L10nKey.settingsAgentMcpInvalidCmd);
        return;
      }
      tokens = parsed;
    }
    if (_mcpError != null) setState(() => _mcpError = null);
    final id = uniqueSettingsId(
      'mcp',
      widget.controller.mcpServers.map((s) => s.id),
    );
    final cfg = EngineMcpServerConfig(
      id: id,
      name: name,
      transport: _mcpTransport,
      command: tokens.isNotEmpty ? tokens.first : '',
      args: tokens.length > 1 ? tokens.sublist(1) : const <String>[],
      url: _mcpTransport == 'http' ? endpoint : '',
    );
    await widget.controller.addMcpServer(cfg);
    if (mounted) {
      _mcpNameCtrl.clear();
      _mcpUrlCtrl.clear();
    }
  }

  Future<void> _discoverServer(EngineMcpServerConfig server) async {
    setState(() => _discoveringIdBusy = true);
    final report = await widget.controller.discoverMcpServer(server);
    if (mounted) {
      setState(() {
        _discoveringIdBusy = false;
        if (report != null) {
          _mcpReports[server.id] = report;
        }
      });
    }
  }

  /// Cached width measurement for the per-tool permission section (`TextPainter` memoization).
  Object? _permMeasureKey;
  double _cachedSegWidth = 0;
  double _cachedWidestLabel = 0;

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

  static String _formatTermuxBadge(
    BistreLocalizationController l10n,
    AndroidTermuxStatus status,
  ) {
    if (!status.installed) return l10n.t(L10nKey.settingsAgentTermuxMissing);
    if (!status.permissionGranted) {
      return l10n.t(L10nKey.settingsAgentTermuxPermission);
    }
    return l10n.t(L10nKey.settingsAgentTermuxReady);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    final ctrl = widget.controller;
    final servers = ctrl.mcpServers;

    final body = ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: ListView(
        controller: _scrollCtrl,
        padding: settingsPagePadding(context, top: 22, bottom: 32),
        children: [
          SettingsSubTabBar<AgentSubTab>(
            keyPrefix: 'agent',
            options: kAgentSubTabs,
            selected: subTab,
            onSelected: selectSubTab,
            semanticsLabel: tr(L10nKey.settingsTabAgent),
          ),
          const SizedBox(height: BistreSpacing.s16),
          if (subTab == AgentSubTab.workspace) ...[
            // 0. Persistent Mode default
            BistreSettingsSection(
              title: tr(L10nKey.chatPersistentMode),
              children: [
                SettingsToggleRow(
                  anchorKey: 'agent.persistent_mode',
                  label: tr(L10nKey.settingsAgentPersistentMode),
                  description: tr(L10nKey.settingsAgentPersistentModeHint),
                  value: ctrl.settings.persistentMode,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onChanged: (v) => unawaited(ctrl.setDefaultPersistentMode(v)),
                ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s16),
            // 1. Workspace Folders (native OS folder picker + Git branch indicator)
            BistreSettingsSection(
              anchorKey: 'agent.workspace_dir',
              title: tr(L10nKey.settingsAgentWorkspaceDir),
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (ctrl.activeGitBranch.isNotEmpty) ...[
                        WaxSealBadge(label: ctrl.activeGitBranch),
                        const SizedBox(height: 8),
                      ],
                      if (ctrl.workspaceFolders.isEmpty)
                        InkText(
                          tr(L10nKey.settingsAgentNoFolders),
                          role: InkTextRole.bodyCompact,
                          color: theme.inkMuted,
                        )
                      else
                        for (final folder in ctrl.workspaceFolders) ...[
                          Row(
                            children: [
                              BistreIcon(
                                BistreUiIcon.folder,
                                size: 13,
                                color: theme.accentBrass,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OwnDirection(
                                  text: folder,
                                  child: InkText(
                                    folder,
                                    role: InkTextRole.codeBlock,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                              BistreIconButton(
                                icon: BistreUiIcon.close,
                                size: 12,
                                dimension: 28,
                                semanticsLabel: tr(
                                  L10nKey.settingsAgentRemoveFolder,
                                ),
                                onPressed: () => unawaited(
                                  ctrl.removeWorkspaceFolder(folder),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                        ],
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          EngravedButton(
                            label: ctrl.workspaceFolders.isEmpty
                                ? tr(L10nKey.settingsAgentChooseFolder)
                                : tr(L10nKey.settingsAgentAddFolder),
                            compact: true,
                            leading: BistreIcon(
                              BistreUiIcon.folder,
                              size: 13,
                              color: theme.inkSecondary,
                            ),
                            onPressed: () async {
                              final picked =
                                  await BistreDesktopHost.pickLocalFolder(
                                    title: tr(
                                      L10nKey.settingsAgentWorkspaceDir,
                                    ),
                                  );
                              if (picked != null && picked.isNotEmpty) {
                                await ctrl.addWorkspaceFolder(picked);
                              }
                            },
                          ),
                          if (ctrl.workspaceFolders.isNotEmpty)
                            EngravedButton(
                              label: tr(L10nKey.settingsProfileAvatarClear),
                              compact: true,
                              onPressed: () =>
                                  unawaited(ctrl.clearWorkspaceFolders()),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),

            // 1b. Per-tool permissions (Ask / Allow / Off). Keep controls beside the label:
            // use the 3-way segmented control when it fits beside the widest tool name, else
            // switch the whole section uniformly to a compact vertical dropdown beside the label.
            LayoutBuilder(
              builder: (context, constraints) {
                final textDirection = Directionality.of(context);
                final scaler = MediaQuery.textScalerOf(context);
                const permPairs = <(String, L10nKey)>[
                  ('ask', L10nKey.settingsAgentPermAsk),
                  ('allow', L10nKey.settingsAgentPermAllow),
                  ('off', L10nKey.settingsAgentPermOff),
                ];
                final measureKey = Object.hash(
                  ctrl.settings.locale,
                  textDirection,
                  scaler.scale(14),
                  theme.typography,
                );
                if (_permMeasureKey != measureKey) {
                  double measureText(String text, TextStyle style) =>
                      measureSingleLineWidth(
                        text,
                        style,
                        textDirection: textDirection,
                        textScaler: scaler,
                      );

                  final labelStyle = BistreTypography.bodyCompact(
                    theme.inkPrimary,
                    config: theme.typography,
                  );
                  final segStyle = BistreTypography.captionMeta(
                    theme.inkPrimary,
                    config: theme.typography,
                  );
                  // 3 segments (20 px horizontal padding each) + 6 px outer padding + 4 px gaps + 2 px border.
                  var segTotal = 72.0;
                  for (final (_, key) in permPairs) {
                    segTotal += measureText(tr(key), segStyle);
                  }
                  _cachedSegWidth = segTotal;
                  var widest = 0.0;
                  for (final (_, name) in _kPermissionTools) {
                    final w = measureText(tr(name), labelStyle);
                    if (w > widest) widest = w;
                  }
                  _cachedWidestLabel = widest;
                  _permMeasureKey = measureKey;
                }
                final rowInnerWidth =
                    constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
                final useCompactDropdown =
                    _cachedWidestLabel + 16 + _cachedSegWidth > rowInnerWidth;
                return BistreSettingsSection(
                  anchorKey: 'agent.permissions',
                  title: tr(L10nKey.settingsAgentPermissionsTitle),
                  children: [
                    for (final (tool, name) in _kPermissionTools)
                      BistreSettingRow(
                        key: ValueKey<String>('tool_perm_row_$tool'),
                        label: tr(name),
                        forceStacked: useCompactDropdown ? null : false,
                        trailing: useCompactDropdown
                            ? BistreDropdown<String>(
                                key: ValueKey<String>(
                                  'tool_perm_dropdown_$tool',
                                ),
                                semanticsLabel: tr(name),
                                selected: ctrl.toolPermissionFor(tool),
                                onSelected: (v) =>
                                    unawaited(ctrl.setToolPermission(tool, v)),
                                options: settingsDropdownOptions<String>(
                                  l10n,
                                  permPairs,
                                ),
                              )
                            : BistreSegmentedControl<String>(
                                selected: ctrl.toolPermissionFor(tool),
                                onSelected: (v) =>
                                    unawaited(ctrl.setToolPermission(tool, v)),
                                options: settingsSegmentedOptions<String>(
                                  l10n,
                                  permPairs,
                                ),
                              ),
                      ),
                  ],
                );
              },
            ),
            const SizedBox(height: 16),

            // 1c. Workspace hooks: shown for review, run only once allowed.
            if (ctrl.workspaceHooks case final hooks?) ...[
              WorkspaceHooksCard(
                hooks: hooks,
                onAllow: () => unawaited(ctrl.approveWorkspaceHooks()),
              ),
              const SizedBox(height: 16),
            ],

            // 1d. Web Search (Off | Free | SearXNG | Custom URL)
            WebSearchSettingsCard(controller: ctrl),
          ],
          if (subTab == AgentSubTab.mcp) ...[
            // 2. MCP Server Manager (2026-07-28 + 2025-11-25 fallback)
            BistreSettingAnchor(
              anchorKey: 'agent.mcp',
              borderRadius: BistreRadius.surface,
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.all(18),
                boxShadow: theme.cardShadow,
                child: LayoutBuilder(
                  builder: (context, mcpBox) {
                    final narrowMcp =
                        mcpBox.maxWidth < BistreBreakpoints.compactPane;
                    final secondaryActions = <Widget>[
                      EngravedButton(
                        label: tr(L10nKey.settingsAgentMcpRegistryOpen),
                        compact: true,
                        expanded: _registryOpen,
                        trailing: BistreIcon(
                          _registryOpen
                              ? BistreUiIcon.chevronUp
                              : BistreUiIcon.chevronDown,
                          size: 11,
                          color: _registryOpen
                              ? theme.accentBrass
                              : theme.inkSecondary,
                        ),
                        onPressed: () =>
                            setState(() => _registryOpen = !_registryOpen),
                      ),
                      EngravedButton(
                        label: tr(L10nKey.settingsAgentImportMcpJson),
                        compact: true,
                        onPressed: () => unawaited(
                          showMcpImportDialog(context, controller: ctrl),
                        ),
                      ),
                    ];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            BistreIcon(
                              BistreUiIcon.server,
                              size: 16,
                              color: theme.accentBrass,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: InkText(
                                tr(L10nKey.settingsAgentMcpTitle),
                                role: InkTextRole.titleMedium,
                              ),
                            ),
                            if (!narrowMcp) ...[
                              const SizedBox(width: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: secondaryActions,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (servers.isNotEmpty) ...[
                          for (final srv in servers) ...[
                            McpServerRow(
                              controller: ctrl,
                              server: srv,
                              report: _mcpReports[srv.id],
                              onDiscover: _discoveringIdBusy
                                  ? null
                                  : () => unawaited(_discoverServer(srv)),
                            ),
                            const SizedBox(height: 8),
                          ],
                          const SizedBox(height: 6),
                        ],
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: BistreSegmentedControl<String>(
                            selected: _mcpTransport,
                            onSelected: (v) => setState(() {
                              _mcpTransport = v;
                              _mcpError = null;
                            }),
                            options: settingsSegmentedOptions<String>(
                              l10n,
                              const <(String, L10nKey)>[
                                ('http', L10nKey.settingsAgentTransportHttp),
                                ('stdio', L10nKey.settingsAgentTransportStdio),
                              ],
                            ),
                          ),
                        ),
                        if (narrowMcp) ...[
                          const SizedBox(height: 8),
                          BistreActionBar(secondary: secondaryActions),
                        ],
                        const SizedBox(height: 12),
                        ...() {
                          final isHttp = _mcpTransport == 'http';
                          void clearErr(String _) {
                            if (_mcpError != null)
                              setState(() => _mcpError = null);
                          }

                          final nameField = SettingsLabeledInput(
                            label: tr(L10nKey.settingsAgentMcpNameLabel),
                            controller: _mcpNameCtrl,
                            focusNode: _mcpNameFocus,
                            placeholder: tr(
                              L10nKey.settingsAgentMcpServerPlaceholder,
                            ),
                            onChanged: clearErr,
                            onSubmitted: () => unawaited(_addMcpServer()),
                          );
                          final targetField = SettingsLabeledInput(
                            label: tr(
                              isHttp
                                  ? L10nKey.settingsAgentMcpUrlLabel
                                  : L10nKey.settingsAgentMcpCmdLabel,
                            ),
                            controller: _mcpUrlCtrl,
                            focusNode: _mcpUrlFocus,
                            placeholder: tr(
                              isHttp
                                  ? L10nKey.placeholderServerUrl
                                  : L10nKey.placeholderMcpCommand,
                            ),
                            onChanged: clearErr,
                            onSubmitted: () => unawaited(_addMcpServer()),
                          );
                          return narrowMcp
                              ? [
                                  nameField,
                                  const SizedBox(height: 8),
                                  targetField,
                                ]
                              : [
                                  Row(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Expanded(flex: 2, child: nameField),
                                      const SizedBox(width: 8),
                                      Expanded(flex: 3, child: targetField),
                                    ],
                                  ),
                                ];
                        }(),
                        // Under the fields, so a long label at large text never squeezes them.
                        if (_mcpError case final err?)
                          SettingsInlineError(message: tr(err)),
                        const SizedBox(height: 10),
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: EngravedButton(
                            label: tr(L10nKey.settingsAgentMcpAdd),
                            primary: true,
                            compact: true,
                            onPressed: () => unawaited(_addMcpServer()),
                          ),
                        ),
                        DisclosureReveal(
                          open: _registryOpen,
                          child: _registryOpen
                              ? Padding(
                                  padding: const EdgeInsetsDirectional.only(
                                    top: BistreSpacing.s12,
                                  ),
                                  child: BistreSettingAnchor(
                                    anchorKey: 'agent.mcp.registry',
                                    borderRadius: BistreRadius.control,
                                    child: McpRegistryBrowser(controller: ctrl),
                                  ),
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 16),

            // 4. Background & Sleep Survival + Unattended Approval Policy
            BistreSettingsSection(
              title: tr(L10nKey.settingsSleepSectionTitle),
              subtitle: tr(L10nKey.settingsSleepSectionSubtitle),
              children: [
                for (final (anchorKey, labelKey, descKey, val, patch) in [
                  (
                    'agent.keep_awake',
                    L10nKey.settingsSleepKeepAwake,
                    null,
                    ctrl.settings.keepAwakeWhileRunning,
                    (bool v) =>
                        ctrl.settings.copyWith(keepAwakeWhileRunning: v),
                  ),
                  if (ctrl.powerStatus.daemonConnected)
                    (
                      null,
                      L10nKey.settingsSleepDaemonActive,
                      L10nKey.settingsSleepDaemonActiveDesc,
                      ctrl.settings.daemonKeepAliveWhenActive,
                      (bool v) =>
                          ctrl.settings.copyWith(daemonKeepAliveWhenActive: v),
                    ),
                  if (Platform.isWindows)
                    (
                      'agent.windows_battery',
                      L10nKey.settingsSleepWindowsBattery,
                      L10nKey.settingsSleepWindowsBatteryDesc,
                      ctrl.settings.windowsKeepAwakeOnBattery,
                      (bool v) =>
                          ctrl.settings.copyWith(windowsKeepAwakeOnBattery: v),
                    ),
                ])
                  SettingsToggleRow(
                    anchorKey: anchorKey,
                    label: tr(labelKey),
                    description: descKey == null ? null : tr(descKey),
                    value: val,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) => unawaited(ctrl.updateSettings(patch(v))),
                  ),
                SettingsDropdownRow<String>(
                  anchorKey: 'agent.unattended_policy',
                  dropdownKey: const ValueKey<String>(
                    'agent_unattended_policy_dropdown',
                  ),
                  label: tr(L10nKey.settingsSleepUnattendedPolicy),
                  selected: ctrl.settings.unattendedPolicy,
                  onSelected: (v) => unawaited(
                    ctrl.updateSettings(
                      ctrl.settings.copyWith(unattendedPolicy: v),
                    ),
                  ),
                  options: settingsDropdownOptions<String>(
                    l10n,
                    const <(String, L10nKey)>[
                      ('pause_and_notify', L10nKey.settingsSleepPolicyPause),
                      (
                        'deny_tier2_and_continue',
                        L10nKey.settingsSleepPolicyDeny,
                      ),
                      (
                        'sandbox_worktree_auto',
                        L10nKey.settingsSleepPolicySandbox,
                      ),
                    ],
                  ),
                ),
                if (!(Platform.isLinux &&
                    (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty))
                  SettingsToggleRow(
                    key: const ValueKey<String>('agent_phone_use_row'),
                    anchorKey: isAndroid
                        ? 'agent.phone_use'
                        : 'agent.computer_use',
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
                    bottom: isAndroid
                        ? Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: ctrl.androidAccessibilityStatus.enabled
                                ? BistreStatusNote(
                                    label: tr(
                                      L10nKey.settingsAgentPhoneUseEnabled,
                                    ),
                                  )
                                : EngravedButton(
                                    label: tr(
                                      L10nKey.settingsAgentPhoneUseSetup,
                                    ),
                                    compact: true,
                                    onPressed: () => unawaited(
                                      showAndroidPhoneUseSetupModal(
                                        context,
                                        controller: ctrl,
                                      ),
                                    ),
                                  ),
                          )
                        : null,
                  ),
                if (isAndroid) ...[
                  SettingsToggleRow(
                    anchorKey: 'agent.android_keep_ready',
                    label: tr(L10nKey.settingsSleepAndroidKeepReady),
                    description: tr(L10nKey.settingsSleepAndroidKeepReadyDesc),
                    value: ctrl.androidKeepReadyInBackground,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) =>
                        unawaited(ctrl.setAndroidKeepReadyInBackground(v)),
                  ),
                  BistreSettingRow(
                    anchorKey: 'agent.android_battery',
                    label: tr(L10nKey.settingsSleepAndroidBattery),
                    trailing: ctrl.powerStatus.androidBatteryUnrestricted
                        ? BistreStatusNote(
                            label: tr(L10nKey.settingsSleepAndroidBatteryOk),
                          )
                        : EngravedButton(
                            label: tr(L10nKey.settingsSleepAndroidBatteryAllow),
                            compact: true,
                            onPressed: () => unawaited(
                              ctrl.requestAndroidBatteryUnrestricted(),
                            ),
                          ),
                  ),
                  for (final (show, labelKey, btnKey, onTap) in [
                    (
                      !ctrl.androidPowerState.notificationsEnabled,
                      L10nKey.settingsSleepAndroidNotifications,
                      L10nKey.settingsSleepAndroidNotificationsAllow,
                      () => unawaited(
                        ctrl.requestAndroidNotificationPermission(),
                      ),
                    ),
                    (
                      ctrl.androidPowerState.backgroundRestricted ||
                          ctrl.androidPowerState.isStandbyRestricted,
                      L10nKey.settingsSleepAndroidBgRestricted,
                      L10nKey.settingsSleepAndroidOpenAppInfo,
                      () => unawaited(
                        BistrePowerGuardHost.openAndroidAppSettings(),
                      ),
                    ),
                  ])
                    if (show)
                      BistreSettingRow(
                        label: tr(labelKey),
                        trailing: EngravedButton(
                          label: tr(btnKey),
                          compact: true,
                          onPressed: onTap,
                        ),
                      ),
                ],
              ],
            ),
            // 5. Optional Android Termux Bridge (hidden on Windows/Linux desktops)
            if (isAndroid) ...[
              const SizedBox(height: 16),
              AndroidTermuxBridgeCard(
                controller: ctrl,
                statusLabel: _formatTermuxBadge(l10n, ctrl.androidTermuxStatus),
                onToggle: (v) => unawaited(_toggleTermuxBridge(v)),
                onRequestGrant: () => unawaited(_requestTermuxGrant()),
              ),
            ],
          ],
          if (subTab == AgentSubTab.memory)
            MemorySkillsSettingsView(controller: ctrl, embedded: true),
        ],
      ),
    );
    return SettingsScrollAnchorHost(controller: _scrollCtrl, child: body);
  }
}
