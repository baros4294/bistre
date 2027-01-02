import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/providers/model_picker_field.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_editor_helpers.dart';

/// Model routing and collapsible sampling parameters section for the Assistant
/// Editor with harmonized selector heights and LTR technical inputs.
class AssistantModelParametersSection extends StatelessWidget {
  const AssistantModelParametersSection({
    super.key,
    required this.controller,
    required this.providerId,
    required this.modelController,
    required this.tempController,
    required this.maxTokensController,
    required this.topPController,
    required this.modelFocus,
    required this.tempFocus,
    required this.maxTokensFocus,
    required this.topPFocus,
    required this.samplingExpanded,
    required this.hasCustomSampling,
    required this.tempValid,
    required this.maxTokensValid,
    required this.topPValid,
    required this.onProviderChanged,
    required this.onToggleSampling,
    required this.onResetSampling,
    required this.onFieldChanged,
    required this.onSubmit,
  });

  final FolioController controller;
  final String providerId;
  final TextEditingController modelController;
  final TextEditingController tempController;
  final TextEditingController maxTokensController;
  final TextEditingController topPController;
  final FocusNode modelFocus;
  final FocusNode tempFocus;
  final FocusNode maxTokensFocus;
  final FocusNode topPFocus;
  final bool samplingExpanded;
  final bool hasCustomSampling;
  final bool tempValid;
  final bool maxTokensValid;
  final bool topPValid;
  final ValueChanged<String> onProviderChanged;
  final VoidCallback onToggleSampling;
  final VoidCallback onResetSampling;
  final VoidCallback onFieldChanged;
  final VoidCallback onSubmit;

  Widget _numericField(
    BistreThemeData theme, {
    required Key inputKey,
    required String label,
    required String placeholder,
    required TextEditingController ctrl,
    required FocusNode focusNode,
    String? errorText,
    required VoidCallback onSubmitted,
  }) => buildAssistantLabeledField(
    theme,
    label,
    QuillInput(
      key: inputKey,
      controller: ctrl,
      focusNode: focusNode,
      maxLines: 1,
      textDirection: TextDirection.ltr,
      semanticsLabel: label,
      placeholder: placeholder,
      errorText: errorText,
      onChanged: (_) => onFieldChanged(),
      onSubmitted: onSubmitted,
    ),
    singleLineLabel: true,
  );

  Widget _buildSamplingFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final fields = <Widget>[
      _numericField(
        theme,
        inputKey: const Key('assistant_editor_temp_input'),
        label: l10n.t(L10nKey.settingsAssistantsTemperature),
        placeholder: l10n.t(L10nKey.settingsAssistantsTemperatureHint),
        ctrl: tempController,
        focusNode: tempFocus,
        errorText: tempValid
            ? null
            : l10n.t(L10nKey.settingsAssistantsTemperatureInvalid),
        onSubmitted: maxTokensFocus.requestFocus,
      ),
      _numericField(
        theme,
        inputKey: const Key('assistant_editor_max_tokens_input'),
        label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
        placeholder: l10n.t(L10nKey.settingsAssistantsMaxTokensHint),
        ctrl: maxTokensController,
        focusNode: maxTokensFocus,
        errorText: maxTokensValid
            ? null
            : l10n.t(L10nKey.settingsAssistantsMaxTokensInvalid),
        onSubmitted: topPFocus.requestFocus,
      ),
      _numericField(
        theme,
        inputKey: const Key('assistant_editor_top_p_input'),
        label: l10n.t(L10nKey.settingsAssistantsTopP),
        placeholder: l10n.t(L10nKey.settingsAssistantsTopPHint),
        ctrl: topPController,
        focusNode: topPFocus,
        errorText: topPValid
            ? null
            : l10n.t(L10nKey.settingsAssistantsTopPInvalid),
        onSubmitted: onSubmit,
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

  Widget _buildSamplingDisclosure(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final toggleLabel = l10n.t(L10nKey.settingsAssistantsSamplingSection);
    return bistreColumn([
      bistreRow(
        [
          AdaptiveTapTarget(
            compact: true,
            child: BistreInteractive(
              key: const Key('assistant_editor_sampling_toggle'),
              onTap: onToggleSampling,
              expanded: samplingExpanded,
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
                      if (hasCustomSampling)
                        InkText.caption(
                          l10n.t(L10nKey.settingsAssistantsSamplingCustom),
                          key: const Key('assistant_editor_sampling_summary'),
                          color: theme.accentBrass,
                          fontWeight: FontWeight.w600,
                          singleLine: true,
                        ),
                      VSyncDisclosureChevron(
                        open: samplingExpanded,
                        vertical: true,
                        size: 16,
                        color: theme.inkSecondary,
                        reduceMotionOverride: controller.reduceMotionOverride,
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    max: true,
                  ),
                ),
              ),
            ),
          ).exp,
          if (hasCustomSampling)
            buildAssistantQuietAction(
              theme,
              key: const Key('assistant_editor_sampling_reset_btn'),
              label: l10n.t(L10nKey.settingsAssistantsCapabilitiesReset),
              onTap: onResetSampling,
              padding: BistreSpacing.xy(6, 4),
              reduceMotionOverride: controller.reduceMotionOverride,
            ),
        ],
        spacing: BistreSpacing.s4,
        max: true,
      ),
      DisclosureReveal(
        open: samplingExpanded,
        reduceMotionOverride: controller.reduceMotionOverride,
        child: BistreSpacing.only(t: BistreSpacing.s8).pad(
          DecoratedBox(
            decoration: bistreBox(
              color: hasCustomSampling
                  ? theme.activeSelectionFill(theme.bgElevated)
                  : theme.bgSurface,
              radius: BistreRadius.control,
              borderColor: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
            child: BistreSpacing.xy(
              12,
              10,
            ).pad(_buildSamplingFields(theme, l10n)),
          ),
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final providerOptions = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
      ),
      for (final p in controller.providers)
        BistreDropdownOption<String>(value: p.id, label: p.name),
    ];
    final providerField = buildAssistantLabeledField(
      theme,
      l10n.t(L10nKey.settingsAssistantsDefaultProvider),
      BistreDropdown<String>(
        key: const Key('assistant_editor_provider_dropdown'),
        expand: true,
        alignStart: true,
        formField: true,
        searchable: true,
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
        options: providerOptions,
        selected: providerId,
        reduceMotionOverride: controller.reduceMotionOverride,
        onSelected: onProviderChanged,
      ),
    );
    final modelField = buildAssistantLabeledField(
      theme,
      l10n.t(L10nKey.settingsAssistantsDefaultModel),
      ModelPickerField(
        key: const Key('assistant_editor_model_input'),
        controller: controller,
        providerId: providerId,
        textController: modelController,
        focusNode: modelFocus,
        formField: true,
        placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
        semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultModel),
        onSelectedModel: (_) => onFieldChanged(),
      ),
    );

    return bistreColumn([
      providerField,
      modelField,
      const FolioDivider(),
      _buildSamplingDisclosure(context, theme, l10n),
    ], spacing: BistreSpacing.s12);
  }
}
