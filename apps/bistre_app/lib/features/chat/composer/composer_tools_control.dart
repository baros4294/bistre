import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/agent/mcp_env_editor.dart' show updateMcpServerConfig;
import '../../settings/agent/mcp_permission_helpers.dart'
    show cachedMcpToolsFor;
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import 'composer_phone_controls.dart';
import 'composer_popover_anchor.dart';

/// Iconic composer Tools / Agent Mode control opening an above-anchor popover for
/// execution controls (mode, tool access, web search, and MCP server toggles).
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
    final hasActiveMcp = !toolsOff && ctrl.mcpServers.any((s) => s.enabled);
    final active =
        isPlan ||
        hasActiveMcp ||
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
        // 4. Configured MCP servers quick picker (vertical, fuzzy-searchable)
        if (ctrl.mcpServers.isNotEmpty) ...[
          ...div,
          _ComposerMcpServersSection(controller: ctrl, toolsOff: toolsOff),
        ],
      ]),
    );
  }
}

class _ComposerMcpServersSection extends StatefulWidget {
  const _ComposerMcpServersSection({
    required this.controller,
    required this.toolsOff,
  });

  final FolioController controller;
  final bool toolsOff;

  @override
  State<_ComposerMcpServersSection> createState() =>
      _ComposerMcpServersSectionState();
}

class _ComposerMcpServersSectionState
    extends State<_ComposerMcpServersSection> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Widget _buildServerRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineMcpServerConfig srv,
  ) {
    final ctrl = widget.controller;
    final toolCount = cachedMcpToolsFor(ctrl, srv.id).length;
    final active = srv.enabled && !widget.toolsOff;
    return BistreSpacing.xy(0, 4).pad(
      LabelControlLayout(
        gap: 8,
        stackGap: 4,
        label: bistreRow(
          [
            bistreDot(active ? theme.statusOk : theme.inkMuted, 6),
            bistreColumn([
              InkText.caption(
                srv.name,
                color: active ? theme.inkPrimary : theme.inkMuted,
                fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                singleLine: true,
              ),
              if (toolCount > 0)
                InkText.caption(
                  l10n.t(L10nKey.settingsAgentMcpToolsCount, {
                    'count': toolCount,
                  }),
                  color: theme.inkMuted,
                  singleLine: true,
                  tabularFigures: true,
                ),
            ], start: true).exp,
          ],
          spacing: 8,
          max: true,
        ),
        control: BistreSwitch(
          key: ValueKey<String>('composer_mcp_toggle_${srv.id}'),
          value: srv.enabled,
          semanticsLabel: srv.name,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: (on) => unawaited(
            updateMcpServerConfig(ctrl, srv.copyWith(enabled: on), quiet: true),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final servers = ctrl.mcpServers;
    final enabledCount = servers.where((s) => s.enabled).length;
    final filtered = _query.trim().isEmpty
        ? servers
        : FuzzySearchIndex<EngineMcpServerConfig>(
            servers,
            fieldsOf: (s) => <String>[
              s.name,
              s.transport,
              ...cachedMcpToolsFor(ctrl, s.id),
            ],
          ).search(_query);

    return bistreColumn([
      bistreRow([
        BistreUiIcon.mcpPlug.glyph(12, theme.inkSecondary),
        const SizedBox(width: 6),
        InkText.caption(
          l10n.t(L10nKey.settingsSubtabAgentMcp),
          color: theme.inkSecondary,
          isHeader: true,
        ).exp,
        InkText.caption(
          '$enabledCount / ${servers.length}',
          key: const Key('composer_mcp_count'),
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
      ], max: true),
      if (servers.length > 4)
        EaseDecoration(
          decoration: bistreBox(
            color: theme.bgSurface,
            radius: BistreRadius.control,
            borderColor: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
          ),
          child: BistreSpacing.xy(8, 4).pad(
            bistreRow([
              BistreUiIcon.search.glyph(12, theme.inkSecondary),
              const SizedBox(width: 6),
              QuillInput(
                key: const Key('composer_mcp_search'),
                controller: _searchCtrl,
                focusNode: _searchFocus,
                placeholder: l10n.t(L10nKey.settingsAgentMcpSearchServers),
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpSearchServers),
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onSubmitted: () {},
                onChanged: (v) => setState(() => _query = v),
              ).exp,
              if (_query.isNotEmpty)
                bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  () {
                    _searchCtrl.clear();
                    setState(() => _query = '');
                  },
                  size: 11,
                  dimension: 20,
                ),
            ], max: true),
          ),
        ),
      if (filtered.isEmpty)
        BistreLiveStatus.text(
          l10n.t(L10nKey.commonNoMatches),
          color: theme.inkMuted,
          padding: BistreSpacing.xy(2, 6),
          debounce: BistreLiveStatus.defaultDebounce,
        )
      else if (filtered.length > 5)
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 196),
          child: ListView.separated(
            key: const Key('composer_mcp_list'),
            padding: EdgeInsets.zero,
            itemCount: filtered.length,
            separatorBuilder: (_, _) => const FolioDivider(),
            itemBuilder: (_, index) =>
                _buildServerRow(theme, l10n, filtered[index]),
          ),
        )
      else
        bistreColumn([
          for (var i = 0; i < filtered.length; i++) ...[
            if (i > 0) const FolioDivider(),
            _buildServerRow(theme, l10n, filtered[i]),
          ],
        ]),
    ], spacing: 6);
  }
}
