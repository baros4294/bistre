import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'assistant_editor_helpers.dart';

/// Distraction-free System Prompt Workbench with directional start-edge rubric
/// rail, searchable starter templates, clear/revert affordances, and a fixed-
/// height tabular character/token colophon (zero vertical jump while typing).
class SystemPromptWorkbench extends StatefulWidget {
  const SystemPromptWorkbench({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.initialPrompt,
    required this.wideSplit,
    required this.reduceMotionOverride,
    required this.onChanged,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String initialPrompt;
  final bool wideSplit;
  final bool reduceMotionOverride;
  final VoidCallback onChanged;

  @override
  State<SystemPromptWorkbench> createState() => _SystemPromptWorkbenchState();
}

class _SystemPromptWorkbenchState extends State<SystemPromptWorkbench> {
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focused = widget.focusNode.hasFocus;
    widget.focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant SystemPromptWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
      _focused = widget.focusNode.hasFocus;
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocusChange);
    super.dispose();
  }

  void _onFocusChange() {
    final next = widget.focusNode.hasFocus;
    if (_focused != next) setState(() => _focused = next);
  }

  void _applyText(String next) {
    widget.controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    widget.onChanged();
  }

  Widget _quietAction(
    BistreThemeData theme, {
    required Key key,
    required String label,
    required BistreUiIcon icon,
    required VoidCallback onTap,
  }) => AdaptiveTapTarget(
    key: key,
    child: BistreInteractive(
      onTap: onTap,
      semanticsLabel: label,
      builder: (_, hovered, focused) {
        final dec = bistreBox(
          color: hovered ? theme.hoverTint : null,
          radius: BistreRadius.chip,
          borderColor: focused
              ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
              : (theme.reducedEffects ? theme.borderControl : null),
          borderWidth: focused ? 1.5 : 1,
        );
        final inner = BistreSpacing.xy(6, 3).pad(
          bistreRow([
            icon.glyph(11, theme.inkSecondary),
            InkText.caption(
              label,
              color: theme.inkSecondary,
              fontWeight: FontWeight.w500,
              singleLine: true,
            ),
          ], spacing: 4),
        );
        return widget.reduceMotionOverride
            ? DecoratedBox(decoration: dec, child: inner)
            : EaseDecoration(decoration: dec, child: inner);
      },
    ),
  );

  List<BistreDropdownOption<String>> _templateOptions(
    BistreLocalizationController l10n,
  ) => <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: '',
      label: l10n.t(L10nKey.settingsAssistantsTemplatesLabel),
    ),
    BistreDropdownOption<String>(
      value: l10n.t(L10nKey.settingsAssistantsTemplateArchitectBody),
      label: l10n.t(L10nKey.settingsAssistantsTemplateArchitect),
    ),
    BistreDropdownOption<String>(
      value: l10n.t(L10nKey.settingsAssistantsTemplateResearchBody),
      label: l10n.t(L10nKey.settingsAssistantsTemplateResearch),
    ),
    BistreDropdownOption<String>(
      value: l10n.t(L10nKey.settingsAssistantsTemplateEditorBody),
      label: l10n.t(L10nKey.settingsAssistantsTemplateEditor),
    ),
    BistreDropdownOption<String>(
      value: l10n.t(L10nKey.settingsAssistantsTemplateDebuggerBody),
      label: l10n.t(L10nKey.settingsAssistantsTemplateDebugger),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final raw = widget.controller.text;
    final trimmed = raw.trim();
    final charCount = trimmed.length;
    final tokenEst = estimateAssistantPromptTokens(raw);
    final hasContent = charCount > 0;
    final isModified = trimmed != widget.initialPrompt.trim();
    final canRevert = widget.initialPrompt.trim().isNotEmpty && isModified;
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : (_focused || hasContent)
        ? theme.accentBrass
        : theme.borderHairline;
    final metricsText = l10n.t(L10nKey.settingsAssistantsPromptMetrics, {
      'tokens': tokenEst,
      'chars': charCount,
    });

    return RepaintBoundary(
      key: const Key('assistant_prompt_workbench'),
      child: Stack(
        children: [
          PositionedDirectional(
            start: 0,
            top: 2,
            bottom: 2,
            width: 2,
            child: widget.reduceMotionOverride
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      color: railColor,
                      borderRadius: BorderRadius.circular(1),
                    ),
                    child: const SizedBox.expand(),
                  )
                : EaseDecoration(
                    decoration: BoxDecoration(
                      color: railColor,
                      borderRadius: BorderRadius.circular(1),
                    ),
                    child: const SizedBox.expand(),
                  ),
          ),
          BistreSpacing.only(s: BistreSpacing.s12).pad(
            bistreColumn([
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
                        BistreDropdown<String>(
                          key: const Key('assistant_prompt_template_dropdown'),
                          quiet: true,
                          searchable: true,
                          semanticsLabel: l10n.t(
                            L10nKey.settingsAssistantsTemplatesLabel,
                          ),
                          options: _templateOptions(l10n),
                          selected: '',
                          reduceMotionOverride: widget.reduceMotionOverride,
                          onSelected: (body) {
                            if (body.isNotEmpty) _applyText(body);
                          },
                        ),
                        if (canRevert)
                          _quietAction(
                            theme,
                            key: const Key('assistant_prompt_revert_btn'),
                            label: l10n.t(
                              L10nKey.settingsAssistantsPromptRevert,
                            ),
                            icon: BistreUiIcon.rewind,
                            onTap: () => _applyText(widget.initialPrompt),
                          ),
                        if (hasContent)
                          _quietAction(
                            theme,
                            key: const Key('assistant_prompt_clear_btn'),
                            label: l10n.t(
                              L10nKey.settingsAssistantsPromptClear,
                            ),
                            icon: BistreUiIcon.close,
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
                controller: widget.controller,
                focusNode: widget.focusNode,
                minLines: widget.wideSplit ? 10 : 4,
                maxLines: widget.wideSplit ? 16 : 8,
                submitOnEnter: false,
                semanticsLabel: l10n.t(
                  L10nKey.settingsAssistantsInstructionsLabel,
                ),
                placeholder: l10n.t(
                  L10nKey.settingsAssistantsPromptPlaceholder,
                ),
                onChanged: (_) => widget.onChanged(),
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
          ),
        ],
      ),
    );
  }
}
