import 'package:flutter/widgets.dart';

import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'assistant_editor_helpers.dart';

/// Distraction-free System Prompt Workbench with clear/revert affordances and
/// a tabular character/token colophon.
class SystemPromptWorkbench extends StatelessWidget {
  const SystemPromptWorkbench({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.initialPrompt,
    required this.reduceMotionOverride,
    required this.onChanged,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String initialPrompt;
  final bool reduceMotionOverride;
  final VoidCallback onChanged;

  void _applyText(String next) {
    controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final raw = controller.text;
    final trimmed = raw.trim();
    final charCount = trimmed.length;
    final tokenEst = estimateAssistantPromptTokens(raw);
    final hasContent = charCount > 0;
    final isModified = trimmed != initialPrompt.trim();
    final canRevert = initialPrompt.trim().isNotEmpty && isModified;
    final metricsText = l10n.t(L10nKey.settingsAssistantsPromptMetrics, {
      'tokens': tokenEst,
      'chars': charCount,
    });

    return RepaintBoundary(
      key: const Key('assistant_prompt_workbench'),
      child: bistreColumn([
        SizedBox(
          width: double.infinity,
          child: bistreWrap(
            [
              InkText(
                l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
                role: InkTextRole.sectionEyebrow,
                color: theme.inkMuted,
                isHeader: true,
                singleLine: true,
              ),
              bistreWrap(
                [
                  if (canRevert)
                    buildAssistantQuietAction(
                      theme,
                      key: const Key('assistant_prompt_revert_btn'),
                      label: l10n.t(L10nKey.settingsAssistantsPromptRevert),
                      icon: BistreUiIcon.rewind,
                      compactTarget: false,
                      reduceMotionOverride: reduceMotionOverride,
                      onTap: () => _applyText(initialPrompt),
                    ),
                  if (hasContent)
                    buildAssistantQuietAction(
                      theme,
                      key: const Key('assistant_prompt_clear_btn'),
                      label: l10n.t(L10nKey.settingsAssistantsPromptClear),
                      icon: BistreUiIcon.close,
                      compactTarget: false,
                      reduceMotionOverride: reduceMotionOverride,
                      onTap: () => _applyText(''),
                    ),
                ],
                spacing: BistreSpacing.s4,
                runSpacing: BistreSpacing.s4,
                center: true,
              ),
            ],
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s4,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          ),
        ),
        QuillInput(
          key: const Key('assistant_editor_prompt_input'),
          controller: controller,
          focusNode: focusNode,
          minLines: 4,
          maxLines: 10,
          submitOnEnter: false,
          semanticsLabel: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
          placeholder: l10n.t(L10nKey.settingsAssistantsPromptPlaceholder),
          onChanged: (_) => onChanged(),
          onSubmitted: () {},
        ),
        SizedBox(
          width: double.infinity,
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                metricsText,
                key: const Key('assistant_prompt_metrics'),
                color: hasContent ? theme.inkSecondary : theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
          ),
        ),
      ], spacing: 6),
    );
  }
}
