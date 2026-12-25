import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/model_picker_popover.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import 'composer_phone_controls.dart';

L10nKey trustPresetDescriptionKey(String preset) => switch (preset) {
  'off' => L10nKey.settingsTrustDescOff,
  'strict' ||
  'parchment' ||
  'parchment_safe' => L10nKey.settingsTrustDescStrict,
  'unchained_sandbox' => L10nKey.settingsTrustDescSandbox,
  _ => L10nKey.settingsTrustDescGuided,
};

/// Composer `Tools` chip opening an above-anchor popover for execution controls
/// (mode, tool access, and web search).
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
        toolsOff = ctrl.effectiveTrustPreset == 'off',
        label = l10n.t(L10nKey.chatToolsButton);
    final active =
        ctrl.activeThreadMode == 'plan' ||
        (!toolsOff && ctrl.effectiveWebSearchEndpoint.isNotEmpty) ||
        ctrl.activeAssistantHasToolOverrides;

    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => ComposerGhostChip(
        label: widget.compact ? '' : label,
        semanticsLabel: label,
        active: active,
        expanded: isOpen,
        leading: bistreRow([
          BistreUiIcon.terminal.glyph(
            14,
            active ? theme.accentBrass : theme.inkSecondary,
          ),
          if (active) bistreDot(theme.accentBrass, 6),
        ], spacing: 4),
        onPressed: _popover.toggle,
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        tr = l10n.t,
        ctrl = widget.controller,
        effectivePreset = ctrl.effectiveTrustPreset,
        toolsOff = effectivePreset == 'off',
        webSearch = ctrl.effectiveWebSearchEndpoint,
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
        Row(spacing: gap, children: [a.exp, b]);
    Widget cap(L10nKey k, {Color? color, bool header = false}) =>
        InkText.caption(tr(k), color: color, isHeader: header);
    return BistreAnchoredPopover(
      anchorContext: this.context,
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
            onSelected: (m) => unawaited(ctrl.setActiveThreadMode(m)),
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
            onSelected: (v) => unawaited(ctrl.setEffectiveTrustPreset(v)),
            options: trustPresetOptions(l10n),
          ),
        ),
        if (ctrl.activeAssistantHasToolOverrides && asst != null) ...[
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
                ctrl.saveAssistantTools(asst.id, AssistantToolConfig.empty),
              ),
            ),
          ),
        ],
        const SizedBox(height: 5),
        cap(trustPresetDescriptionKey(effectivePreset)),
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
            onChanged: (on) =>
                unawaited(ctrl.setEffectiveWebSearchEndpoint(on ? 'auto' : '')),
          ),
          gap: 6,
        ),
      ]),
    );
  }
}

/// Ergonomic composer model switcher displaying the active single-line model name and a
/// subtle trailing chevron, with full provider context in its hover tooltip, accessibility
/// label, and [ModelPickerPopover].
class ComposerModelControl extends StatefulWidget {
  const ComposerModelControl({
    super.key,
    required this.controller,
    this.compact = false,
    this.alignStart = false,
    this.maxWidth,
  });

  final FolioController controller;
  final bool compact, alignStart;
  final double? maxWidth;

  @override
  State<ComposerModelControl> createState() => _ComposerModelControlState();
}

class _ComposerModelControlState extends State<ComposerModelControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final GlobalKey _anchorKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller, prov = ctrl.activeProvider;
    if (!ctrl.hasConfiguredProvider || prov == null) {
      return const SizedBox.shrink();
    }
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final model = ctrl.activeProviderModelDisplay;
    final tooltip = l10n.t(L10nKey.shellModelOnProvider, {
      'model': l10n.isolate(model),
      'provider': l10n.isolate(prov.name),
    });
    final capWidth = widget.maxWidth;
    return anchoredPopoverTrigger(
      targetKey: _anchorKey,
      controller: _popover,
      link: _link,
      overlayBuilder: (_) => ModelPickerPopover(
        controller: ctrl,
        link: _link,
        anchorKey: _anchorKey,
        preferBelow: false,
        alignStart: widget.alignStart,
        onDismiss: _popover.hide,
      ),
      builder: (_, isOpen) {
        final pill = TapTargetExpander(
          minSize: minTapTarget,
          child: HoverHint(
            message: tooltip,
            child: BistreInteractive(
              key: const ValueKey<String>('composer_model_switcher'),
              onTap: _popover.toggle,
              semanticsLabel: tooltip,
              expanded: isOpen,
              pressScale: 0.97,
              hoverScale: 1.012,
              showDefaultFocusRing: false,
              builder: (_, hovered, focused) => EaseDecoration(
                decoration: BoxDecoration(
                  color: isOpen || hovered ? theme.hoverTint : theme.bgSurface,
                  borderRadius: BistreRadius.control,
                  border: focused
                      ? Border.all(color: theme.accentBrass, width: 2)
                      : Border.all(
                          color: isOpen
                              ? theme.accentBrass
                              : theme.borderHairline,
                        ),
                ),
                child:
                    BistreSpacing.steb(
                      9,
                      widget.compact ? 4 : 5,
                      7,
                      widget.compact ? 4 : 5,
                    ).pad(
                      bistreRow([
                        OwnDirection(
                          text: model,
                          child: InkText.label(
                            model,
                            softWrap: false,
                            singleLine: true,
                            color: theme.inkPrimary,
                          ),
                        ).flexible,
                        BistreUiIcon.chevronDown.glyph(
                          12,
                          isOpen || hovered ? theme.inkPrimary : theme.inkMuted,
                        ),
                      ], spacing: 4),
                    ),
              ).constrain(minHeight: widget.compact ? 30 : 32),
            ),
          ),
        );
        return capWidth == null
            ? pill
            : ConstrainedBox(
                constraints: BoxConstraints(maxWidth: capWidth),
                child: pill,
              );
      },
    );
  }
}
