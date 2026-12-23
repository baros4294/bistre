import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/chrome/chat_header_actions.dart' show ChatExportFormat;
import '../shell/controller/folio_controller.dart';

/// Slider row inside [ChatInspectorDrawer] supporting local preview and single-shot commit.
Widget buildInspectorSliderRow(
  BistreThemeData theme, {
  required String label,
  required String displayValue,
  required double value,
  required double min,
  required double max,
  required double step,
  required bool unset,
  required String unsetLabel,
  required ValueChanged<double> onChanged,
  ValueChanged<double>? onChangeEnd,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    Row(
      children: [
        InkText.caption(label, color: theme.inkSecondary).exp,
        InkText.caption(
          displayValue,
          color: theme.accentBrass,
          tabularFigures: true,
        ),
      ],
    ),
    BistreSlider(
      value: value,
      min: min,
      max: max,
      step: step,
      semanticsLabel: label,
      unset: unset,
      valueLabel: unset ? unsetLabel : null,
      onChanged: onChanged,
      onChangeEnd: onChangeEnd,
    ),
  ],
);

/// Collapsible disclosure section inside [ChatInspectorDrawer] with optional brass badge.
Widget buildInspectorDisclosure(
  BistreThemeData theme, {
  required String label,
  required bool open,
  required bool reduceMotionOverride,
  required VoidCallback onToggle,
  required Widget child,
  String? badge,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    BistreInteractive(
      semanticsLabel: label,
      expanded: open,
      onTap: onToggle,
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.control,
        child: BistreSpacing.xy(4, 8).pad(
          Row(
            spacing: 6,
            children: [
              InkText.label(
                label,
                color: theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                isHeader: true,
              ).exp,
              if (badge != null)
                InkText.caption(
                  badge,
                  color: theme.accentBrass,
                  maxLines: 1,
                  tabularFigures: true,
                ),
              (open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd).glyph(
                12,
                theme.inkMuted,
              ),
            ],
          ),
        ),
      ),
    ),
    DisclosureReveal(
      open: open,
      reduceMotionOverride: reduceMotionOverride,
      child: BistreSpacing.only(t: 10, b: 6).pad(child),
    ),
  ],
);

/// Token/cost readout and per-chat USD spending limit editor inside [ChatInspectorDrawer].
Widget buildInspectorUsageSpend(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required int totalInputTokens,
  required int totalOutputTokens,
  required int totalCostMicros,
  required TextEditingController limitController,
  required FocusNode limitFocusNode,
  required bool hasActiveLimit,
  required bool limitInvalid,
  required VoidCallback onLimitChanged,
  required VoidCallback onApplyLimit,
  required VoidCallback onRemoveLimit,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    InkText.caption(
      l10n.t(L10nKey.chatInspectorUsageSpendLimit),
      isHeader: true,
    ),
    if (totalInputTokens > 0 || totalOutputTokens > 0) ...[
      const SizedBox(height: 8),
      _buildUsageSummaryCard(
        theme,
        l10n,
        totalInputTokens,
        totalOutputTokens,
        totalCostMicros,
      ),
    ],
    const SizedBox(height: 10),
    InkText.caption(
      l10n.t(L10nKey.settingsBudgetChatLimit),
      color: theme.inkSecondary,
    ),
    const SizedBox(height: 6),
    LayoutBuilder(
      builder: (_, constraints) => Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: limitInvalid
            ? WrapCrossAlignment.start
            : WrapCrossAlignment.center,
        children: [
          SizedBox(
            width: math.min(
              constraints.maxWidth,
              hasActiveLimit ? 112.0 : 164.0,
            ),
            child: QuillInput(
              controller: limitController,
              focusNode: limitFocusNode,
              placeholder: l10n.t(L10nKey.placeholderAmountUsd),
              semanticsLabel: l10n.t(L10nKey.settingsBudgetChatLimit),
              errorText: limitInvalid
                  ? l10n.t(L10nKey.settingsBudgetInvalidAmount)
                  : null,
              maxLines: 1,
              compact: true,
              submitOnEnter: false,
              onChanged: (_) => onLimitChanged(),
              onSubmitted: onApplyLimit,
            ),
          ),
          EngravedButton(
            label: l10n.t(L10nKey.settingsBudgetApplyAmount),
            compact: true,
            onPressed: onApplyLimit,
          ),
          if (hasActiveLimit)
            EngravedButton(
              label: l10n.t(L10nKey.settingsProfileAvatarClear),
              compact: true,
              onPressed: onRemoveLimit,
            ),
        ],
      ),
    ),
  ],
);

