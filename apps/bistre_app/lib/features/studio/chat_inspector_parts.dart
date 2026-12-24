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
    Semantics(
      header: true,
      child: BistreInteractive(
        semanticsLabel: badge != null ? '$label, $badge' : label,
        expanded: open,
        onTap: onToggle,
        builder: (_, hovered, _) => bistrePanel(
          hovered ? theme.hoverTint : null,
          radius: BistreRadius.control,
          padding: BistreSpacing.xy(4, 8),
          child: Row(
            spacing: 6,
            children: [
              InkText.label(
                label,
                color: theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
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

Widget _buildUsageReadout(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  (int, int, int) u,
) => FolioSurface(
  tone: FolioTone.canvas,
  padding: const EdgeInsetsDirectional.all(10),
  borderRadius: BistreRadius.r8,
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 2,
    children: [
      InkText.caption(
        l10n.t(L10nKey.chatTokensMeta, {'input': u.$1, 'output': u.$2}),
        color: theme.inkSecondary,
        tabularFigures: true,
      ),
      if (u.$3 > 0)
        InkText.label(
          formatLocalizedUsd(l10n, u.$3),
          color: theme.accentBrass,
          tabularFigures: true,
        ),
    ],
  ),
);

/// Token/cost readout and per-chat USD spending limit editor inside [ChatInspectorDrawer].
Widget buildInspectorUsageSpend(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  (int, int, int) usage,
  TextEditingController limitCtrl,
  FocusNode limitFocus, {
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
    if (usage.$1 > 0 || usage.$2 > 0) ...[
      const SizedBox(height: 8),
      _buildUsageReadout(theme, l10n, usage),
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
              controller: limitCtrl,
              focusNode: limitFocus,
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

/// Maintenance actions grouped inside the collapsible `Conversation actions` disclosure.
Widget buildInspectorActions(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) {
  final canMutate =
      !controller.isStreaming && controller.visibleBranchNodes.isNotEmpty;
  Widget act(L10nKey k, BistreUiIcon icon, VoidCallback? fn) => EngravedButton(
    label: l10n.t(k),
    compact: true,
    leading: icon.glyph(13, theme.inkSecondary),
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
      ),
      act(
        L10nKey.chatInspectorSummarizeNewChat,
        BistreUiIcon.newChat,
        canMutate ? () => unawaited(controller.summarizeIntoNewChat()) : null,
      ),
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

/// Per-chat reply prefill input and Persistent continuation switch inside [ChatInspectorDrawer].
Widget buildInspectorReplyBehavior(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  TextEditingController prefillCtrl,
  FocusNode prefillFocus, {
  required bool hasThread,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    InkText.caption(
      l10n.t(L10nKey.chatToolsPrefillLabel),
      color: theme.inkSecondary,
    ),
    const SizedBox(height: 6),
    QuillInput(
      controller: prefillCtrl,
      focusNode: prefillFocus,
      placeholder: l10n.t(L10nKey.chatToolsPrefillPlaceholder),
      semanticsLabel: l10n.t(L10nKey.chatToolsPrefillLabel),
      maxLines: 2,
      compact: true,
      submitOnEnter: false,
      onSubmitted: () {},
      onChanged: ctrl.setReplyPrefill,
    ),
    if (hasThread) ...[
      const SizedBox(height: 12),
      Row(
        spacing: 8,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 2,
            children: [
              InkText.caption(
                l10n.t(L10nKey.chatPersistentMode),
                color: theme.inkPrimary,
              ),
              InkText.caption(l10n.t(L10nKey.chatPersistentModeHint)),
            ],
          ).exp,
          BistreSwitch(
            value: ctrl.isPersistentMode,
            semanticsLabel: l10n.t(L10nKey.chatPersistentMode),
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => unawaited(ctrl.setThreadPersistentMode(v)),
          ),
        ],
      ),
    ],
  ],
);
