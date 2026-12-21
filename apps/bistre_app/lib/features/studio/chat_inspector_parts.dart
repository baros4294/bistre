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
import '../shell/controller/folio_controller.dart';

/// Slider row inside [ChatInspectorDrawer] supporting local preview (`onChanged`)
/// and single-shot commit (`onChangeEnd`).
class InspectorSliderRow extends StatelessWidget {
  const InspectorSliderRow({
    super.key,
    required this.label,
    required this.displayValue,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.unset,
    required this.unsetLabel,
    required this.onChanged,
    this.onChangeEnd,
  });

  final String label;
  final String displayValue;
  final double value;
  final double min;
  final double max;
  final double step;
  final bool unset;
  final String unsetLabel;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: InkText(
                label,
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
              ),
            ),
            InkText(
              displayValue,
              role: InkTextRole.captionMeta,
              color: theme.accentBrass,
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
  }
}

/// Collapsible disclosure section inside [ChatInspectorDrawer] with an optional
/// trailing brass badge (e.g. active custom override count).
class InspectorDisclosureSection extends StatelessWidget {
  const InspectorDisclosureSection({
    super.key,
    required this.label,
    required this.open,
    required this.reduceMotionOverride,
    required this.onToggle,
    required this.child,
    this.badge,
  });

  final String label;
  final bool open;
  final bool reduceMotionOverride;
  final VoidCallback onToggle;
  final Widget child;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BistreInteractive(
          semanticsLabel: label,
          expanded: open,
          onTap: onToggle,
          builder: (_, hovered, _) => DecoratedBox(
            decoration: BoxDecoration(
              color: hovered ? theme.hoverTint : null,
              borderRadius: BistreRadius.control,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 4,
                vertical: 8,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkText(
                      label,
                      role: InkTextRole.labelStrong,
                      color: theme.inkPrimary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (badge != null) ...[
                    const SizedBox(width: 8),
                    InkText(
                      badge!,
                      role: InkTextRole.captionMeta,
                      color: theme.accentBrass,
                      maxLines: 1,
                    ),
                  ],
                  const SizedBox(width: 6),
                  BistreIcon(
                    open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
                    size: 12,
                    color: theme.inkMuted,
                  ),
                ],
              ),
            ),
          ),
        ),
        DisclosureReveal(
          open: open,
          reduceMotionOverride: reduceMotionOverride,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(top: 10, bottom: 6),
            child: child,
          ),
        ),
      ],
    );
  }
}

/// Token/cost readout and per-chat USD spending limit editor inside
/// [ChatInspectorDrawer].
class InspectorUsageSpendSection extends StatelessWidget {
  const InspectorUsageSpendSection({
    super.key,
    required this.totalInputTokens,
    required this.totalOutputTokens,
    required this.totalCostMicros,
    required this.limitController,
    required this.limitFocusNode,
    required this.hasActiveLimit,
    required this.limitInvalid,
    required this.onLimitChanged,
    required this.onApplyLimit,
    required this.onRemoveLimit,
  });

  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCostMicros;
  final TextEditingController limitController;
  final FocusNode limitFocusNode;
  final bool hasActiveLimit;
  final bool limitInvalid;
  final VoidCallback onLimitChanged;
  final VoidCallback onApplyLimit;
  final VoidCallback onRemoveLimit;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasUsage = totalInputTokens > 0 || totalOutputTokens > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.chatInspectorUsageSpendLimit),
          role: InkTextRole.captionMeta,
          isHeader: true,
        ),
        if (hasUsage) ...[
          const SizedBox(height: 8),
          _buildUsageReadout(theme, l10n),
        ],
        const SizedBox(height: 10),
        InkText(
          l10n.t(L10nKey.settingsBudgetChatLimit),
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: 6),
        _buildLimitInput(l10n),
      ],
    );
  }

  Widget _buildUsageReadout(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => FolioSurface(
    tone: FolioTone.canvas,
    padding: const EdgeInsetsDirectional.all(10),
    borderRadius: 9,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkText(
          l10n.t(L10nKey.chatTokensMeta, <String, Object?>{
            'input': totalInputTokens,
            'output': totalOutputTokens,
          }),
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
        ),
        if (totalCostMicros > 0) ...[
          const SizedBox(height: 2),
          InkText(
            formatMicrosUsd(
              totalCostMicros,
              showSubCent: true,
              isolateLtr: l10n.textDirection == TextDirection.rtl,
            ),
            role: InkTextRole.labelStrong,
            color: theme.accentBrass,
          ),
        ],
      ],
    ),
  );

  Widget _buildLimitInput(BistreLocalizationController l10n) => LayoutBuilder(
    builder: (context, constraints) {
      final fieldWidth = math.min(
        constraints.maxWidth,
        hasActiveLimit ? 112.0 : 164.0,
      );
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: limitInvalid
            ? WrapCrossAlignment.start
            : WrapCrossAlignment.center,
        children: [
          SizedBox(
            width: fieldWidth,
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
      );
    },
  );
}

/// Maintenance and export actions grouped inside the collapsible
/// `Conversation actions` disclosure in [ChatInspectorDrawer].
class InspectorActionsSection extends StatelessWidget {
  const InspectorActionsSection({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasNodes = controller.visibleBranchNodes.isNotEmpty;
    final canMutate = !controller.isStreaming && hasNodes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.chatCompactAction),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.document,
            size: 13,
            color: theme.inkSecondary,
          ),
          onPressed:
              !controller.isStreaming &&
                  controller.visibleBranchNodes.length > 4
              ? () => unawaited(controller.compactActiveThread())
              : null,
        ),
        const SizedBox(height: 8),
        EngravedButton(
          label: l10n.t(L10nKey.chatInspectorSummarizeNewChat),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.newChat,
            size: 13,
            color: theme.inkSecondary,
          ),
          onPressed: canMutate
              ? () => unawaited(controller.summarizeIntoNewChat())
              : null,
        ),
        const SizedBox(height: 12),
        InkText(
          l10n.t(L10nKey.chatInspectorExportSection),
          role: InkTextRole.captionMeta,
        ),
        const SizedBox(height: 8),
        _exportBtn(
          l10n,
          'markdown',
          L10nKey.chatInspectorExportMd,
          BistreUiIcon.exportIcon,
        ),
        const SizedBox(height: 8),
        _exportBtn(
          l10n,
          'json',
          L10nKey.chatInspectorExportJson,
          BistreUiIcon.code,
        ),
        const SizedBox(height: 12),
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

  Widget _exportBtn(
    BistreLocalizationController l10n,
    String format,
    L10nKey key,
    BistreUiIcon icon,
  ) => EngravedButton(
    label: l10n.t(key),
    compact: true,
    leading: BistreIcon(icon, size: 13),
    onPressed: () => unawaited(
      controller.exportActiveThreadToFileOrClipboard(
        format,
        saveTitle: l10n.t(key),
      ),
    ),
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
        leading: BistreIcon(
          BistreUiIcon.folder,
          size: 13,
          color: selectedId == p.id ? theme.accentBrass : theme.inkMuted,
        ),
      ),
  ];
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText(
        l10n.t(L10nKey.chatInspectorProject),
        role: InkTextRole.captionMeta,
        isHeader: true,
      ),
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
