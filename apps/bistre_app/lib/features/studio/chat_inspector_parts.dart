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

/// Slider row inside [ChatInspectorDrawer] supporting local preview (`onChanged`)
/// and single-shot commit (`onChangeEnd`).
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
        InkText.caption(displayValue, color: theme.accentBrass),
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

/// Collapsible disclosure section inside [ChatInspectorDrawer] with an optional
/// trailing brass badge (e.g. active custom override count).
Widget buildInspectorDisclosureSection(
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
            children: [
              InkText.label(
                label,
                color: theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ).exp,
              if (badge != null) ...[
                const SizedBox(width: 8),
                InkText.caption(badge, color: theme.accentBrass, maxLines: 1),
              ],
              const SizedBox(width: 6),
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

Widget _inspectorUsageReadout(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  int totalInputTokens,
  int totalOutputTokens,
  int totalCostMicros,
) => FolioSurface(
  tone: FolioTone.canvas,
  padding: const EdgeInsetsDirectional.all(10),
  borderRadius: 9,
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 2,
    children: [
      InkText.caption(
        l10n.t(L10nKey.chatTokensMeta, {
          'input': totalInputTokens,
          'output': totalOutputTokens,
        }),
        color: theme.inkSecondary,
      ),
      if (totalCostMicros > 0)
        InkText.label(
          formatLocalizedUsd(l10n, totalCostMicros),
          color: theme.accentBrass,
        ),
    ],
  ),
);

/// Token/cost readout and per-chat USD spending limit editor inside
/// [ChatInspectorDrawer].
Widget buildInspectorUsageSpendSection(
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
}) {
  final hasUsage = totalInputTokens > 0 || totalOutputTokens > 0;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText.caption(
        l10n.t(L10nKey.chatInspectorUsageSpendLimit),
        isHeader: true,
      ),
      if (hasUsage) ...[
        const SizedBox(height: 8),
        _inspectorUsageReadout(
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
        builder: (context, constraints) => Wrap(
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
}

/// Maintenance and export actions grouped inside the collapsible
/// `Conversation actions` disclosure in [ChatInspectorDrawer].
Widget buildInspectorActionsSection(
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
        leading: BistreIcon(icon, size: 13, color: color),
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
      InkText.caption(l10n.t(L10nKey.chatInspectorExportSection)),
      for (final fmt in ChatExportFormat.values)
        act(fmt.inspectorKey, fmt.icon, () => fmt.run(l10n, controller)),
      // Clearing cannot be undone: the first press asks, the second clears.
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
  final options = <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: '',
      label: l10n.t(L10nKey.chatInspectorNoProject),
    ),
    for (final p in ctrl.projects)
      BistreDropdownOption<String>(
        value: p.id,
        label: p.name,
        leading: BistreUiIcon.folder.glyph(
          13,
          selectedId == p.id ? theme.accentBrass : theme.inkMuted,
        ),
      ),
  ];
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText.caption(l10n.t(L10nKey.chatInspectorProject), isHeader: true),
      const SizedBox(height: 6),
      BistreDropdown<String>(
        options: options,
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
