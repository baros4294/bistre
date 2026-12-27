import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/bistre_modal_dialog.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/providers/model_picker_field.dart';
import '../shell/controller/folio_controller.dart';

/// Full-width responsive two-pane editorial inspector for creating or editing
/// an assistant, collapsing cleanly to a single column on compact viewports.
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
    text: _formatMilli(widget.initial?.temperatureMilli),
  );
  late final TextEditingController _maxTokens = TextEditingController(
    text: widget.initial?.maxOutputTokens?.toString() ?? '',
  );
  late final TextEditingController _topP = TextEditingController(
    text: _formatMilli(widget.initial?.topPMilli),
  );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    7,
    (_) => FocusNode(),
  );
  late String _providerId = _initialProviderId();
  late bool _samplingExpanded = _hasCustomSampling;
  bool _saving = false;
  bool _saveFailed = false;
  bool _showValidation = false;

  bool get _isEdit => widget.initial != null;

  bool get _hasCustomSampling =>
      _temp.text.trim().isNotEmpty ||
      _maxTokens.text.trim().isNotEmpty ||
      _topP.text.trim().isNotEmpty;

  String _initialProviderId() {
    final saved = widget.initial?.defaultProviderId ?? '';
    if (saved.isEmpty) return '';
    return widget.controller.providers.any((p) => p.id == saved) ? saved : '';
  }

  String _initialModelId() {
    final savedProvider = widget.initial?.defaultProviderId ?? '';
    if (savedProvider.isNotEmpty && _providerId.isEmpty) return '';
    return widget.initial?.defaultModelId ?? '';
  }

  static String _formatMilli(int? milli) {
    if (milli == null) return '';
    return (milli / 1000.0)
        .toStringAsFixed(2)
        .replaceFirst(RegExp(r'\.?0+$'), '');
  }

  static (bool valid, int? value) _parseDecimalMilli(String raw, double max) {
    final t = raw.trim();
    if (t.isEmpty) return (true, null);
    final v = double.tryParse(t);
    if (v == null || !v.isFinite || v < 0 || v > max) return (false, null);
    return (true, (v * 1000).round());
  }

  static (bool valid, int? value) _parsePositiveInt(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return (true, null);
    final v = int.tryParse(t);
    return (v == null || v <= 0) ? (false, null) : (true, v);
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
    final (tempOk, tempMilli) = _parseDecimalMilli(_temp.text, 2.0);
    final (tokensOk, maxTokens) = _parsePositiveInt(_maxTokens.text);
    final (topPOk, topPMilli) = _parseDecimalMilli(_topP.text, 1.0);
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
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          clearTemperature: tempMilli == null,
          maxOutputTokens: maxTokens,
          clearMaxOutputTokens: maxTokens == null,
          topPMilli: topPMilli,
          clearTopP: topPMilli == null,
        );
      } else {
        ok = await cat.createCustomAssistant(
          name: _name.text.trim(),
          roleSubtitle: _subtitle.text.trim(),
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          maxOutputTokens: maxTokens,
          topPMilli: topPMilli,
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

  Widget _field(
    BistreThemeData theme, {
    required Key inputKey,
    required String label,
    required String placeholder,
    required TextEditingController controller,
    required FocusNode focusNode,
    String? errorText,
    String? trailingMeta,
    VoidCallback? onSubmitted,
    int minLines = 1,
    int maxLines = 1,
    bool submitOnEnter = true,
  }) => bistreColumn([
    bistreRow([
      InkText.label(label, color: theme.inkSecondary).exp,
      if (trailingMeta != null)
        InkText.caption(
          trailingMeta,
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
    ], max: true),
    QuillInput(
      key: inputKey,
      controller: controller,
      focusNode: focusNode,
      minLines: minLines,
      maxLines: maxLines,
      submitOnEnter: submitOnEnter,
      semanticsLabel: label,
      placeholder: placeholder,
      errorText: errorText,
      onChanged: (_) => setState(() {}),
      onSubmitted: onSubmitted ?? () {},
    ),
  ], spacing: BistreSpacing.s4);

  Widget _buildSamplingFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final fields = <Widget>[
      _field(
        theme,
        inputKey: const Key('assistant_editor_temp_input'),
        label: l10n.t(L10nKey.settingsAssistantsTemperature),
        placeholder: l10n.t(L10nKey.settingsAssistantsTemperatureHint),
        controller: _temp,
        focusNode: _focus[4],
        errorText: _parseDecimalMilli(_temp.text, 2.0).$1
            ? null
            : l10n.t(L10nKey.settingsAssistantsTemperatureInvalid),
        onSubmitted: _focus[5].requestFocus,
      ),
      _field(
        theme,
        inputKey: const Key('assistant_editor_max_tokens_input'),
        label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
        placeholder: l10n.t(L10nKey.settingsAssistantsMaxTokensHint),
        controller: _maxTokens,
        focusNode: _focus[5],
        errorText: _parsePositiveInt(_maxTokens.text).$1
            ? null
            : l10n.t(L10nKey.settingsAssistantsMaxTokensInvalid),
        onSubmitted: _focus[6].requestFocus,
      ),
      _field(
        theme,
        inputKey: const Key('assistant_editor_top_p_input'),
        label: l10n.t(L10nKey.settingsAssistantsTopP),
        placeholder: l10n.t(L10nKey.settingsAssistantsTopPHint),
        controller: _topP,
        focusNode: _focus[6],
        errorText: _parseDecimalMilli(_topP.text, 1.0).$1
            ? null
            : l10n.t(L10nKey.settingsAssistantsTopPInvalid),
        onSubmitted: () => unawaited(_submit()),
      ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final stack =
            isPhoneWidth(context) ||
            constraints.maxWidth < 340 ||
            textScaleOf(context) >= kHeaderStackTextScale;
        return stack
            ? bistreColumn(fields, spacing: BistreSpacing.s12)
            : bistreRow(
                [for (final f in fields) f.exp],
                spacing: BistreSpacing.s8,
                max: true,
                crossAxisAlignment: CrossAxisAlignment.start,
              );
      },
    );
  }

  Widget _buildModelSection(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool wideSplit,
  }) {
    final providerOptions = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
      ),
      for (final p in widget.controller.providers)
        BistreDropdownOption<String>(value: p.id, label: p.name),
    ];
    final providerField = bistreColumn([
      InkText.label(
        l10n.t(L10nKey.settingsAssistantsDefaultProvider),
        color: theme.inkSecondary,
      ),
      BistreDropdown<String>(
        key: const Key('assistant_editor_provider_dropdown'),
        expand: true,
        alignStart: true,
        formField: true,
        searchable: true,
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
        options: providerOptions,
        selected: _providerId,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onSelected: (v) {
          if (v == _providerId) return;
          setState(() {
            _providerId = v;
            _model.clear();
          });
        },
      ),
    ], spacing: BistreSpacing.s4);
    final modelField = bistreColumn([
      InkText.label(
        l10n.t(L10nKey.settingsAssistantsDefaultModel),
        color: theme.inkSecondary,
      ),
      ModelPickerField(
        key: const Key('assistant_editor_model_input'),
        controller: widget.controller,
        providerId: _providerId,
        textController: _model,
        focusNode: _focus[3],
        formField: true,
        placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultModel),
        onSelectedModel: (_) => setState(() {}),
      ),
    ], spacing: BistreSpacing.s4);

    return bistreColumn([
      if (wideSplit) ...[
        providerField,
        modelField,
      ] else
        LayoutBuilder(
          builder: (context, constraints) {
            final stack =
                isPhoneWidth(context) ||
                constraints.maxWidth < BistreBreakpoints.compactHeight ||
                textScaleOf(context) >= kHeaderStackTextScale;
            return stack
                ? bistreColumn([
                    providerField,
                    modelField,
                  ], spacing: BistreSpacing.s12)
                : bistreRow(
                    [providerField.exp, modelField.exp],
                    spacing: BistreSpacing.s12,
                    max: true,
                    crossAxisAlignment: CrossAxisAlignment.start,
                  );
          },
        ),
      const FolioDivider(),
      _buildSamplingDisclosure(theme, l10n),
    ], spacing: BistreSpacing.s12);
  }

  Widget _buildSamplingDisclosure(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final hasCustom = _hasCustomSampling;
    final toggleLabel = l10n.t(L10nKey.settingsAssistantsSamplingSection);
    final railColor = hasCustom
        ? theme.accentBrass
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
    return bistreColumn([
      BistreInteractive(
        key: const Key('assistant_editor_sampling_toggle'),
        onTap: () => setState(() => _samplingExpanded = !_samplingExpanded),
        expanded: _samplingExpanded,
        semanticsLabel: toggleLabel,
        builder: (_, hovered, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: hovered ? theme.hoverTint : null,
            borderRadius: BistreRadius.chip,
          ),
          child: BistreSpacing.xy(4, 6).pad(
            bistreRow(
              [
                BistreUiIcon.sliders.glyph(13, theme.accentBrass),
                InkText.label(
                  toggleLabel,
                  color: theme.inkSecondary,
                  singleLine: true,
                ).exp,
                if (hasCustom)
                  InkText.caption(
                    l10n.t(L10nKey.settingsAssistantsSamplingCustom),
                    key: const Key('assistant_editor_sampling_summary'),
                    color: theme.accentBrass,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                VSyncDisclosureChevron(
                  open: _samplingExpanded,
                  vertical: true,
                  size: 13,
                  color: theme.inkSecondary,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                ),
              ],
              spacing: BistreSpacing.s8,
              max: true,
            ),
          ),
        ),
      ),
      DisclosureReveal(
        open: _samplingExpanded,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        child: BistreSpacing.only(t: BistreSpacing.s8).pad(
          DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: railColor, width: hasCustom ? 2.5 : 1),
              ),
            ),
            child: BistreSpacing.only(s: BistreSpacing.s12)
                .pad(_buildSamplingFields(theme, l10n)),
          ),
        ),
      ),
    ]);
  }

  Widget _buildFooter(BistreLocalizationController l10n) {
    final canDelete = _isEdit && widget.controller.assistants.length > 1;
    final secondaryActions = <Widget>[
      if (_isEdit)
        EngravedButton(
          key: const Key('assistant_editor_duplicate_btn'),
          label: l10n.t(L10nKey.settingsAssistantsDuplicate),
          compact: true,
          icon: BistreUiIcon.copy,
          onPressed: _saving ? null : () => unawaited(_duplicate(l10n)),
        ),
      if (canDelete)
        EngravedButton(
          key: const Key('assistant_editor_delete_btn'),
          label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
          compact: true,
          destructive: true,
          icon: BistreUiIcon.trash,
          onPressed: _saving ? null : () => unawaited(_confirmDelete(l10n)),
        ),
    ];
    final primaryActions = bistreWrap(
      [
        EngravedButton(
          key: const Key('assistant_editor_cancel_btn'),
          label: l10n.t(L10nKey.threadCancel),
          onPressed: _saving ? null : widget.onClose,
        ),
        EngravedButton(
          key: const Key('assistant_editor_save_btn'),
          label: l10n.t(
            _isEdit
                ? L10nKey.settingsAssistantsSaveAction
                : L10nKey.settingsAssistantsCreateAction,
          ),
          primary: true,
          onPressed: _saving ? null : () => unawaited(_submit()),
        ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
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

  Widget _buildIdentityAndInstructions(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool wideSplit,
  }) {
    final promptLen = _prompt.text.trim().length;
    return bistreColumn([
      _field(
        theme,
        inputKey: const Key('assistant_editor_name_input'),
        label: l10n.t(L10nKey.settingsAssistantsNameLabel),
        placeholder: l10n.t(L10nKey.settingsAssistantsNamePlaceholder),
        controller: _name,
        focusNode: _focus[0],
        errorText: _showValidation && _name.text.trim().isEmpty
            ? l10n.t(L10nKey.settingsAssistantsNameRequired)
            : null,
        onSubmitted: _focus[1].requestFocus,
      ),
      _field(
        theme,
        inputKey: const Key('assistant_editor_subtitle_input'),
        label: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
        placeholder: l10n.t(L10nKey.settingsAssistantsSubtitlePlaceholder),
        controller: _subtitle,
        focusNode: _focus[1],
        onSubmitted: _focus[2].requestFocus,
      ),
      const FolioDivider(),
      _field(
        theme,
        inputKey: const Key('assistant_editor_prompt_input'),
        label: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
        placeholder: l10n.t(L10nKey.settingsAssistantsPromptPlaceholder),
        controller: _prompt,
        focusNode: _focus[2],
        trailingMeta: promptLen > 0 ? '$promptLen' : null,
        minLines: wideSplit ? 7 : 4,
        maxLines: wideSplit ? 14 : 8,
        submitOnEnter: false,
      ),
    ], spacing: BistreSpacing.s12);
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
        icon: BistreUiIcon.assistant,
        closeLabel: l10n.t(L10nKey.shellClose),
        onClose: _saving ? null : widget.onClose,
        showDivider: true,
        maxWidth: viewport.width >= 600
            ? (viewport.width - 64).clamp(520.0, 960.0)
            : (viewport.width - 24).clamp(240.0, 520.0),
        maxHeight: (viewport.height - 64).clamp(320.0, 760.0),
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
            final left = _buildIdentityAndInstructions(
              theme,
              l10n,
              wideSplit: wideSplit,
            );
            final right = _buildModelSection(theme, l10n, wideSplit: wideSplit);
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
