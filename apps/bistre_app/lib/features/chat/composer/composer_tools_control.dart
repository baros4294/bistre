import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import 'composer_phone_controls.dart';
import 'composer_popover_anchor.dart';

/// Iconic composer Tools / Agent Mode control opening an above-anchor popover for
/// execution controls (mode, tool access, and web search).
class ComposerToolsControl extends StatefulWidget {
  const ComposerToolsControl({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final FolioController controller;
  final bool compact;

  @override
  State<ComposerToolsControl> createState() => _ComposerToolsControlState();
}

class _ComposerToolsControlState extends State<ComposerToolsControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller,
        toolsOff =
            ctrl.assistantCatalogController.effectiveTrustPreset == 'off',
        isPlan = ctrl.activeThreadMode == 'plan',
        baseLabel = l10n.t(L10nKey.chatToolsButton),
        semanticsLabel = isPlan
            ? '$baseLabel (${l10n.t(L10nKey.modePlan)})'
            : baseLabel;
    final active =
        isPlan ||
        (!toolsOff &&
            ctrl
                .assistantCatalogController
                .effectiveWebSearchEndpoint
                .isNotEmpty) ||
        ctrl.assistantCatalogController.activeAssistantHasToolOverrides;

    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => ComposerGhostChip(
        label: '',
        semanticsLabel: semanticsLabel,
        active: active || isOpen,
        expanded: isOpen,
        leading: bistreRow([
          if (isPlan)
            Container(
              width: 3,
              height: 12,
              decoration: BoxDecoration(
                color: theme.accentBrass,
                borderRadius: BistreRadius.full,
              ),
            ),
          BistreUiIcon.terminal.glyph(
            15,
            active || isOpen ? theme.accentBrass : theme.inkSecondary,
          ),
          if (active && !isPlan) bistreDot(theme.accentBrass, 6),
        ], spacing: 5),
        onPressed: _popover.toggle,
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        tr = l10n.t,
        ctrl = widget.controller,
        effectivePreset = ctrl.assistantCatalogController.effectiveTrustPreset,
        toolsOff = effectivePreset == 'off',
        webSearch = ctrl.assistantCatalogController.effectiveWebSearchEndpoint,
        webAccent = !toolsOff && webSearch.isNotEmpty
            ? theme.statusOk
            : theme.inkMuted,
        webDetail = webSearch.isEmpty
            ? null
            : toolsOff
            ? tr(L10nKey.chatToolsPausedByTrustOff)
            : webSearch == 'auto' || webSearch == 'duckduckgo'
            ? tr(L10nKey.settingsAgentWebFree)
            : webSearch.replaceFirst('searxng:', ''),
        asst = ctrl.activeAssistant;

    final maxH = (MediaQuery.sizeOf(context).height * 0.72).clamp(240.0, 560.0);
    const div = [SizedBox(height: 8), FolioDivider(), SizedBox(height: 8)];
    Widget row(Widget a, Widget b, {double gap = 8}) =>
        LabelControlLayout(label: a, control: b, gap: gap, stackGap: 6);
    Widget cap(L10nKey k, {Color? color, bool header = false}) =>
        InkText.caption(tr(k), color: color, isHeader: header);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(this.context),
      link: _link,
      onDismiss: _popover.hide,
      preferredWidth: 320,
      minWidth: 280,
      preferredMaxHeight: maxH,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      scrollable: true,
      child: bistreColumn([
        BistrePanelHeader(
          title: tr(L10nKey.chatToolsTitle),
          trailing: BistreIconButton(
            icon: BistreUiIcon.settings,
            size: 13,
            dimension: 28,
            semanticsLabel: tr(L10nKey.settingsTitle),
            onPressed: () {
              _popover.hide();
              ctrl.openSettings(SettingsTab.agent);
            },
          ),
        ),
        ...div,
        // 1. Conversation mode (Act | Plan)
        if (ctrl.activeThread != null) ...[
          cap(L10nKey.chatModeHeading, color: theme.inkSecondary, header: true),
          const SizedBox(height: 6),
          BistreSegmentedControl<String>(
            key: const ValueKey('composer_mode_segmented'),
            expand: true,
            semanticsLabel: tr(L10nKey.chatModeHeading),
            selected: ctrl.activeThreadMode == 'plan' ? 'plan' : 'act',
            onSelected: (m) =>
                unawaited(ctrl.threadController.setActiveThreadMode(m)),
            options: [
              for (final (v, k) in const [
                ('act', L10nKey.modeAct),
                ('plan', L10nKey.modePlan),
              ])
                BistreSegmentedOption<String>(value: v, label: tr(k)),
            ],
          ),
          ...div,
        ],
        // 2. Tool access quick switch (No tools / Ask / Balanced / Allow all)
        row(
          cap(
            L10nKey.settingsTrustPresetHeading,
            color: theme.inkSecondary,
            header: true,
          ),
          BistreDropdown(
            key: const ValueKey('composer_tool_access_dropdown'),
            semanticsLabel: tr(L10nKey.settingsTrustPresetHeading),
            selected: normalizeTrustPreset(effectivePreset),
            onSelected: (v) => unawaited(
              ctrl.assistantCatalogController.setEffectiveTrustPreset(v),
            ),
            options: trustPresetOptions(l10n),
          ),
        ),
        if (ctrl.assistantCatalogController.activeAssistantHasToolOverrides &&
            asst != null) ...[
          const SizedBox(height: 6),
          row(
            InkText.caption(
              tr(L10nKey.chatToolsAssistantOverrideBadge, {
                'assistant': asst.name,
              }),
              color: theme.accentBrass,
            ),
            EngravedButton(
              label: tr(L10nKey.chatToolsResetToGlobal),
              compact: true,
              onPressed: () => unawaited(
                ctrl.assistantCatalogController.saveAssistantTools(
                  asst.id,
                  AssistantToolConfig.empty,
                ),
              ),
            ),
          ),
        ],
        ...div,
        // 3. Web search toggle (keyless Free default or configured endpoint)
        row(
          bistreRow(
            [
              BistreIcon(BistreUiIcon.globe, size: 13, color: webAccent),
              bistreColumn(
                [
                  InkText.caption(
                    tr(L10nKey.chatToolsWebSearch),
                    color: toolsOff ? theme.inkMuted : theme.inkPrimary,
                    singleLine: true,
                  ),
                  if (webDetail != null)
                    OwnDirection(
                      text: webDetail,
                      child: InkText.caption(
                        webDetail,
                        color: webAccent,
                        singleLine: true,
                      ),
                    ),
                ],
                max: true,
                start: true,
              ).exp,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
          BistreSwitch(
            value: webSearch.isNotEmpty,
            semanticsLabel: tr(L10nKey.chatToolsWebSearch),
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (on) => unawaited(
              ctrl.assistantCatalogController.setEffectiveWebSearchEndpoint(
                on ? 'auto' : '',
              ),
            ),
          ),
          gap: 6,
        ),
      ]),
    );
  }
}
