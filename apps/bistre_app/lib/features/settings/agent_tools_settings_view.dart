import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/bistre_controls.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/disclosure_reveal.dart';
import '../../design/ink_primitives.dart';
import '../../design/label_control_layout.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../../platform/power_guard_host.dart';
import '../chat/content_direction.dart';
import '../shell/folio_controller.dart';
import 'android_setup_modals.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';
import 'web_search_settings_card.dart';
import 'workspace_hooks_card.dart';

/// Dedicated Agent, Workspace Tools, MCP Server Manager, and Android Termux Bridge settings tab.
class AgentToolsSettingsView extends StatefulWidget {
  const AgentToolsSettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AgentToolsSettingsView> createState() => _AgentToolsSettingsViewState();
}

class _AgentToolsSettingsViewState extends State<AgentToolsSettingsView> {
  final TextEditingController _mcpNameCtrl = TextEditingController();
  final FocusNode _mcpNameFocus = FocusNode();
  final TextEditingController _mcpUrlCtrl = TextEditingController();
  final FocusNode _mcpUrlFocus = FocusNode();

  String _mcpTransport = 'http';
  bool _registryOpen = false;
  bool _discoveringIdBusy = false;
  final Map<String, EngineMcpDiscoveryReport> _mcpReports =
      <String, EngineMcpDiscoveryReport>{};