Widget _buildUsageSummaryCard(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  int input,
  int output,
  int costMicros,
) => FolioSurface(
  tone: FolioTone.canvas,
  padding: const EdgeInsetsDirectional.all(10),
  borderRadius: 9,
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 2,
    children: [
      InkText.caption(
        l10n.t(L10nKey.chatTokensMeta, {'input': input, 'output': output}),
        color: theme.inkSecondary,
        tabularFigures: true,
      ),
      if (costMicros > 0)
        InkText.label(
          formatLocalizedUsd(l10n, costMicros),
          color: theme.accentBrass,
          tabularFigures: true,
        ),
    ],
  ),
);

/// Maintenance and export actions grouped inside the collapsible `Conversation actions` disclosure.
Widget buildInspectorActions(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) {
  final canMutate =
      !controller.isStreaming && controller.visibleBranchNodes.isNotEmpty;
  Widget act(L10nKey k, BistreUiIcon icon, VoidCallback? fn, [Color? color]) =>
      EngravedButton(
        label: l10n.t(k),
        compact: true,
        leading: icon.glyph(13, color ?? theme.inkPrimary),
        onPressed: fn,
      );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 8,
    children: [
      act(
        L10nKey.chatCompactAction,
        BistreUiIcon.document,
        !controller.isStreaming && controller.visibleBranchNodes.length > 4
            ? () => unawaited(controller.compactActiveThread())
            : null,
        theme.inkSecondary,
      ),
      act(
        L10nKey.chatInspectorSummarizeNewChat,
        BistreUiIcon.newChat,
        canMutate ? () => unawaited(controller.summarizeIntoNewChat()) : null,
        theme.inkSecondary,
      ),
      InkText.caption(
        l10n.t(L10nKey.chatInspectorExportSection),
        isHeader: true,
      ),
      for (final fmt in ChatExportFormat.values)
        act(fmt.inspectorKey, fmt.icon, () => fmt.run(l10n, controller)),
      BistreTwoPressConfirmButton.labeled(
        key: ValueKey<String?>(controller.activeThread?.id),
        label: l10n.t(L10nKey.chatInspectorClearMessages),
        confirmLabel: l10n.t(L10nKey.chatInspectorClearConfirm),
        icon: BistreUiIcon.trash,
        iconSize: 13,
        enabled: canMutate,
        onConfirmed: () => unawaited(controller.clearActiveMessages()),
      ),
    ],
  );
}

/// Project assignment dropdown shown in [ChatInspectorDrawer].
Widget buildInspectorProjectDropdown(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  EngineThread thread,
) {
  final selectedId = ctrl.projectOf(thread)?.id ?? '';
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 6,
    children: [
      InkText.caption(l10n.t(L10nKey.chatInspectorProject), isHeader: true),
      BistreDropdown<String>(
        options: [
          BistreDropdownOption(
            value: '',
            label: l10n.t(L10nKey.chatInspectorNoProject),
          ),
          for (final p in ctrl.projects)
            BistreDropdownOption(
              value: p.id,
              label: p.name,
              leading: BistreUiIcon.folder.glyph(
                13,
                selectedId == p.id ? theme.accentBrass : theme.inkMuted,
              ),
            ),
        ],
        selected: selectedId,
        semanticsLabel: l10n.t(L10nKey.chatInspectorProject),
        alignStart: true,
        expand: true,
        minMenuWidth: 240,
        onSelected: (id) => unawaited(
          ctrl.moveThreadToProject(thread.id, id.isEmpty ? null : id),
        ),
      ),
    ],
  );
}
