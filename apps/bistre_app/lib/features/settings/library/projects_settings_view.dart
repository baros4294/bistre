import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import '../agent/workspace_hooks_card.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart'
    show SettingsInputRow, buildSettingsEntityList;

/// Settings > Projects: each project's name, the folder its chats work in, and the
/// instructions every reply in it reads. The project list sits beside the editor at 680 px
/// and wider, above it when narrower.
class ProjectsSettingsView extends StatefulWidget {
  const ProjectsSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<ProjectsSettingsView> createState() => _ProjectsSettingsViewState();
}

class _ProjectsSettingsViewState extends State<ProjectsSettingsView> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _instructionsCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _instructionsFocus = FocusNode();

  /// The project shown; `''` while a new one is being written.
  String _selectedId = '';
  bool _mobileShowingDetail = false;
  bool _lastWide = true;
  String _folderPath = '';
  String _syncedName = '';
  String _syncedInstructions = '';
  String _syncedFolder = '';
  bool _nameRequiredError = false;
  bool _confirmDelete = false;

  /// The hooks file of the saved project's folder, for review; null when it has none.
  EngineWorkspaceHooksStatus? _hooks;

  /// The controller's last open-on request this page followed.
  String? _followedRequest;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    widget.onRegisterBackHandler?.call(_handleMobileBack);
    _followRequest();
  }

  @override
  void didUpdateWidget(covariant ProjectsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(_handleMobileBack);
    }
    _syncFromController();
  }

  bool get _isDirty {
    if (_selectedId.isEmpty) {
      return _nameCtrl.text.isNotEmpty ||
          _instructionsCtrl.text.isNotEmpty ||
          _folderPath.isNotEmpty;
    }
    return _nameCtrl.text != _syncedName ||
        _instructionsCtrl.text != _syncedInstructions ||
        _folderPath != _syncedFolder;
  }

  void _flushDirtyExisting() {
    if (_selectedId.isEmpty || !_isDirty) return;
    final name = _nameCtrl.text;
    if (name.trim().isEmpty) return;
    final ctrl = widget.controller;
    final existing = ctrl.projects
        .where((p) => p.id == _selectedId)
        .firstOrNull;
    final instructions = _instructionsCtrl.text;
    final folder = _folderPath;
    _syncedName = name;
    _syncedInstructions = instructions;
    _syncedFolder = folder;
    unawaited(
      ctrl.saveProject(
        EngineProject(
          id: _selectedId,
          name: name,
          folderPath: folder,
          instructions: instructions,
          createdAtMs: existing?.createdAtMs ?? 0,
        ),
      ),
    );
  }

  void _discardDirty() {
    if (_selectedId.isEmpty) {
      setState(_startNew);
      return;
    }
    final existing = widget.controller.projects
        .where((p) => p.id == _selectedId)
        .firstOrNull;
    if (existing != null) setState(() => _load(existing));
  }

  bool _handleMobileBack() {
    if (!mounted) return false;
    if (!_lastWide &&
        _mobileShowingDetail &&
        widget.controller.projects.isNotEmpty) {
      _flushDirtyExisting();
      setState(() => _mobileShowingDetail = false);
      return true;
    }
    return false;
  }

  void _onControllerChanged() {
    if (mounted && _syncFromController()) setState(() {});
  }

  bool _syncFromController() {
    if (isImeComposing(_nameCtrl.value) ||
        isImeComposing(_instructionsCtrl.value)) {
      return false;
    }
    final ctrl = widget.controller;
    if (ctrl.prefs.pendingSettingsAnchorKey != null && !_mobileShowingDetail) {
      _mobileShowingDetail = true;
      return true;
    }
    if (ctrl.editingProjectId != _followedRequest) {
      _flushDirtyExisting();
      _followRequest();
      return true;
    }
    if (_selectedId.isNotEmpty) {
      final current = ctrl.projects
          .where((p) => p.id == _selectedId)
          .firstOrNull;
      if (current == null) {
        final next = ctrl.projects.firstOrNull;
        next != null ? _load(next) : _startNew();
        return true;
      }
      if (!_isDirty &&
          (current.name != _syncedName ||
              current.folderPath != _syncedFolder ||
              current.instructions != _syncedInstructions)) {
        _load(current);
        return true;
      }
    }
    return false;
  }

  /// Shows the project the controller asked for (the sidebar's buttons), a new one for
  /// `''`, else the first project.
  void _followRequest() {
    final ctrl = widget.controller;
    final request = ctrl.editingProjectId;
    _followedRequest = request;
    final target = ctrl.projects.where((p) => p.id == request).firstOrNull;
    final shown = target ?? (request == '' ? null : ctrl.projects.firstOrNull);
    if (shown != null) {
      _load(shown);
      if (request != null || ctrl.prefs.pendingSettingsAnchorKey != null) {
        _mobileShowingDetail = true;
      }
    } else {
      _startNew();
      _mobileShowingDetail = true;
    }
  }

  @override
  void deactivate() {
    _flushDirtyExisting();
    super.deactivate();
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    widget.controller.removeListener(_onControllerChanged);
    disposeNotifiers(<ChangeNotifier>[
      _nameCtrl,
      _instructionsCtrl,
      _nameFocus,
      _instructionsFocus,
    ]);
    super.dispose();
  }

  void _resetForm([EngineProject? p]) {
    _hooks = null;
    _selectedId = p?.id ?? '';
    _folderPath = _syncedFolder = p?.folderPath ?? '';
    _syncedName = _nameCtrl.text = p?.name ?? '';
    _syncedInstructions = _instructionsCtrl.text = p?.instructions ?? '';
    _nameRequiredError = _confirmDelete = false;
  }

  void _load(EngineProject p) {
    _resetForm(p);
    unawaited(_loadHooks(p.id, p.folderPath));
  }

  /// Reads the hooks of [folder] for [projectId], kept only while that project is shown.
  Future<void> _loadHooks(String projectId, String folder) async {
    final hooks = await widget.controller.projectHooks(folder);
    if (mounted && _selectedId == projectId) setState(() => _hooks = hooks);
  }

  void _startNew() {
    _resetForm();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _nameFocus.requestFocus();
    });
  }

  Future<void> _save() async {
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _nameRequiredError = true);
      _nameFocus.requestFocus();
      return;
    }
    final ctrl = widget.controller;
    final existing = ctrl.projects
        .where((p) => p.id == _selectedId)
        .firstOrNull;
    final saved = await ctrl.saveProject(
      EngineProject(
        id: _selectedId,
        name: _nameCtrl.text,
        folderPath: _folderPath,
        instructions: _instructionsCtrl.text,
        createdAtMs: existing?.createdAtMs ?? 0,
      ),
    );
    if (saved != null && mounted) setState(() => _load(saved));
  }

  Future<void> _pickFolder(BistreLocalizationController l10n) async {
    final picked = await BistreDesktopHost.pickLocalFolder(
      title: l10n.t(L10nKey.settingsProjectsFolder),
    );
    if (picked != null && mounted) setState(() => _folderPath = picked);
  }

  Future<void> _delete() async {
    if (!_confirmDelete) {
      setState(() => _confirmDelete = true);
      return;
    }
    final ctrl = widget.controller;
    await ctrl.deleteProject(_selectedId);
    if (!mounted) return;
    setState(() {
      final next = ctrl.projects.firstOrNull;
      if (next != null) {
        _load(next);
        _mobileShowingDetail = false;
      } else {
        _startNew();
        _mobileShowingDetail = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    final showDetailOnly = ctrl.projects.isEmpty || _mobileShowingDetail;
    return SettingsMasterDetailPane(
      showingDetail: showDetailOnly,
      onWideChanged: (wide) => _lastWide = wide,
      mobileBackLabel: ctrl.projects.isNotEmpty
          ? l10n.t(L10nKey.settingsTabProjects)
          : null,
      onMobileBack: () {
        _flushDirtyExisting();
        setState(() => _mobileShowingDetail = false);
      },
      masterChildrenBuilder: (_, wide) => [
        _buildList(theme, l10n, ctrl, phone: !wide),
      ],
      detailChildrenBuilder: (_, _) => [_buildEditor(theme, l10n, ctrl)],
    );
  }

  Widget _projectTile(
    BistreThemeData theme,
    EngineProject p, {
    required bool selected,
    required bool cardRow,
    required VoidCallback onTap,
  }) => SettingsEntityTile(
    label: p.name,
    selected: selected,
    cardRow: cardRow,
    leading: BistreIcon(
      BistreUiIcon.folder,
      size: 15,
      color: selected || cardRow ? theme.accentBrass : theme.inkSecondary,
    ),
    onTap: onTap,
  );

  Widget _buildList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool phone = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Secondary button: Create/Save in the editor carries the single primary CTA weight.
        EngravedButton(
          label: l10n.t(L10nKey.settingsProjectsNew),
          leading: BistreIcon(
            BistreUiIcon.plus,
            size: 14,
            color: theme.accentBrass,
          ),
          onPressed: () {
            _flushDirtyExisting();
            setState(() {
              _startNew();
              _mobileShowingDetail = true;
            });
          },
        ),
        if (ctrl.projects.isNotEmpty) ...[
          const SizedBox(height: BistreSpacing.s12),
          ...buildSettingsEntityList<EngineProject>(
            ctrl.projects,
            phone: phone,
            itemBuilder: (p, cardRow) => _projectTile(
              theme,
              p,
              selected: !cardRow && p.id == _selectedId,
              cardRow: cardRow,
              onTap: () {
                if (!cardRow && p.id == _selectedId) return;
                _flushDirtyExisting();
                setState(() {
                  _load(p);
                  if (cardRow) _mobileShowingDetail = true;
                });
              },
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildEditor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final creating = _selectedId.isEmpty;
    final folder = _folderPath.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          creating
              ? l10n.t(L10nKey.settingsProjectsNew)
              : l10n.t(L10nKey.settingsProjectsEditTitle),
          role: InkTextRole.titleLarge,
        ),
        const SizedBox(height: BistreSpacing.s16),
        if (!creating && _isDirty)
          SettingsDirtyBar(
            onSave: () => unawaited(_save()),
            onDiscard: _discardDirty,
          ),
        BistreSettingsSection(
          children: [
            SettingsInputRow(
              anchorKey: 'projects.name',
              label: l10n.t(L10nKey.settingsAssistantsNameLabel),
              controller: _nameCtrl,
              focusNode: _nameFocus,
              placeholder: l10n.t(L10nKey.settingsProjectsNamePlaceholder),
              errorText: _nameRequiredError
                  ? l10n.t(L10nKey.diagValidationInvalidInput)
                  : null,
              onChanged: (_) => setState(() {
                if (_nameRequiredError && _nameCtrl.text.trim().isNotEmpty) {
                  _nameRequiredError = false;
                }
              }),
              onSubmitted: () => unawaited(_save()),
            ),
            BistreSettingRow(
              anchorKey: 'projects.folder',
              label: l10n.t(L10nKey.settingsProjectsFolder),
              description: l10n.t(L10nKey.settingsProjectsFolderHint),
              bottom: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (folder.isNotEmpty) ...[
                    // A path keeps its own order: `/books/x` never reads `books/x/` in RTL.
                    OwnDirection(
                      text: folder,
                      child: InkText(
                        folder,
                        role: InkTextRole.codeBlock,
                        color: theme.inkPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  Wrap(
                    spacing: BistreSpacing.s8,
                    runSpacing: BistreSpacing.s8,
                    children: [
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsProjectsChooseFolder),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.folder,
                          size: 13,
                          color: theme.accentBrass,
                        ),
                        onPressed: () => unawaited(_pickFolder(l10n)),
                      ),
                      if (folder.isNotEmpty)
                        EngravedButton(
                          label: l10n.t(L10nKey.settingsProjectsClearFolder),
                          compact: true,
                          onPressed: () => setState(() => _folderPath = ''),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            SettingsInputRow(
              anchorKey: 'projects.instructions',
              label: l10n.t(L10nKey.settingsProjectsInstructions),
              description: l10n.t(L10nKey.settingsProjectsInstructionsHint),
              controller: _instructionsCtrl,
              focusNode: _instructionsFocus,
              placeholder: l10n.t(
                L10nKey.settingsProjectsInstructionsPlaceholder,
              ),
              maxLines: 5,
              minLines: 4,
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
        if (_hooks case final hooks? when !creating) ...[
          const SizedBox(height: BistreSpacing.s16),
          WorkspaceHooksCard(
            hooks: hooks,
            onAllow: () => unawaited(() async {
              final saved = ctrl.projects
                  .where((p) => p.id == _selectedId)
                  .firstOrNull;
              if (saved == null) return;
              await ctrl.approveProjectHooks(saved.folderPath, hooks.digest);
              await _loadHooks(saved.id, saved.folderPath);
            }()),
          ),
        ],
        const SizedBox(height: BistreSpacing.s16),
        BistreActionBar(
          primary: EngravedButton(
            label: creating
                ? l10n.t(L10nKey.settingsProjectsCreate)
                : l10n.t(L10nKey.settingsAssistantsSaveAction),
            primary: true,
            onPressed: () => unawaited(_save()),
          ),
          secondary: [
            if (!creating) ...[
              EngravedButton(
                label: l10n.t(L10nKey.sidebarProjectNewChat),
                leading: BistreIcon(
                  BistreUiIcon.newChat,
                  size: 13,
                  color: theme.inkSecondary,
                ),
                onPressed: () {
                  ctrl.closeSettings();
                  unawaited(ctrl.createChatInProject(_selectedId));
                },
              ),
              EngravedButton(
                label: l10n.t(
                  _confirmDelete
                      ? L10nKey.settingsProjectsDeleteConfirm
                      : L10nKey.settingsProjectsDelete,
                ),
                leading: BistreIcon(
                  BistreUiIcon.trash,
                  size: 13,
                  color: theme.statusErr,
                ),
                onPressed: () => unawaited(_delete()),
              ),
            ],
          ],
        ),
      ],
    );
  }
}