  @override
  void initState() {
    super.initState();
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
  void dispose() {
    _mcpNameCtrl.dispose();
    _mcpNameFocus.dispose();
    _mcpUrlCtrl.dispose();
    _mcpUrlFocus.dispose();
    super.dispose();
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
      final res = await widget.controller.requestAndroidTermuxPermission();
      if (!mounted) return;
      if (!res.granted) {
        unawaited(
          showAndroidTermuxSetupModal(
            context,
            controller: widget.controller,
            showReinstallHint: res.status == 'settings_or_reinstall',
          ),
        );
      }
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
    if (name.isEmpty || endpoint.isEmpty) return;
    final id = 'mcp_${DateTime.now().millisecondsSinceEpoch}';
    final tokens = _mcpTransport == 'stdio'
        ? endpoint.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList()
        : const <String>[];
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
    ('todo_write', L10nKey.settingsAgentToolTodoWrite),
    ('calc_eval', L10nKey.settingsAgentToolCalcEval),
    ('dice_roll', L10nKey.settingsAgentToolDiceRoll),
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
    final ctrl = widget.controller;
    final servers = ctrl.mcpServers;

    return SmoothScrollable(
      builder: (_, scroll) => SingleChildScrollView(
        controller: scroll,
        padding: settingsPagePadding(context, top: 22, bottom: 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. Workspace Folders (native OS folder picker + Git branch indicator)
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsAgentWorkspaceDir),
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
                          l10n.t(L10nKey.settingsAgentNoFolders),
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
                                dimension: 26,
                                semanticsLabel: l10n.t(L10nKey.threadDelete),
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
                                ? l10n.t(L10nKey.settingsAgentChooseFolder)
                                : l10n.t(L10nKey.settingsAgentAddFolder),
                            compact: true,
                            leading: BistreIcon(
                              BistreUiIcon.folder,
                              size: 13,
                              color: theme.inkSecondary,
                            ),
                            onPressed: () async {
                              final picked =
                                  await BistreDesktopHost.pickLocalFolder(
                                    title: l10n.t(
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
                              label: l10n.t(L10nKey.settingsProfileAvatarClear),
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

            // 1b. Per-tool permissions (Ask / Allow / Off). Decide inline vs stacked once
            // for the whole section from real measured widths so controls never zig-zag.
            LayoutBuilder(
              builder: (context, constraints) {
                final textDirection = Directionality.of(context);
                final scaler = MediaQuery.textScalerOf(context);
                double measureText(String text, TextStyle style) {
                  final tp = TextPainter(
                    text: TextSpan(text: text, style: style),
                    textDirection: textDirection,
                    textScaler: scaler,
                    maxLines: 1,
                  )..layout();
                  return tp.width;
                }

                final labelStyle = BistreTypography.bodyCompact(
                  theme.inkPrimary,
                  config: theme.typography,
                );
                final segStyle = BistreTypography.captionMeta(
                  theme.inkPrimary,
                  config: theme.typography,
                );
                final askLabel = l10n.t(L10nKey.settingsAgentPermAsk);
                final allowLabel = l10n.t(L10nKey.settingsAgentPermAllow);
                final offLabel = l10n.t(L10nKey.settingsAgentPermOff);
                // 3 segments (22 px horizontal padding each) + 6 px outer padding + 4 px gaps + 2 px border.
                final segWidth =
                    measureText(askLabel, segStyle) +
                    measureText(allowLabel, segStyle) +
                    measureText(offLabel, segStyle) +
                    78;
                var widestLabel = 0.0;
                for (final (_, name) in _kPermissionTools) {
                  final w = measureText(l10n.t(name), labelStyle);
                  if (w > widestLabel) widestLabel = w;
                }
                final rowInnerWidth =
                    constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
                final stackAll = widestLabel + 16 + segWidth > rowInnerWidth;
                return BistreSettingsSection(
                  title: l10n.t(L10nKey.settingsAgentPermissionsTitle),
                  children: [
                    for (final (tool, name) in _kPermissionTools)
                      BistreSettingRow(
                        key: ValueKey<String>('tool_perm_row_$tool'),
                        label: l10n.t(name),
                        forceStacked: stackAll,
                        trailing: BistreSegmentedControl<String>(
                          selected: ctrl.toolPermissionFor(tool),
                          onSelected: (v) =>
                              unawaited(ctrl.setToolPermission(tool, v)),
                          options: <BistreSegmentedOption<String>>[
                            BistreSegmentedOption<String>(
                              value: 'ask',
                              label: askLabel,
                            ),
                            BistreSegmentedOption<String>(
                              value: 'allow',
                              label: allowLabel,
                            ),
                            BistreSegmentedOption<String>(
                              value: 'off',
                              label: offLabel,
                            ),
                          ],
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

            // 2. MCP Server Manager (2026-07-28 + 2025-11-25 fallback)
            FolioSurface(
              tone: FolioTone.elevated,
              padding: const EdgeInsetsDirectional.all(18),
              boxShadow: theme.cardShadow,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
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
                          l10n.t(L10nKey.settingsAgentMcpTitle),
                          role: InkTextRole.titleMedium,
                        ),
                      ),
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
                  // Wraps below 720 dp so the import button never overflows a phone.
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          InkChip(
                            label: l10n.t(L10nKey.settingsAgentTransportHttp),
                            selected: _mcpTransport == 'http',
                            onSelected: () =>
                                setState(() => _mcpTransport = 'http'),
                          ),
                          InkChip(
                            label: l10n.t(L10nKey.settingsAgentTransportStdio),
                            selected: _mcpTransport == 'stdio',
                            onSelected: () =>
                                setState(() => _mcpTransport = 'stdio'),
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          // Lit while the registry search is open.
                          InkChip(
                            label: l10n.t(L10nKey.settingsAgentMcpRegistryOpen),
                            selected: _registryOpen,
                            onSelected: () =>
                                setState(() => _registryOpen = !_registryOpen),
                          ),
                          EngravedButton(
                            label: l10n.t(L10nKey.settingsAgentImportMcpJson),
                            compact: true,
                            onPressed: () async {
                              final picked =
                                  await BistreDesktopHost.pickLocalFile(
                                    title: l10n.t(
                                      L10nKey.settingsAgentImportMcpJson,
                                    ),
                                    filterLabel: l10n.t(L10nKey.fileFilterJson),
                                    filterSpec: '*.json',
                                  );
                              if (picked != null && picked.isNotEmpty) {
                                await ctrl.importMcpJsonFile(picked);
                              }
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final nameField = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            l10n.t(L10nKey.settingsAgentMcpNameLabel),
                            role: InkTextRole.captionMeta,
                            color: theme.inkMuted,
                          ),
                          const SizedBox(height: 4),
                          QuillInput(
                            controller: _mcpNameCtrl,
                            focusNode: _mcpNameFocus,
                            placeholder: l10n.t(
                              L10nKey.settingsAgentMcpServerPlaceholder,
                            ),
                            maxLines: 1,
                            onSubmitted: () => unawaited(_addMcpServer()),
                          ),
                        ],
                      );
                      final targetField = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            _mcpTransport == 'http'
                                ? l10n.t(L10nKey.settingsAgentMcpUrlLabel)
                                : l10n.t(L10nKey.settingsAgentMcpCmdLabel),
                            role: InkTextRole.captionMeta,
                            color: theme.inkMuted,
                          ),
                          const SizedBox(height: 4),
                          QuillInput(
                            controller: _mcpUrlCtrl,
                            focusNode: _mcpUrlFocus,
                            placeholder: _mcpTransport == 'http'
                                ? l10n.t(L10nKey.placeholderServerUrl)
                                : l10n.t(L10nKey.placeholderMcpCommand),
                            maxLines: 1,
                            onSubmitted: () => unawaited(_addMcpServer()),
                          ),
                        ],
                      );
                      if (constraints.maxWidth < 460) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            nameField,
                            const SizedBox(height: 8),
                            targetField,
                          ],
                        );
                      }
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Expanded(flex: 2, child: nameField),
                          const SizedBox(width: 8),
                          Expanded(flex: 3, child: targetField),
                        ],
                      );
                    },
                  ),
                  // Under the fields, so a long label at large text never squeezes them.
                  const SizedBox(height: 8),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentMcpAdd),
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
                            child: McpRegistryBrowser(controller: ctrl),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // 2b. Workspace Skills (`SKILL.md` discovery)
            FolioSurface(
              tone: FolioTone.elevated,
              padding: const EdgeInsetsDirectional.all(18),
              boxShadow: theme.cardShadow,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // The button drops below the title when both do not fit.
                  LabelControlLayout(
                    label: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        BistreIcon(
                          BistreUiIcon.bookOpen,
                          size: 16,
                          color: theme.accentBrass,
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: InkText(
                            l10n.t(L10nKey.settingsAgentSkillsTitle),
                            role: InkTextRole.titleMedium,
                          ),
                        ),
                      ],
                    ),
                    control: EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentSkillsScan),
                      compact: true,
                      onPressed: ctrl.appWorkspaceRootPath.isEmpty
                          ? null
                          : () => unawaited(ctrl.refreshMemorySkillsAndCron()),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (ctrl.discoveredSkills.isEmpty)
                    InkText(
                      l10n.t(L10nKey.settingsAgentSkillsEmpty),
                      role: InkTextRole.bodyCompact,
                      color: theme.inkMuted,
                    )
                  else
                    for (final sk in ctrl.discoveredSkills) ...[
                      Padding(
                        padding: const EdgeInsetsDirectional.only(bottom: 6),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  InkText(
                                    sk.name,
                                    role: InkTextRole.labelStrong,
                                  ),
                                  if (sk.description.isNotEmpty)
                                    InkText(
                                      sk.description,
                                      role: InkTextRole.captionMeta,
                                      color: theme.inkMuted,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                ],
              ),
            ),
            const SizedBox(height: 16),

