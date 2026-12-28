import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/overlays/bistre_modal_dialog.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_capability_picker.dart';
import 'assistant_editor_helpers.dart';
import 'assistant_icon_catalog.dart';
import 'assistant_model_parameters_section.dart';
import 'system_prompt_workbench.dart';

/// Hairline-framed inspector dialog for creating or editing an assistant,
/// pairing the System Prompt Workbench, Model/Sampling Parameters, and
/// Unlimited-Item Capability/MCP Assignment surface in a responsive two-pane
/// desktop layout that collapses cleanly to 320 dp mobile, 200% text scale,
/// and Arabic RTL.
class AssistantEditorDialog extends StatefulWidget {
  const AssistantEditorDialog({
    super.key,
    required this.controller,
    required this.onClose,
    this.initial,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final EngineAssistant? initial;

  @override
  State<AssistantEditorDialog> createState() => _AssistantEditorDialogState();
}

class _AssistantEditorDialogState extends State<AssistantEditorDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name ?? '',
  );
  late final TextEditingController _subtitle = TextEditingController(
    text: widget.initial?.roleSubtitle ?? '',
  );
  late final TextEditingController _prompt = TextEditingController(
    text: widget.initial?.systemPrompt ?? '',
  );
  late final TextEditingController _model = TextEditingController(
    text: _initialModelId(),
  );
  late final TextEditingController _temp = TextEditingController(
    text: formatAssistantMilli(widget.initial?.temperatureMilli),
  );
  late final TextEditingController _maxTokens = TextEditingController(
    text: widget.initial?.maxOutputTokens?.toString() ?? '',
  );
  late final TextEditingController _topP = TextEditingController(
    text: formatAssistantMilli(widget.initial?.topPMilli),
  );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    7,
    (_) => FocusNode(),
  );

  late final String _savedProviderId = _initialProviderId();
  late final String _savedModelId = _initialModelId();
  late final String _savedIconSlug = normalizeAssistantIconSlug(
    widget.initial?.iconSlug,
  );
  late final AssistantToolConfig _savedToolConfig = widget.initial == null
      ? AssistantToolConfig.empty
      : widget.controller.assistantCatalogController.assistantToolsFor(
          widget.initial!.id,
        );

  late String _providerId = _savedProviderId;
  late String _iconSlug = _savedIconSlug;
  late AssistantToolConfig _toolConfig = _savedToolConfig;
  late bool _samplingExpanded = _hasCustomSampling;
  bool _saving = false;
  bool _confirmingDiscard = false;
  bool _saveFailed = false;
  bool _showValidation = false;

  bool get _isEdit => widget.initial != null;

  bool get _hasCustomSampling =>
      _temp.text.trim().isNotEmpty ||
      _maxTokens.text.trim().isNotEmpty ||
      _topP.text.trim().isNotEmpty;

  bool get _hasUnsavedChanges {
    final init = widget.initial;
    if (_name.text.trim() != (init?.name ?? '').trim()) return true;
    if (_subtitle.text.trim() != (init?.roleSubtitle ?? '').trim()) return true;
    if (_iconSlug != _savedIconSlug) return true;
    if (_prompt.text.trim() != (init?.systemPrompt ?? '').trim()) return true;
    if (_providerId != _savedProviderId) return true;
    if (_model.text.trim() != _savedModelId.trim()) return true;
    if (_temp.text.trim() != formatAssistantMilli(init?.temperatureMilli)) {
      return true;
    }
    if (_maxTokens.text.trim() != (init?.maxOutputTokens?.toString() ?? '')) {
      return true;
    }
    if (_topP.text.trim() != formatAssistantMilli(init?.topPMilli)) return true;
    if (_toolConfig.trustPreset != _savedToolConfig.trustPreset) return true;
    if (!mapEquals(
      _toolConfig.toolPermissions,
      _savedToolConfig.toolPermissions,
    )) {
      return true;
    }
    return false;
  }

  String _initialProviderId() {
    final saved = widget.initial?.defaultProviderId ?? '';
    if (saved.isEmpty) return '';
    return widget.controller.providers.any((p) => p.id == saved) ? saved : '';
  }

  String _initialModelId() {
    final savedProvider = widget.initial?.defaultProviderId ?? '';
    if (savedProvider.isNotEmpty && _initialProviderId().isEmpty) return '';
    return widget.initial?.defaultModelId ?? '';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.first.requestFocus();
    });
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [
      _name,
      _subtitle,
      _prompt,
      _model,
      _temp,
      _maxTokens,
      _topP,
      ..._focus,
    ]) {
      n.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final nameOk = _name.text.trim().isNotEmpty;
    final (tempOk, tempMilli) = parseAssistantDecimalMilli(_temp.text, 2.0);
    final (tokensOk, maxTokens) = parseAssistantPositiveInt(_maxTokens.text);
    final (topPOk, topPMilli) = parseAssistantDecimalMilli(_topP.text, 1.0);
    if (!nameOk || !tempOk || !tokensOk || !topPOk) {
      setState(() {
        _showValidation = true;
        if (!tempOk || !tokensOk || !topPOk) _samplingExpanded = true;
      });
      _focus[!nameOk ? 0 : (!tempOk ? 4 : (!tokensOk ? 5 : 6))].requestFocus();
      return;
    }
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      final existing = widget.initial;
      final cat = widget.controller.assistantCatalogController;
      if (existing != null) {
        ok = await cat.updateAssistant(
          assistantId: existing.id,
          name: _name.text.trim(),
          roleSubtitle: _subtitle.text.trim(),
          iconSlug: _iconSlug,
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          clearTemperature: tempMilli == null,
          maxOutputTokens: maxTokens,
          clearMaxOutputTokens: maxTokens == null,
          topPMilli: topPMilli,
          clearTopP: topPMilli == null,
          toolConfig: _toolConfig,
        );
      } else {
        ok = await cat.createCustomAssistant(
          name: _name.text.trim(),
          roleSubtitle: _subtitle.text.trim(),
          iconSlug: _iconSlug,
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          maxOutputTokens: maxTokens,
          topPMilli: topPMilli,
          toolConfig: _toolConfig,
        );
      }
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Future<void> _duplicate(BistreLocalizationController l10n) async {
    final existing = widget.initial;
    if (existing == null || _saving) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      ok = await widget.controller.assistantCatalogController
          .duplicateAssistant(
            existing.id,
            l10n.t(L10nKey.settingsAssistantsCopyName, {'name': existing.name}),
          );
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Future<void> _requestClose() async {
    if (_saving || _confirmingDiscard) return;
    if (!_hasUnsavedChanges) {
      widget.onClose();
      return;
    }
    _confirmingDiscard = true;
    var confirmed = false;
    try {
      final l10n = BistreLocalizations.of(context);
      confirmed = await showBistreConfirmDialog(
        context,
        title: l10n.t(L10nKey.settingsUnsavedChanges),
        message: l10n.t(L10nKey.settingsAssistantsDiscardMessage),
        confirmLabel: l10n.t(L10nKey.settingsDiscardChanges),
        cancelLabel: l10n.t(L10nKey.threadCancel),
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      );
    } finally {
      _confirmingDiscard = false;
    }
    if (mounted && confirmed) widget.onClose();
  }

  Future<void> _confirmDelete(BistreLocalizationController l10n) async {
    final existing = widget.initial;
    if (existing == null || _saving) return;
    final confirmed = await showBistreConfirmDialog(
      context,
      title: l10n.t(L10nKey.settingsAssistantsDeleteAction),
      message: l10n.t(L10nKey.settingsAssistantsDeleteNamed, {
        'name': existing.name,
      }),
      confirmLabel: l10n.t(L10nKey.settingsAssistantsDeleteAction),
      cancelLabel: l10n.t(L10nKey.threadCancel),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (!mounted || !confirmed) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      ok = await widget.controller.assistantCatalogController.deleteAssistant(
        existing.id,
      );
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Widget _buildIdentityAndPrompt(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool wideSplit,
  }) => bistreColumn([
    bistreColumn([
      InkText.label(
        l10n.t(L10nKey.settingsAssistantsNameLabel),
        color: theme.inkSecondary,
      ),
      QuillInput(
        key: const Key('assistant_editor_name_input'),
        controller: _name,
        focusNode: _focus[0],
        maxLines: 1,
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsNameLabel),
        placeholder: l10n.t(L10nKey.settingsAssistantsNamePlaceholder),
        errorText: _showValidation && _name.text.trim().isEmpty
            ? l10n.t(L10nKey.settingsAssistantsNameRequired)
            : null,
        onChanged: (_) => setState(() {}),
        onSubmitted: _focus[1].requestFocus,
      ),
    ], spacing: BistreSpacing.s4),
    bistreColumn([
      InkText.label(
        l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
        color: theme.inkSecondary,
      ),
      QuillInput(
        key: const Key('assistant_editor_subtitle_input'),
        controller: _subtitle,
        focusNode: _focus[1],
        maxLines: 1,
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
        placeholder: l10n.t(L10nKey.settingsAssistantsSubtitlePlaceholder),
        onChanged: (_) => setState(() {}),
        onSubmitted: _focus[2].requestFocus,
      ),
    ], spacing: BistreSpacing.s4),
    bistreColumn([
      InkText.label(
        l10n.t(L10nKey.providerIconLabel),
        color: theme.inkSecondary,
      ),
      buildAssistantIconDropdown(
        context: context,
        theme: theme,
        l10n: l10n,
        selectedSlug: _iconSlug,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onSelected: (slug) => setState(() => _iconSlug = slug),
      ),
    ], spacing: BistreSpacing.s4),
    const FolioDivider(),
    SystemPromptWorkbench(
      controller: _prompt,
      focusNode: _focus[2],
      initialPrompt: widget.initial?.systemPrompt ?? '',
      wideSplit: wideSplit,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onChanged: () => setState(() {}),
    ),
  ], spacing: BistreSpacing.s12);

  Widget _buildRightPane(bool wideSplit) => bistreColumn([
    AssistantModelParametersSection(
      controller: widget.controller,
      providerId: _providerId,
      modelController: _model,
      tempController: _temp,
      maxTokensController: _maxTokens,
      topPController: _topP,
      modelFocus: _focus[3],
      tempFocus: _focus[4],
      maxTokensFocus: _focus[5],
      topPFocus: _focus[6],
      wideSplit: wideSplit,
      samplingExpanded: _samplingExpanded,
      hasCustomSampling: _hasCustomSampling,
      tempValid: parseAssistantDecimalMilli(_temp.text, 2.0).$1,
      maxTokensValid: parseAssistantPositiveInt(_maxTokens.text).$1,
      topPValid: parseAssistantDecimalMilli(_topP.text, 1.0).$1,
      onProviderChanged: (v) {
        if (v == _providerId) return;
        setState(() {
          _providerId = v;
          _model.clear();
        });
      },
      onToggleSampling: () =>
          setState(() => _samplingExpanded = !_samplingExpanded),
      onResetSampling: () => setState(() {
        _temp.clear();
        _maxTokens.clear();
        _topP.clear();
      }),
      onFieldChanged: () => setState(() {}),
      onSubmit: () => unawaited(_submit()),
    ),
    const FolioDivider(),
    AssistantCapabilityPicker(
      controller: widget.controller,
      config: _toolConfig,
      onChanged: (next) => setState(() => _toolConfig = next),
    ),
  ], spacing: BistreSpacing.s12);

  Widget? _buildHeaderTrailing(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final createdMs = widget.initial?.createdAtMs ?? 0;
    final showCreated = _isEdit && createdMs > 0;
    final showUnsaved = _hasUnsavedChanges;
    if (!showCreated && !showUnsaved) return null;
    final createdText = showCreated
        ? l10n.t(L10nKey.settingsAssistantsCreatedAt, {
            'time': formatAssistantCreatedTimestamp(createdMs, l10n: l10n),
          })
        : '';

    return bistreRow([
      if (showCreated && !isPhoneWidth(context))
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            createdText,
            key: const Key('assistant_editor_created_at'),
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
          ),
        ),
      if (showUnsaved)
        KeyedSubtree(
          key: const Key('assistant_editor_unsaved_indicator'),
          child: bistreRow([
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.accentBrass,
                shape: BoxShape.circle,
              ),
              child: const SizedBox(width: 6, height: 6),
            ),
            InkText.caption(
              l10n.t(L10nKey.settingsAssistantsUnsaved),
              color: theme.accentBrass,
              fontWeight: FontWeight.w600,
              singleLine: true,
            ),
          ], spacing: 5),
        ),
    ], spacing: BistreSpacing.s12);
  }

  Widget _buildFooter(BistreLocalizationController l10n) {
    final canDelete = _isEdit && widget.controller.assistants.length > 1;
    final secondaryActions = <Widget>[
      if (_isEdit)
        AdaptiveTapTarget(
          child: EngravedButton(
            key: const Key('assistant_editor_duplicate_btn'),
            label: l10n.t(L10nKey.settingsAssistantsDuplicate),
            compact: true,
            icon: BistreUiIcon.copy,
            onPressed: _saving ? null : () => unawaited(_duplicate(l10n)),
          ),
        ),
      if (canDelete)
        AdaptiveTapTarget(
          child: EngravedButton(
            key: const Key('assistant_editor_delete_btn'),
            label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
            compact: true,
            destructive: true,
            icon: BistreUiIcon.trash,
            onPressed: _saving ? null : () => unawaited(_confirmDelete(l10n)),
          ),
        ),
    ];
    final primaryActions = bistreWrap(
      [
        AdaptiveTapTarget(
          child: EngravedButton(
            key: const Key('assistant_editor_cancel_btn'),
            label: l10n.t(L10nKey.threadCancel),
            compact: true,
            onPressed: _saving ? null : () => unawaited(_requestClose()),
          ),
        ),
        AdaptiveTapTarget(
          child: EngravedButton(
            key: const Key('assistant_editor_save_btn'),
            label: l10n.t(
              _isEdit
                  ? L10nKey.settingsAssistantsSaveAction
                  : L10nKey.settingsAssistantsCreateAction,
            ),
            primary: true,
            compact: true,
            onPressed: _saving ? null : () => unawaited(_submit()),
          ),
        ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      center: true,
    );

    return bistreWrap(
      [
        if (secondaryActions.isNotEmpty)
          bistreWrap(
            secondaryActions,
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
          ),
        primaryActions,
      ],
      spacing: BistreSpacing.s12,
      runSpacing: BistreSpacing.s8,
      alignment: secondaryActions.isEmpty
          ? WrapAlignment.end
          : WrapAlignment.spaceBetween,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final viewport = MediaQuery.sizeOf(context);
    final titleKey = _isEdit
        ? L10nKey.settingsAssistantsEditTitle
        : L10nKey.settingsAssistantsCreateTitle;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () =>
            unawaited(_submit()),
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): () =>
            unawaited(_submit()),
        const SingleActivator(
          LogicalKeyboardKey.numpadEnter,
          control: true,
        ): () =>
            unawaited(_submit()),
        const SingleActivator(LogicalKeyboardKey.numpadEnter, meta: true): () =>
            unawaited(_submit()),
      },
      child: BistreModalDialog(
        key: const Key('assistant_editor_dialog'),
        title: l10n.t(titleKey),
        icon: resolveAssistantIcon(_iconSlug),
        headerTrailing: _buildHeaderTrailing(context, theme, l10n),
        closeLabel: l10n.t(L10nKey.shellClose),
        onClose: _saving ? null : () => unawaited(_requestClose()),
        showDivider: true,
        recessedHeader: true,
        maxWidth: viewport.width >= 600
            ? (viewport.width - 64).clamp(520.0, 980.0)
            : (viewport.width - 24).clamp(240.0, 520.0),
        maxHeight: (viewport.height - 56).clamp(320.0, 780.0),
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        debugLabel: 'assistant_editor_dialog',
        footer: _buildFooter(l10n),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final effectiveW = constraints.maxWidth / textScaleOf(context);
            final wideSplit =
                effectiveW >= 680 &&
                !isPhoneWidth(context) &&
                textScaleOf(context) < kHeaderStackTextScale;
            final left = _buildIdentityAndPrompt(
              theme,
              l10n,
              wideSplit: wideSplit,
            );
            final right = _buildRightPane(wideSplit);
            return SingleChildScrollView(
              child: bistreColumn([
                if (wideSplit)
                  Row(
                    key: const Key('assistant_editor_two_pane'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 11, child: left),
                      const SizedBox(width: 20),
                      Expanded(
                        flex: 9,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: BorderDirectional(
                              start: BorderSide(
                                color: theme.reducedEffects
                                    ? theme.borderControl
                                    : theme.borderHairline,
                              ),
                            ),
                          ),
                          child: BistreSpacing.only(s: 20).pad(right),
                        ),
                      ),
                    ],
                  )
                else ...[
                  left,
                  const FolioDivider(),
                  right,
                ],
                if (_saveFailed)
                  KeyedSubtree(
                    key: const Key('assistant_editor_error_banner'),
                    child: buildDiagnosticBannerSurface(
                      theme,
                      l10n,
                      dotColor: theme.statusErr,
                      message: l10n.t(
                        L10nKey.tryFromKey(
                              widget.controller.lastDiagnosticKey,
                            ) ??
                            L10nKey.diagInternalError,
                      ),
                      reduceMotionOverride:
                          widget.controller.reduceMotionOverride,
                      onDismiss: () => setState(() => _saveFailed = false),
                    ),
                  ),
              ], spacing: BistreSpacing.s16),
            );
          },
        ),
      ),
    );
  }
}
