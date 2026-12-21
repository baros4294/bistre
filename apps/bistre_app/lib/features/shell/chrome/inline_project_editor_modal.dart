import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/feed/content_direction.dart';
import '../../settings/agent/workspace_hooks_card.dart';
import '../../settings/shell/settings_helpers.dart';
import '../controller/folio_controller.dart';

/// Centered inline modal for creating or editing a project without leaving the active chat.
class InlineProjectEditorModal extends StatefulWidget {
  const InlineProjectEditorModal({super.key, required this.controller});

  final FolioController controller;

  @override
  State<InlineProjectEditorModal> createState() =>
      _InlineProjectEditorModalState();
}

class _InlineProjectEditorModalState extends State<InlineProjectEditorModal> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _instructionsCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _instructionsFocus = FocusNode();

  String _projectId = '';
  String _folderPath = '';
  String _syncedName = '';
  String _syncedInstructions = '';
  String _syncedFolder = '';
  bool _nameRequiredError = false;
  bool _confirmDelete = false;
  bool _confirmDiscard = false;
  EngineWorkspaceHooksStatus? _hooks;

  bool get _creating => _projectId.isEmpty;

  bool get _isDirty {
    if (_creating) {
      return _nameCtrl.text.isNotEmpty ||
          _instructionsCtrl.text.isNotEmpty ||
          _folderPath.isNotEmpty;
    }
    return _nameCtrl.text != _syncedName ||
        _instructionsCtrl.text != _syncedInstructions ||
        _folderPath != _syncedFolder;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.registerProjectEditorCloseGuard(_handleCloseAttempt);
    _loadInitial();
  }

  @override
  void didUpdateWidget(covariant InlineProjectEditorModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.registerProjectEditorCloseGuard(null);
      widget.controller.registerProjectEditorCloseGuard(_handleCloseAttempt);
    }
  }

  @override
  void dispose() {
    widget.controller.registerProjectEditorCloseGuard(null);
    disposeNotifiers(<ChangeNotifier>[
      _nameCtrl,
      _instructionsCtrl,
      _nameFocus,
      _instructionsFocus,
    ]);
    super.dispose();
  }

  void _loadInitial() {
    final ctrl = widget.controller;
    final req = ctrl.editingProjectId;
    final existing = (req != null && req.isNotEmpty)
        ? ctrl.projects.where((p) => p.id == req).firstOrNull
        : null;
    _projectId = existing?.id ?? '';
    _folderPath = _syncedFolder = existing?.folderPath ?? '';
    _syncedName = _nameCtrl.text = existing?.name ?? '';
    _syncedInstructions = _instructionsCtrl.text = existing?.instructions ?? '';
    _nameRequiredError = _confirmDelete = _confirmDiscard = false;
    _hooks = null;
    if (existing != null && existing.folderPath.trim().isNotEmpty) {
      unawaited(_loadHooks(existing.folderPath));
    } else if (_creating) {
      restoreFocusNextFrame(_nameFocus);
    }
  }

  Future<void> _loadHooks(String folder) async {
    final trimmed = folder.trim();
    if (trimmed.isEmpty) {
      if (mounted) setState(() => _hooks = null);
      return;
    }
    final hooks = await widget.controller.projectHooks(trimmed);
    if (mounted && _folderPath.trim() == trimmed) {
      setState(() => _hooks = hooks);
    }
  }

  bool _handleCloseAttempt() {
    if (!mounted) return false;
    if (!_isDirty || _confirmDiscard) return false;
    setState(() => _confirmDiscard = true);
    return true;
  }

  Future<void> _pickFolder(BistreLocalizationController l10n) async {
    final picked = await BistreDesktopHost.pickLocalFolder(
      title: l10n.t(L10nKey.settingsProjectsFolder),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _folderPath = picked;
      _confirmDiscard = false;
      _hooks = null;
    });
    await _loadHooks(picked);
  }

  Future<void> _save() async {
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() {
        _nameRequiredError = true;
        _confirmDiscard = false;
      });
      _nameFocus.requestFocus();
      return;
    }
    final ctrl = widget.controller;
    final existing = ctrl.projects.where((p) => p.id == _projectId).firstOrNull;
    final saved = await ctrl.saveProject(
      EngineProject(
        id: _projectId,
        name: _nameCtrl.text,
        folderPath: _folderPath,
        instructions: _instructionsCtrl.text,
        createdAtMs: existing?.createdAtMs ?? 0,
      ),
    );
    if (saved != null && mounted) {
      ctrl.closeProjectEditor();
    }
  }

  Future<void> _delete() async {
    if (!_confirmDelete) {
      setState(() => _confirmDelete = true);
      return;
    }
    final ctrl = widget.controller;
    await ctrl.deleteProject(_projectId);
    if (mounted) ctrl.closeProjectEditor();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final maxHeight = (MediaQuery.sizeOf(context).height - 48).clamp(
      320.0,
      720.0,
    );

    return BistreModalDialog(
      title: _creating
          ? l10n.t(L10nKey.settingsProjectsNew)
          : l10n.t(L10nKey.settingsProjectsEditTitle),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: ctrl.requestCloseProjectEditor,
      maxWidth: 520,
      maxHeight: maxHeight,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      headerTrailing: EngravedButton(
        label: l10n.t(L10nKey.shortcutSettings),
        compact: true,
        onPressed: () => ctrl.openProjectSettings(_projectId),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const FolioDivider(),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsetsDirectional.symmetric(
                vertical: BistreSpacing.s12,
              ),
              child: _buildFormBody(theme, l10n, ctrl),
            ),
          ),
          const FolioDivider(),
          const SizedBox(height: BistreSpacing.s12),
          _buildFooter(theme, l10n, ctrl),
        ],
      ),
    );
  }

  Widget _buildFormBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_confirmDiscard)
          SettingsDirtyBar(
            onSave: () => unawaited(_save()),
            onDiscard: ctrl.closeProjectEditor,
          ),
        _buildNameSection(theme, l10n),
        const SizedBox(height: BistreSpacing.s16),
        _buildFolderSection(theme, l10n),
        const SizedBox(height: BistreSpacing.s16),
        _buildInstructionsSection(theme, l10n),
        if (_hooks case final hooks?) ...[
          const SizedBox(height: BistreSpacing.s16),
          WorkspaceHooksCard(
            hooks: hooks,
            onAllow: () => unawaited(_approveHooks(ctrl, hooks.digest)),
          ),
        ],
      ],
    );
  }

  Future<void> _approveHooks(FolioController ctrl, String digest) async {
    final targetFolder = _folderPath.trim();
    if (targetFolder.isEmpty) return;
    await ctrl.approveProjectHooks(targetFolder, digest);
    await _loadHooks(targetFolder);
  }

  Widget _fieldHeader(BistreThemeData theme, String label, [String? hint]) =>
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkText(label, role: InkTextRole.labelStrong),
          if (hint != null) ...[
            const SizedBox(height: 2),
            InkText(hint, role: InkTextRole.captionMeta, color: theme.inkMuted),
          ],
        ],
      );

  Widget _buildNameSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _fieldHeader(theme, l10n.t(L10nKey.settingsAssistantsNameLabel)),
      const SizedBox(height: BistreSpacing.s4),
      QuillInput(
        controller: _nameCtrl,
        focusNode: _nameFocus,
        placeholder: l10n.t(L10nKey.settingsProjectsNamePlaceholder),
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsNameLabel),
        maxLines: 1,
        compact: true,
        onChanged: (_) => setState(() {
          _confirmDiscard = false;
          if (_nameRequiredError && _nameCtrl.text.trim().isNotEmpty) {
            _nameRequiredError = false;
          }
        }),
        onSubmitted: () => unawaited(_save()),
      ),
      if (_nameRequiredError) ...[
        const SizedBox(height: BistreSpacing.s4),
        InkText(
          l10n.t(L10nKey.diagValidationInvalidInput),
          role: InkTextRole.captionMeta,
          color: theme.statusErr,
        ),
      ],
    ],
  );

  Widget _buildFolderSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final folder = _folderPath.trim();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _fieldHeader(
          theme,
          l10n.t(L10nKey.settingsProjectsFolder),
          l10n.t(L10nKey.settingsProjectsFolderHint),
        ),
        const SizedBox(height: BistreSpacing.s8),
        if (folder.isNotEmpty) ...[
          FolioSurface(
            tone: FolioTone.canvas,
            borderRadius: BistreRadius.r8,
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: BistreSpacing.s12,
              vertical: BistreSpacing.s8,
            ),
            child: OwnDirection(
              text: folder,
              child: InkText(
                folder,
                role: InkTextRole.codeBlock,
                color: theme.inkPrimary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          const SizedBox(height: BistreSpacing.s8),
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
                onPressed: () => setState(() {
                  _folderPath = '';
                  _hooks = null;
                  _confirmDiscard = false;
                }),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildInstructionsSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _fieldHeader(
        theme,
        l10n.t(L10nKey.settingsProjectsInstructions),
        l10n.t(L10nKey.settingsProjectsInstructionsHint),
      ),
      const SizedBox(height: BistreSpacing.s8),
      QuillInput(
        controller: _instructionsCtrl,
        focusNode: _instructionsFocus,
        placeholder: l10n.t(L10nKey.settingsProjectsInstructionsPlaceholder),
        semanticsLabel: l10n.t(L10nKey.settingsProjectsInstructions),
        minLines: 3,
        onChanged: (_) => setState(() => _confirmDiscard = false),
        onSubmitted: () {},
      ),
    ],
  );

  Widget _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Wrap(
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          children: [
            EngravedButton(
              label: _creating
                  ? l10n.t(L10nKey.settingsProjectsCreate)
                  : l10n.t(L10nKey.settingsAssistantsSaveAction),
              primary: true,
              onPressed: () => unawaited(_save()),
            ),
            if (!_creating)
              EngravedButton(
                label: l10n.t(L10nKey.sidebarProjectNewChat),
                leading: BistreIcon(
                  BistreUiIcon.newChat,
                  size: 13,
                  color: theme.inkSecondary,
                ),
                onPressed: () {
                  ctrl.closeProjectEditor();
                  unawaited(ctrl.createChatInProject(_projectId));
                },
              )
            else
              EngravedButton(
                label: l10n.t(L10nKey.threadCancel),
                onPressed: ctrl.requestCloseProjectEditor,
              ),
          ],
        ),
        if (!_creating)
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
    );
  }
}
