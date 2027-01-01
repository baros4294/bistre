import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

part 'composer_mcp_section.dart';

/// Whether any composer tool setting (Plan mode, active MCP, web search, or assistant
/// tool overrides) is currently active.
bool isComposerToolsActive(FolioController ctrl) {
  final asst = ctrl.assistantCatalogController;
  final toolsOn = asst.effectiveTrustPreset != 'off';
  return ctrl.activeThreadMode == 'plan' ||
      asst.activeAssistantHasToolOverrides ||
      (toolsOn &&
          (asst.effectiveWebSearchEndpoint.isNotEmpty ||
              ctrl.mcpServers.any((s) => s.enabled)));
}

/// Composer Tools / Agent Mode panel rendered inside the `+` popover sub-view for
/// execution controls (mode, tool access, web search, and MCP server toggles).
class ComposerToolsPanel extends StatelessWidget {
  const ComposerToolsPanel({
    super.key,
    required this.controller,
    required this.onDismiss,
    this.onBack,
  });

  final FolioController controller;
  final VoidCallback onDismiss;
  final VoidCallback? onBack;

  static final _div = BistreSpacing.symV(6).pad(const FolioDivider());

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => DecoratedBox(
    decoration: folioRecessedWellDecoration(
      theme,
      radius: BistreRadius.card,
      fill: folioRecessedFill(theme, host: theme.bgElevated),
      borderColor: folioBorderColor(theme),
    ),
    child: BistreSpacing.xy(10, 6).pad(
      bistreRow(
        [
          if (onBack != null)
            BistreIconButton(
              key: const Key('composer_tools_back'),
              icon: BistreUiIcon.arrowBack,
              size: 13,
              dimension: 28,
              semanticsLabel: l10n.t(L10nKey.chatContextBack),
              onPressed: onBack,
            ),
          BistrePanelHeader(
            title: l10n.t(L10nKey.chatToolsTitle),
            trailing: folioBrassMedallion(
              theme,
              size: 30,
              child: BistreIconButton(
                key: const Key('composer_tools_settings'),
                icon: BistreUiIcon.settings,
                size: 13,
                dimension: 26,
                color: theme.reducedEffects
                    ? theme.inkPrimary
                    : (theme.isDark
                          ? const Color(0xFFFFF5E2)
                          : const Color(0xFF3A1E0A)),
                semanticsLabel: l10n.t(L10nKey.settingsTitle),
                onPressed: () {
                  onDismiss();
                  controller.settingsController.openSettings(SettingsTab.agent);
                },
              ),
            ),
          ).exp,
        ],
        spacing: 4,
        max: true,
      ),
    ),
  );

  Widget _buildWebSearchRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool toolsOff,
  ) {
    final tr = l10n.t;
    final webSearch =
        controller.assistantCatalogController.effectiveWebSearchEndpoint;
    final webAccent = !toolsOff && webSearch.isNotEmpty
        ? theme.statusOk
        : theme.inkMuted;
    final webDetail = webSearch.isEmpty
        ? null
        : toolsOff
        ? tr(L10nKey.chatToolsPausedByTrustOff)
        : (webSearch == 'auto' || webSearch == 'duckduckgo')
        ? tr(L10nKey.settingsAgentWebFree)
        : webSearch.replaceFirst('searxng:', '');
    return LabelControlLayout(
      gap: 6,
      stackGap: 6,
      label: bistreRow(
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
      control: BistreSwitch(
        value: webSearch.isNotEmpty,
        semanticsLabel: tr(L10nKey.chatToolsWebSearch),
        reduceMotionOverride: controller.reduceMotionOverride,
        onChanged: (on) => unawaited(
          controller.assistantCatalogController.setEffectiveWebSearchEndpoint(
            on ? 'auto' : '',
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = controller;
    final asstCtrl = ctrl.assistantCatalogController;
    final effectivePreset = asstCtrl.effectiveTrustPreset;
    final toolsOff = effectivePreset == 'off';
    final asst = ctrl.activeAssistant;
    Widget cap(L10nKey k) =>
        InkText.caption(tr(k), color: theme.inkSecondary, isHeader: true);

    return bistreColumn([
      _buildHeader(theme, l10n),
      _div,
      if (ctrl.activeThread != null) ...[
        cap(L10nKey.chatModeHeading),
        const SizedBox(height: 6),
        BistreSegmentedControl<String>(
          key: const ValueKey('composer_mode_segmented'),
          expand: true,
          walnutTrack: true,
          semanticsLabel: tr(L10nKey.chatModeHeading),
          selected: ctrl.activeThreadMode == 'plan' ? 'plan' : 'act',
          onSelected: (m) =>
              unawaited(ctrl.threadController.setActiveThreadMode(m)),
          options: [
            BistreSegmentedOption(value: 'act', label: tr(L10nKey.modeAct)),
            BistreSegmentedOption(value: 'plan', label: tr(L10nKey.modePlan)),
          ],
        ),
        _div,
      ],
      LabelControlLayout(
        gap: 8,
        stackGap: 6,
        label: cap(L10nKey.settingsTrustPresetHeading),
        control: BistreDropdown(
          key: const ValueKey('composer_tool_access_dropdown'),
          semanticsLabel: tr(L10nKey.settingsTrustPresetHeading),
          pill: true,
          selected: normalizeTrustPreset(effectivePreset),
          onSelected: (v) => unawaited(asstCtrl.setEffectiveTrustPreset(v)),
          options: trustPresetOptions(l10n),
        ),
      ),
      if (asstCtrl.activeAssistantHasToolOverrides && asst != null) ...[
        const SizedBox(height: 6),
        LabelControlLayout(
          gap: 8,
          stackGap: 6,
          label: InkText.caption(
            tr(L10nKey.chatToolsAssistantOverrideBadge, {
              'assistant': asst.name,
            }),
            color: theme.accentBrass,
          ),
          control: EngravedButton(
            label: tr(L10nKey.chatToolsResetToGlobal),
            compact: true,
            onPressed: () => unawaited(
              asstCtrl.saveAssistantTools(asst.id, AssistantToolConfig.empty),
            ),
          ),
        ),
      ],
      _div,
      _buildWebSearchRow(theme, l10n, toolsOff),
      if (ctrl.mcpServers.isNotEmpty) ...[
        _div,
        ComposerMcpServersSection(controller: ctrl, toolsOff: toolsOff),
      ],
    ]);
  }
}
