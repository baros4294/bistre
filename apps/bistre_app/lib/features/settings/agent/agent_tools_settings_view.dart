import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsRubricRow;
import '../shared/settings_rows.dart';
import '../shared/settings_search.dart' show SettingsDisclosureIds;
import '../shell/android_setup_modals.dart';
import 'agent_sleep_section.dart';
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
  late BistreThemeData _t;
  late BistreLocalizationController _l;
  final FocusNode _mcpAddBtnFocus = FocusNode();
  final TextEditingController _folderSearchCtrl = TextEditingController();
  final FocusNode _folderSearchFocus = FocusNode();

  bool _registryOpen = false, _discoveringIdBusy = false;
  String _folderQuery = '';
  FuzzySearchIndex<String>? _folderIndex;
  int _folderIndexSig = 0;

  final _mcpOutcomes = <String, McpDiscoveryOutcome>{};
  final _mcpCheckedAtMs = <String, int>{};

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
      if (_kSleepAnc.any((p) => anc == p || anc.startsWith('$p.')) ||
          _kDeviceAnc.any((p) => anc == p || anc.startsWith('$p.'))) {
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
    _mcpAddBtnFocus.dispose();
    _folderSearchCtrl.dispose();
    _folderSearchFocus.dispose();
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
        _AgentPage.background => () {
          final sleepSec = buildAgentSleepSection(
            context,
            ctrl: widget.controller,
            l10n: _l,
          );
          final deviceSecs = buildAgentDeviceSection(
            context,
            ctrl: widget.controller,
            l10n: _l,
            onTogglePhoneUse: (v) => unawaited(_togglePhoneUse(v)),
            onToggleTermux: (v) => unawaited(_toggleTermuxBridge(v)),
            onRequestTermuxGrant: () => unawaited(_requestTermuxGrant()),
          );
          if (deviceSecs.isEmpty) return <Widget>[sleepSec];
          return <Widget>[
            SettingsTwoColumnBand(
              start: sleepSec,
              end: bistreColumn(deviceSecs, spacing: 20),
            ),
          ];
        }(),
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

  List<String> _filterFolders(List<String> folders) {
    if (_folderQuery.trim().isEmpty) return folders;
    final sig = Object.hashAll(folders);
    if (_folderIndex == null || _folderIndexSig != sig) {
      _folderIndexSig = sig;
      _folderIndex = FuzzySearchIndex<String>(
        folders,
        fieldsOf: (f) => <String>[f],
      );
    }
    return _folderIndex!.search(_folderQuery);
  }

  Widget _buildWorkspaceFolderRow(String folder) {
    final ctrl = widget.controller;
    final active = ctrl.workspaceRootPath.trim() == folder.trim();
    final activeAccent = BistreAccentOption.readableInk(
      _t.accentBrass,
      <Color>[_t.bgCanvas],
      _t.inkPrimary,
      minRatio: _t.reducedEffects ? 7.0 : 4.5,
    );
    return SettingsRubricRow(
      rubricColor: active
          ? (_t.reducedEffects ? _t.borderControl : _t.accentBrass)
          : _t.accentBrass.withValues(alpha: 0),
      padding: BistreSpacing.steb(12, 8, BistreSpacing.s4, 8),
      child: BistreActionRow(
        builder: (ctx, hovered, focused) => bistreRow([
          AdaptiveTapTarget(
            compact: true,
            child: PressableArea(
              label: folder,
              selected: active,
              onPressed: () => unawaited(
                ctrl.threadWorkspaceController.setActiveWorkspaceFolder(folder),
              ),
              child: bistreRow([
                BistreUiIcon.folder.glyph(
                  13,
                  active ? activeAccent : _t.inkMuted,
                ),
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
                  BistreUiIcon.check.glyph(12, activeAccent),
                ],
              ], max: true),
            ),
          ).exp,
          RestAccessibleActions(
            visible: hovered || focused || isTouchViewport(ctx),
            collapseWhenHidden: false,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: AdaptiveTapTarget(
              compact: true,
              child: bistreCloseButton(
                _l.t(L10nKey.settingsAgentRemoveFolder, {'folder': folder}),
                () => unawaited(
                  ctrl.threadWorkspaceController.removeWorkspaceFolder(folder),
                ),
                size: 12,
              ),
            ),
          ),
        ], max: true),
      ),
    );
  }

  List<Widget> _buildWorkspaceTab() {
    final tr = _l.t, ctrl = widget.controller;
    final allFolders = ctrl.threadWorkspaceController.workspaceFolders;
    final filteredFolders = _filterFolders(allFolders);
    final leftCol = bistreColumn([
      SchemaSettingsSheet(
        controller: ctrl,
        sectionIds: const ['agent.workspace'],
      ),
      BistreSettingsSection(
        anchorKey: 'agent.workspace_dir',
        title: tr(L10nKey.settingsAgentWorkspaceDir),
        children: [
          if (ctrl.threadWorkspaceController.activeGitBranch.isNotEmpty)
            BistreSpacing.xy(BistreSpacing.s4, 10).pad(
              SettingsStatusIndicator(
                label: ctrl.threadWorkspaceController.activeGitBranch,
              ).align(AlignmentDirectional.centerStart),
            ),
          if (allFolders.length > 4)
            BistreSpacing.xy(BistreSpacing.s4, 10).pad(
              QuillInput(
                key: const Key('workspace_folder_search_input'),
                controller: _folderSearchCtrl,
                focusNode: _folderSearchFocus,
                placeholder: tr(L10nKey.settingsAgentFilterFolders),
                semanticsLabel: tr(L10nKey.settingsAgentFilterFolders),
                maxLines: 1,
                inset: true,
                submitOnEnter: false,
                onChanged: (v) => setState(() => _folderQuery = v),
                onSubmitted: () {},
              ),
            ),
          if (allFolders.isEmpty)
            BistreSpacing.xy(BistreSpacing.s4, 14).pad(
              InkText.compact(
                tr(L10nKey.settingsAgentNoFolders),
                color: _t.inkMuted,
              ),
            )
          else if (filteredFolders.isEmpty)
            BistreSpacing.xy(BistreSpacing.s4, 12).pad(
              InkText.compact(tr(L10nKey.commonNoMatches), color: _t.inkMuted),
            )
          else
            for (final folder in filteredFolders)
              _buildWorkspaceFolderRow(folder),
          BistreSpacing.xy(BistreSpacing.s4, 12).pad(
            bistreWrap(
              [
                AdaptiveTapTarget(
                  compact: true,
                  child: EngravedButton(
                    label: allFolders.isEmpty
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
                ),
                if (allFolders.isNotEmpty)
                  AdaptiveTapTarget(
                    compact: true,
                    child: BistreTwoPressConfirmButton.labeled(
                      key: const Key('agent_workspace_folders_clear'),
                      label: tr(L10nKey.settingsProfileAvatarClear),
                      confirmLabel: tr(
                        L10nKey.settingsAgentShellAllowlistClearConfirm,
                      ),
                      confirmSemanticsLabel: tr(
                        L10nKey.settingsAgentWorkspaceClearConfirm,
                        {'count': allFolders.length},
                      ),
                      onConfirmed: () => unawaited(
                        ctrl.threadWorkspaceController.clearWorkspaceFolders(),
                      ),
                    ),
                  ),
              ],
              spacing: 8,
              runSpacing: 6,
            ),
          ),
        ],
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
    ], spacing: 20);
    final permissions = LayoutBuilder(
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
              () {
                final perm = ctrl.threadWorkspaceController.toolPermissionFor(
                  tool,
                );
                final rail = _t.reducedEffects
                    ? _t.borderControl
                    : switch (perm) {
                        'allow' => _t.statusOk,
                        'off' => _t.inkMuted,
                        _ => _t.accentBrass,
                      };
                return SettingsRubricRow(
                  rubricKey: ValueKey<String>('tool_perm_rail_$tool'),
                  rubricColor: rail,
                  rubricInset: 6,
                  padding: EdgeInsetsDirectional.zero,
                  child: BistreSettingRow(
                    key: ValueKey('tool_perm_row_$tool'),
                    label: tr(name),
                    forceStacked: compact ? null : false,
                    trailing: compact
                        ? BistreDropdown<String>(
                            key: ValueKey('tool_perm_dropdown_$tool'),
                            semanticsLabel: tr(name),
                            searchable: true,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            selected: perm,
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
                            selected: perm,
                            onSelected: (v) => unawaited(
                              ctrl.threadWorkspaceController.setToolPermission(
                                tool,
                                v,
                              ),
                            ),
                            options: settingsSegmentedOptions(_l, permPairs),
                          ),
                  ),
                );
              }(),
          ],
        );
      },
    );
    return [
      SettingsTwoColumnBand(
        start: leftCol,
        end: permissions,
        breakpoint: 1080.0,
      ),
    ];
  }

  List<Widget> _buildMcpTab() => [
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
    ),
  ];
}