            // 3. Web Search (Off | Free (OSS) | SearXNG | Custom URL)
            WebSearchSettingsCard(controller: ctrl),
            const SizedBox(height: 16),

            // 4. Background & Sleep Survival + Unattended Approval Policy
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsSleepSectionTitle),
              subtitle: l10n.t(L10nKey.settingsSleepSectionSubtitle),
              children: [
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsSleepKeepAwake),
                  trailing: BistreSwitch(
                    value: ctrl.settings.keepAwakeWhileRunning,
                    semanticsLabel: l10n.t(L10nKey.settingsSleepKeepAwake),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) => unawaited(
                      ctrl.updateSettings(
                        ctrl.settings.copyWith(keepAwakeWhileRunning: v),
                      ),
                    ),
                  ),
                ),
                // Only the desktop background service can keep a reply going after the
                // window closes, so the switch shows while the app is using it.
                if (ctrl.powerStatus.daemonConnected)
                  BistreSettingRow(
                    label: l10n.t(L10nKey.settingsSleepDaemonActive),
                    description: l10n.t(L10nKey.settingsSleepDaemonActiveDesc),
                    trailing: BistreSwitch(
                      value: ctrl.settings.daemonKeepAliveWhenActive,
                      semanticsLabel: l10n.t(L10nKey.settingsSleepDaemonActive),
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          ctrl.settings.copyWith(daemonKeepAliveWhenActive: v),
                        ),
                      ),
                    ),
                  ),
                if (Platform.isWindows)
                  BistreSettingRow(
                    label: l10n.t(L10nKey.settingsSleepWindowsBattery),
                    description: l10n.t(
                      L10nKey.settingsSleepWindowsBatteryDesc,
                    ),
                    trailing: BistreSwitch(
                      value: ctrl.settings.windowsKeepAwakeOnBattery,
                      semanticsLabel: l10n.t(
                        L10nKey.settingsSleepWindowsBattery,
                      ),
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          ctrl.settings.copyWith(windowsKeepAwakeOnBattery: v),
                        ),
                      ),
                    ),
                  ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsSleepUnattendedPolicy),
                  trailing: BistreSegmentedControl<String>(
                    selected: ctrl.settings.unattendedPolicy,
                    onSelected: (v) => unawaited(
                      ctrl.updateSettings(
                        ctrl.settings.copyWith(unattendedPolicy: v),
                      ),
                    ),
                    options: <BistreSegmentedOption<String>>[
                      BistreSegmentedOption<String>(
                        value: 'pause_and_notify',
                        label: l10n.t(L10nKey.settingsSleepPolicyPause),
                      ),
                      BistreSegmentedOption<String>(
                        value: 'deny_tier2_and_continue',
                        label: l10n.t(L10nKey.settingsSleepPolicyDeny),
                      ),
                      BistreSegmentedOption<String>(
                        value: 'sandbox_worktree_auto',
                        label: l10n.t(L10nKey.settingsSleepPolicySandbox),
                      ),
                    ],
                  ),
                ),
                if (!(Platform.isLinux &&
                    (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty))
                  BistreSettingRow(
                    label: l10n.t(
                      BistrePowerGuardHost.isAndroid
                          ? L10nKey.settingsAgentPhoneUse
                          : L10nKey.settingsAgentComputerUse,
                    ),
                    description: l10n.t(
                      BistrePowerGuardHost.isAndroid
                          ? L10nKey.settingsAgentPhoneUseHint
                          : L10nKey.settingsAgentComputerUseHint,
                    ),
                    trailing: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (BistrePowerGuardHost.isAndroid)
                          ctrl.androidAccessibilityStatus.enabled
                              ? WaxSealBadge(
                                  label: l10n.t(
                                    L10nKey.settingsAgentPhoneUseEnabled,
                                  ),
                                )
                              : EngravedButton(
                                  label: l10n.t(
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
                        BistreSwitch(
                          value: ctrl.uiPrefs.computerUseEnabled,
                          semanticsLabel: l10n.t(
                            BistrePowerGuardHost.isAndroid
                                ? L10nKey.settingsAgentPhoneUse
                                : L10nKey.settingsAgentComputerUse,
                          ),
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          onChanged: (v) => unawaited(_togglePhoneUse(v)),
                        ),
                      ],
                    ),
                  ),
                if (BistrePowerGuardHost.isAndroid) ...[
                  BistreSettingRow(
                    label: l10n.t(L10nKey.settingsSleepAndroidKeepReady),
                    description: l10n.t(
                      L10nKey.settingsSleepAndroidKeepReadyDesc,
                    ),
                    trailing: BistreSwitch(
                      value: ctrl.androidKeepReadyInBackground,
                      semanticsLabel: l10n.t(
                        L10nKey.settingsSleepAndroidKeepReady,
                      ),
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (v) =>
                          unawaited(ctrl.setAndroidKeepReadyInBackground(v)),
                    ),
                  ),
                  BistreSettingRow(
                    label: l10n.t(L10nKey.settingsSleepAndroidBattery),
                    trailing: ctrl.powerStatus.androidBatteryUnrestricted
                        ? WaxSealBadge(
                            label: l10n.t(
                              L10nKey.settingsSleepAndroidBatteryOk,
                            ),
                          )
                        : EngravedButton(
                            label: l10n.t(
                              L10nKey.settingsSleepAndroidBatteryAllow,
                            ),
                            compact: true,
                            onPressed: () => unawaited(
                              ctrl.requestAndroidBatteryUnrestricted(),
                            ),
                          ),
                  ),
                  if (!ctrl.androidPowerState.notificationsEnabled)
                    BistreSettingRow(
                      label: l10n.t(L10nKey.settingsSleepAndroidNotifications),
                      trailing: EngravedButton(
                        label: l10n.t(
                          L10nKey.settingsSleepAndroidNotificationsAllow,
                        ),
                        compact: true,
                        onPressed: () => unawaited(
                          ctrl.requestAndroidNotificationPermission(),
                        ),
                      ),
                    ),
                  if (ctrl.androidPowerState.backgroundRestricted ||
                      ctrl.androidPowerState.isStandbyRestricted)
                    BistreSettingRow(
                      label: l10n.t(L10nKey.settingsSleepAndroidBgRestricted),
                      trailing: EngravedButton(
                        label: l10n.t(L10nKey.settingsSleepAndroidOpenAppInfo),
                        compact: true,
                        onPressed: () => unawaited(
                          BistrePowerGuardHost.openAndroidAppSettings(),
                        ),
                      ),
                    ),
                ],
              ],
            ),
            // 5. Optional Android Termux Bridge (hidden on Windows/Linux desktops)
            if (BistrePowerGuardHost.isAndroid) ...[
              const SizedBox(height: 16),
              FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.all(18),
                boxShadow: theme.cardShadow,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            BistreIcon(
                              BistreUiIcon.code,
                              size: 16,
                              color: theme.accentBrass,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: InkText(
                                l10n.t(L10nKey.settingsAgentTermuxTitle),
                                role: InkTextRole.titleMedium,
                              ),
                            ),
                          ],
                        ),
                        WaxSealBadge(
                          label: _formatTermuxBadge(
                            l10n,
                            ctrl.androidTermuxStatus,
                          ),
                          status:
                              ctrl.androidTermuxStatus.installed &&
                                  ctrl.androidTermuxStatus.permissionGranted
                              ? WaxSealStatus.ok
                              : WaxSealStatus.neutral,
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    InkText(
                      l10n.t(L10nKey.settingsAgentTermuxDesc),
                      role: InkTextRole.bodyCompact,
                      color: theme.inkSecondary,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        InkChip(
                          label: l10n.t(L10nKey.settingsAppearanceOn),
                          selected: ctrl.settings.termuxBridgeEnabled,
                          onSelected: () =>
                              unawaited(_toggleTermuxBridge(true)),
                        ),
                        InkChip(
                          label: l10n.t(L10nKey.settingsAppearanceOff),
                          selected: !ctrl.settings.termuxBridgeEnabled,
                          onSelected: () =>
                              unawaited(_toggleTermuxBridge(false)),
                        ),
                        if (ctrl.androidTermuxStatus.installed &&
                            ctrl.androidTermuxStatus.permissionDeclared &&
                            !ctrl.androidTermuxStatus.permissionGranted)
                          EngravedButton(
                            label: l10n.t(L10nKey.settingsAgentTermuxGrant),
                            primary: true,
                            compact: true,
                            onPressed: () async {
                              final res = await ctrl
                                  .requestAndroidTermuxPermission();
                              if (!context.mounted) return;
                              if (!res.granted) {
                                unawaited(
                                  showAndroidTermuxSetupModal(
                                    context,
                                    controller: ctrl,
                                    showReinstallHint:
                                        res.status == 'settings_or_reinstall',
                                  ),
                                );
                              }
                            },
                          ),
                        EngravedButton(
                          label: l10n.t(L10nKey.settingsAgentTermuxSetup),
                          compact: true,
                          onPressed: () => unawaited(
                            showAndroidTermuxSetupModal(
                              context,
                              controller: ctrl,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
