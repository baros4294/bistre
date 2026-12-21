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
import '../../settings/providers/model_picker_field.dart';
import '../../settings/shell/settings_helpers.dart';
import '../../settings/shell/settings_master_detail.dart'
    show SettingsOptionTile;
import '../controller/folio_controller.dart';

/// Centered inline modal for creating or editing an assistant without leaving the active chat.
class InlineAssistantEditorModal extends StatefulWidget {
  const InlineAssistantEditorModal({super.key, required this.controller});

  final FolioController controller;

  @override
  State<InlineAssistantEditorModal> createState() =>
      _InlineAssistantEditorModalState();
}

class _InlineAssistantEditorModalState
    extends State<InlineAssistantEditorModal> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _subtitleCtrl = TextEditingController();
  final TextEditingController _promptCtrl = TextEditingController();
  final TextEditingController _modelCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _subtitleFocus = FocusNode();
  final FocusNode _promptFocus = FocusNode();
  final FocusNode _modelFocus = FocusNode();

  String? _assistantId;
  String _defaultProviderId = '';
  String _syncedName = '';
  String _syncedSubtitle = '';
  String _syncedPrompt = '';
  String _syncedProvider = '';
  String _syncedModel = '';
  bool _nameRequiredError = false;
  bool _confirmDiscard = false;

  bool get _creating => _assistantId == null;

  bool get _isDirty {
    if (_creating) {
      return _nameCtrl.text.isNotEmpty ||
          _subtitleCtrl.text.isNotEmpty ||
          _promptCtrl.text.isNotEmpty ||
          _defaultProviderId.isNotEmpty ||
          _modelCtrl.text.isNotEmpty;
    }
    return _nameCtrl.text != _syncedName ||
        _subtitleCtrl.text != _syncedSubtitle ||
        _promptCtrl.text != _syncedPrompt ||
        _defaultProviderId != _syncedProvider ||
        _modelCtrl.text != _syncedModel;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.registerAssistantEditorCloseGuard(_handleCloseAttempt);
    _loadInitial();
  }

  @override
  void didUpdateWidget(covariant InlineAssistantEditorModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.registerAssistantEditorCloseGuard(null);
      widget.controller.registerAssistantEditorCloseGuard(_handleCloseAttempt);
    }
  }

  @override
  void dispose() {
    widget.controller.registerAssistantEditorCloseGuard(null);
    disposeNotifiers(<ChangeNotifier>[
      _nameCtrl,
      _subtitleCtrl,
      _promptCtrl,
      _modelCtrl,
      _nameFocus,
      _subtitleFocus,
      _promptFocus,
      _modelFocus,
    ]);
    super.dispose();
  }

  void _loadInitial() {
    final ctrl = widget.controller;
    final req = ctrl.editingAssistantId;
    final EngineAssistant? existing = (req != null && req.isNotEmpty)
        ? ctrl.assistants.where((a) => a.id == req).firstOrNull
        : null;
    _assistantId = existing?.id;
    _syncedName = _nameCtrl.text = existing?.name ?? '';
    _syncedSubtitle = _subtitleCtrl.text = existing?.roleSubtitle ?? '';
    _syncedPrompt = _promptCtrl.text = existing?.systemPrompt ?? '';
    _defaultProviderId = _syncedProvider = existing?.defaultProviderId ?? '';
    _syncedModel = _modelCtrl.text = existing?.defaultModelId ?? '';
    _nameRequiredError = _confirmDiscard = false;
    if (_creating) restoreFocusNextFrame(_nameFocus);
  }

  bool _handleCloseAttempt() {
    if (!mounted) return false;
    if (!_isDirty || _confirmDiscard) return false;
    setState(() => _confirmDiscard = true);
    return true;
  }

  Future<void> _save() async {
    final name = _nameCtrl.text;
    if (name.trim().isEmpty) {
      setState(() {
        _nameRequiredError = true;
        _confirmDiscard = false;
      });
      _nameFocus.requestFocus();
      return;
    }
    final ctrl = widget.controller;
    final subtitle = _subtitleCtrl.text;
    final prompt = _promptCtrl.text;
    final providerId = _defaultProviderId;
    final modelId = _modelCtrl.text.trim();
    final bool ok;
    if (_creating) {
      ok = await ctrl.createCustomAssistant(
        name: name,
        roleSubtitle: subtitle,
        systemPrompt: prompt,
        defaultProviderId: providerId,
        defaultModelId: modelId,
      );
    } else {
      ok = await ctrl.updateAssistant(
        assistantId: _assistantId!,
        name: name,
        roleSubtitle: subtitle,
        systemPrompt: prompt,
        defaultProviderId: providerId,
        defaultModelId: modelId,
      );
    }
    if (ok && mounted) ctrl.closeAssistantEditor();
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
          ? l10n.t(L10nKey.settingsAssistantsCreateTitle)
          : l10n.t(L10nKey.settingsAssistantsEditTitle),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: ctrl.requestCloseAssistantEditor,
      maxWidth: 520,
      maxHeight: maxHeight,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      headerTrailing: EngravedButton(
        label: l10n.t(L10nKey.shortcutSettings),
        compact: true,
        onPressed: () => ctrl.openAssistantSettings(_assistantId),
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
          _buildFooter(l10n, ctrl),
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
            onDiscard: ctrl.closeAssistantEditor,
          ),
        _buildIdentityFields(theme, l10n),
        const SizedBox(height: BistreSpacing.s16),
        _buildModelDefaultsSection(l10n, ctrl),
      ],
    );
  }

  Widget _buildIdentityFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.settingsAssistantsNameLabel),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          controller: _nameCtrl,
          focusNode: _nameFocus,
          placeholder: l10n.t(L10nKey.settingsAssistantsNamePlaceholder),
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
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          controller: _subtitleCtrl,
          focusNode: _subtitleFocus,
          placeholder: l10n.t(L10nKey.settingsAssistantsSubtitlePlaceholder),
          semanticsLabel: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
          maxLines: 1,
          compact: true,
          onChanged: (_) => setState(() => _confirmDiscard = false),
          onSubmitted: () {},
        ),
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          controller: _promptCtrl,
          focusNode: _promptFocus,
          placeholder: l10n.t(L10nKey.settingsAssistantsPromptPlaceholder),
          semanticsLabel: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
          minLines: 3,
          onChanged: (_) => setState(() => _confirmDiscard = false),
          onSubmitted: () {},
        ),
      ],
    );
  }

  Widget _buildModelDefaultsSection(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.settingsAssistantsDefaultProvider),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: BistreSpacing.s4),
        SettingsOptionTile(
          label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
          selected: _defaultProviderId.isEmpty,
          onTap: () => setState(() {
            _defaultProviderId = '';
            _confirmDiscard = false;
          }),
        ),
        for (final p in ctrl.providers)
          SettingsOptionTile(
            label: p.name,
            leading: LabIcon(
              iconSlug: p.iconSlug,
              customIconPath: p.customIconPath,
              dialect: p.dialect,
              providerName: p.name,
              size: 15,
            ),
            selected: _defaultProviderId == p.id,
            onTap: () => setState(() {
              _defaultProviderId = p.id;
              _confirmDiscard = false;
            }),
          ),
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.settingsAssistantsDefaultModel),
          role: InkTextRole.labelStrong,
        ),
        const SizedBox(height: BistreSpacing.s4),
        ModelPickerField(
          controller: ctrl,
          providerId: _defaultProviderId,
          textController: _modelCtrl,
          focusNode: _modelFocus,
          placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
          semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultModel),
          onSelectedModel: (id) => setState(() {
            _modelCtrl.text = id;
            _confirmDiscard = false;
          }),
        ),
      ],
    );
  }

  Widget _buildFooter(BistreLocalizationController l10n, FolioController ctrl) {
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      children: [
        EngravedButton(
          label: _creating
              ? l10n.t(L10nKey.settingsAssistantsCreateAction)
              : l10n.t(L10nKey.settingsAssistantsSaveAction),
          primary: true,
          onPressed: () => unawaited(_save()),
        ),
        EngravedButton(
          label: l10n.t(L10nKey.threadCancel),
          onPressed: ctrl.requestCloseAssistantEditor,
        ),
      ],
    );
  }
}
