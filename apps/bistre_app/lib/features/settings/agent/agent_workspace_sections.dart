import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show FolioCarvedWell, folioBorderColor, folioRecessedFill;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_layout_surface.dart';
import '../shared/settings_rows.dart';

/// Unlimited-item workspace folders list with fuzzy search and virtualized scrolling.
class AgentWorkspaceFoldersSection extends StatefulWidget {
  const AgentWorkspaceFoldersSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AgentWorkspaceFoldersSection> createState() =>
      _AgentWorkspaceFoldersSectionState();
}

class _AgentWorkspaceFoldersSectionState
    extends State<AgentWorkspaceFoldersSection> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  FuzzySearchIndex<String>? _index;
  int _indexSig = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<String> _filterFolders(List<String> folders) {
    if (_query.trim().isEmpty) return folders;
    final sig = Object.hashAll(folders);
    if (_index == null || _indexSig != sig) {
      _indexSig = sig;
      _index = FuzzySearchIndex<String>(folders, fieldsOf: (f) => <String>[f]);
    }
    return _index!.search(_query);
  }

  Widget _buildFolderRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String folder,
  ) {
    final ctrl = widget.controller;
    final active = ctrl.workspaceRootPath.trim() == folder.trim();
    final activeAccent = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return Padding(
      padding: BistreSpacing.steb(BistreSpacing.s4, 8, BistreSpacing.s4, 4),
      child: FolioCarvedWell(
        radius: BistreRadius.control,
        fill: theme.reducedEffects
            ? theme.bgSurface
            : folioRecessedFill(theme, host: theme.bgElevated),
        borderColor: folioBorderColor(theme),
        depth: 1.05,
        child: BistreSpacing.xy(12, 8).pad(
          BistreActionRow(
            builder: (ctx, hovered, focused) => bistreRow([
              AdaptiveTapTarget(
                compact: true,
                child: PressableArea(
                  label: folder,
                  selected: active,
                  onPressed: () => unawaited(
                    ctrl.threadWorkspaceController.setActiveWorkspaceFolder(
                      folder,
                    ),
                  ),
                  child: bistreRow([
                    BistreUiIcon.folder.glyph(
                      13,
                      active ? activeAccent : theme.inkMuted,
                    ),
                    const SizedBox(width: 8),
                    OwnDirection(
                      text: folder,
                      child: InkText(
                        folder,
                        role: InkTextRole.codeBlock,
                        color: active ? theme.inkPrimary : theme.inkSecondary,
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
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: AdaptiveTapTarget(
                  compact: true,
                  child: bistreCloseButton(
                    l10n.t(L10nKey.settingsAgentRemoveFolder, {
                      'folder': folder,
                    }),
                    () => unawaited(
                      ctrl.threadWorkspaceController.removeWorkspaceFolder(
                        folder,
                      ),
                    ),
                    size: 12,
                  ),
                ),
              ),
            ], max: true),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final allFolders = ctrl.threadWorkspaceController.workspaceFolders;
    final filtered = _filterFolders(allFolders);

    return BistreSettingsSection(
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
              controller: _searchCtrl,
              focusNode: _searchFocus,
              placeholder: tr(L10nKey.settingsAgentFilterFolders),
              semanticsLabel: tr(L10nKey.settingsAgentFilterFolders),
              maxLines: 1,
              inset: true,
              submitOnEnter: false,
              onChanged: (v) => setState(() => _query = v),
              onSubmitted: () {},
            ),
          ),
        if (allFolders.isEmpty)
          BistreSpacing.xy(BistreSpacing.s4, 14).pad(
            InkText.compact(
              tr(L10nKey.settingsAgentNoFolders),
              color: theme.inkMuted,
            ),
          )
        else if (filtered.isEmpty)
          BistreSpacing.xy(BistreSpacing.s4, 12).pad(
            InkText.compact(tr(L10nKey.commonNoMatches), color: theme.inkMuted),
          )
        else if (filtered.length > 8)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: ScrollEdgeFade(
              fadeColor: theme.bgCanvas,
              child: ListView.separated(
                key: const Key('workspace_folder_virtualized_list'),
                padding: EdgeInsets.zero,
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const FolioDivider(),
                itemBuilder: (_, i) =>
                    _buildFolderRow(theme, l10n, filtered[i]),
              ),
            ),
          )
        else
          for (final folder in filtered) _buildFolderRow(theme, l10n, folder),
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
                    final picked = await BistreHostBridge.pickLocalFolder(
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
            center: true,
          ),
        ),
      ],
    );
  }
}

/// Per-tool permission controls with memoized uniform trailing widths.
class AgentToolPermissionsSection extends StatefulWidget {
  const AgentToolPermissionsSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AgentToolPermissionsSection> createState() =>
      _AgentToolPermissionsSectionState();
}

class _AgentToolPermissionsSectionState
    extends State<AgentToolPermissionsSection> {
  Object? _measureKey;
  double _segWidth = 0, _widestLabel = 0, _dropWidth = 88;

  static const _kTools = <(String, L10nKey)>[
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

  static const _kPermPairs = <(String, L10nKey)>[
    ('ask', L10nKey.settingsAgentPermAsk),
    ('allow', L10nKey.settingsAgentPermAllow),
    ('off', L10nKey.settingsAgentPermOff),
  ];

  void _ensureMeasured(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final mk = Object.hash(
      widget.controller.settings.locale,
      dir,
      scaler.scale(14),
      theme.typography,
    );
    if (_measureKey == mk) return;
    double mw(L10nKey k, TextStyle s) => measureSingleLineWidth(
      l10n.t(k),
      s,
      textDirection: dir,
      textScaler: scaler,
    );
    final tp = theme.typography, ink = theme.inkPrimary;
    final capStyle = BistreTypography.captionMeta(ink, config: tp);
    var widestOpt = 0.0;
    _segWidth = _kPermPairs.fold(72.0, (a, p) {
      final w = mw(p.$2, capStyle);
      if (w > widestOpt) widestOpt = w;
      return a + w;
    });
    _dropWidth = (widestOpt + 42.0).ceilToDouble();
    final ls = BistreTypography.bodyCompact(ink, config: tp);
    _widestLabel = _kTools
        .map((p) => mw(p.$2, ls))
        .reduce((a, b) => a > b ? a : b);
    _measureKey = mk;
  }

  Widget _buildRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String tool,
    L10nKey name,
    bool compact,
  ) {
    final ctrl = widget.controller;
    final perm = ctrl.threadWorkspaceController.toolPermissionFor(tool);
    final label = l10n.t(name);
    void onSelected(String value) => unawaited(
      ctrl.threadWorkspaceController.setToolPermission(tool, value),
    );
    return KeyedSubtree(
      key: ValueKey<String>('tool_perm_rail_$tool'),
      child: BistreSettingRow(
        key: ValueKey('tool_perm_row_$tool'),
        label: label,
        forceStacked: compact ? null : false,
        trailing: compact
            ? SizedBox(
                width: _dropWidth,
                child: BistreDropdown<String>(
                  key: ValueKey('tool_perm_dropdown_$tool'),
                  semanticsLabel: label,
                  expand: true,
                  searchable: true,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  selected: perm,
                  onSelected: onSelected,
                  options: settingsDropdownOptions(l10n, _kPermPairs),
                ),
              )
            : BistreSegmentedControl<String>(
                semanticsLabel: label,
                selected: perm,
                onSelected: onSelected,
                options: settingsSegmentedOptions(l10n, _kPermPairs),
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        _ensureMeasured(context, theme, l10n);
        final compact =
            _widestLabel + 16 + _segWidth > constraints.maxWidth - 34;
        return BistreSettingsSection(
          anchorKey: 'agent.permissions',
          title: l10n.t(L10nKey.settingsAgentPermissionsTitle),
          children: [
            for (final (tool, name) in _kTools)
              _buildRow(theme, l10n, tool, name, compact),
          ],
        );
      },
    );
  }
}
