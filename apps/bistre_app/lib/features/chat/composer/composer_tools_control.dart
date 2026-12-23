import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import 'composer_folder_button.dart';
import 'composer_phone_controls.dart';

L10nKey trustPresetDescriptionKey(String preset) => switch (preset) {
  'off' => L10nKey.settingsTrustDescOff,
  'strict' ||
  'parchment' ||
  'parchment_safe' => L10nKey.settingsTrustDescStrict,
  'unchained_sandbox' => L10nKey.settingsTrustDescSandbox,
  _ => L10nKey.settingsTrustDescGuided,
};

/// Composer `Tools` chip opening an above-anchor popover for workspace status, web search,
/// stateless privacy mode, and optional reply prefill.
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
  final TextEditingController _prefillCtrl = TextEditingController();
  final FocusNode _prefillFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _prefillCtrl.text = widget.controller.replyPrefill;
  }

  void _hidePopover() => _popover.hide();

  @override
  void dispose() {
    _prefillCtrl.dispose();
    _prefillFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller,
        toolsOff = ctrl.effectiveTrustPreset == 'off',
        webSearch = ctrl.effectiveWebSearchEndpoint,
        label = l10n.t(L10nKey.chatToolsButton);
    final hasActiveTool =
        (!toolsOff &&
            (ctrl.workspaceRootPath.isNotEmpty || webSearch.isNotEmpty)) ||
        ctrl.replyPrefill.isNotEmpty ||
        !ctrl.isPersistentMode;

    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => ComposerGhostChip(
        label: widget.compact ? '' : label,
        semanticsLabel: label,
        active: hasActiveTool,
        expanded: isOpen,
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4,
          children: [
            BistreUiIcon.terminal.glyph(
              14,
              hasActiveTool ? theme.accentBrass : theme.inkSecondary,
            ),
            if (hasActiveTool)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.accentBrass,
                  shape: BoxShape.circle,
                ),
                child: const SizedBox.square(dimension: 6),
              ),
          ],
        ),
        onPressed: () {
          _prefillCtrl.text = ctrl.replyPrefill;
          _popover.toggle();
        },
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        tr = l10n.t;
    final ctrl = widget.controller,
        workspace = ctrl.workspaceRootPath,
        effectivePreset = ctrl.effectiveTrustPreset,
        toolsOff = effectivePreset == 'off',
        webSearch = ctrl.effectiveWebSearchEndpoint,
        asst = ctrl.activeAssistant,
        hasOverride = ctrl.activeAssistantHasToolOverrides;

    final maxH = (MediaQuery.sizeOf(context).height * 0.72).clamp(240.0, 560.0);
    const div = [SizedBox(height: 8), FolioDivider(), SizedBox(height: 8)];
    Widget row(Widget a, Widget b, {double gap = 8}) =>
        Row(spacing: gap, children: [a.exp, b]);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: _hidePopover,
      preferredWidth: 412,
      minWidth: 340,
      preferredMaxHeight: maxH,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      scrollable: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistrePanelHeader(
            title: tr(L10nKey.chatToolsTitle),
            trailing: BistreIconButton(
              icon: BistreUiIcon.settings,
              size: 13,
              dimension: 28,
              semanticsLabel: tr(L10nKey.settingsTitle),
              onPressed: () {
                _hidePopover();
                ctrl.openSettings(SettingsTab.agent);
              },
            ),
          ),
          ...div,
          // 1. Universal Conversation Mode (Act | Plan) + Persistent Mode
          if (ctrl.activeThread != null) ...[
            InkText.caption(
              tr(L10nKey.chatModeHeading),
              color: theme.inkSecondary,
              isHeader: true,
            ),
            const SizedBox(height: 6),
            BistreSegmentedControl(
              expand: true,
              semanticsLabel: tr(L10nKey.chatModeHeading),
              selected: ctrl.activeThreadMode == 'plan' ? 'plan' : 'act',
              onSelected: (m) => unawaited(ctrl.setActiveThreadMode(m)),
              options: [
                for (final (v, k) in [
                  ('act', L10nKey.modeAct),
                  ('plan', L10nKey.modePlan),
                ])
                  BistreSegmentedOption<String>(value: v, label: tr(k)),
              ],
            ),
            const SizedBox(height: BistreSpacing.s8),
            row(
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                spacing: 2,
                children: [
                  InkText.caption(
                    tr(L10nKey.chatPersistentMode),
                    color: theme.inkPrimary,
                  ),
                  InkText.caption(tr(L10nKey.chatPersistentModeHint)),
                ],
              ),
              BistreSwitch(
                value: ctrl.isPersistentMode,
                semanticsLabel: tr(L10nKey.chatPersistentMode),
                onChanged: (v) => unawaited(ctrl.setThreadPersistentMode(v)),
              ),
            ),
            ...div,
          ],
          // 2. Tool access quick switch (No tools / Ask / Balanced / Allow all)
          row(
            InkText.caption(
              tr(L10nKey.settingsTrustPresetHeading),
              color: theme.inkSecondary,
              isHeader: true,
            ),
            BistreDropdown(
              key: const ValueKey('composer_tool_access_dropdown'),
              semanticsLabel: tr(L10nKey.settingsTrustPresetHeading),
              selected: normalizeTrustPreset(effectivePreset),
              onSelected: (v) => unawaited(ctrl.setEffectiveTrustPreset(v)),
              options: trustPresetOptions(l10n),
            ),
          ),
          if (hasOverride && asst != null) ...[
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
          InkText.caption(tr(trustPresetDescriptionKey(effectivePreset))),
          ...div,
          // 3. Workspace folder with native OS folder picker
          row(
            _statusRow(
              theme,
              icon: BistreUiIcon.folder,
              label: tr(L10nKey.chatToolsWorkspace),
              // No "Off" caption; the empty detail and the button say it.
              detail: workspace.isNotEmpty ? workspace : null,
              active: workspace.isNotEmpty,
            ),
            EngravedButton(
              label: tr(L10nKey.settingsAgentChooseFolder),
              compact: true,
              onPressed: () => unawaited(
                chooseChatFolder(
                  ctrl,
                  tr(L10nKey.settingsAgentWorkspaceDir),
                  add: false,
                ),
              ),
            ),
            gap: 6,
          ),
          const SizedBox(height: BistreSpacing.s8),
          // 4. Web search toggle (keyless Free default or configured endpoint)
          row(
            _statusRow(
              theme,
              icon: BistreUiIcon.globe,
              label: tr(L10nKey.chatToolsWebSearch),
              muted: toolsOff,
              detail: toolsOff && webSearch.isNotEmpty
                  ? tr(L10nKey.chatToolsPausedByTrustOff)
                  : webSearch.isNotEmpty
                  ? (webSearch == 'auto' || webSearch == 'duckduckgo'
                        ? tr(L10nKey.settingsAgentWebFree)
                        : webSearch.startsWith('searxng:')
                        ? webSearch.substring('searxng:'.length)
                        : webSearch)
                  : null,
              active: !toolsOff && webSearch.isNotEmpty,
            ),
            BistreSwitch(
              value: webSearch.isNotEmpty,
              semanticsLabel: tr(L10nKey.chatToolsWebSearch),
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onChanged: (on) => unawaited(
                ctrl.setEffectiveWebSearchEndpoint(on ? 'auto' : ''),
              ),
            ),
            gap: 6,
          ),
          ...div,
          InkText.caption(
            tr(L10nKey.chatToolsPrefillLabel),
            color: theme.inkSecondary,
          ),
          const SizedBox(height: BistreSpacing.s4),
          QuillInput(
            controller: _prefillCtrl,
            focusNode: _prefillFocus,
            placeholder: tr(L10nKey.chatToolsPrefillPlaceholder),
            semanticsLabel: tr(L10nKey.chatToolsPrefillLabel),
            maxLines: 2,
            compact: true,
            submitOnEnter: false,
            onSubmitted: () {},
            onChanged: ctrl.setReplyPrefill,
          ),
        ],
      ),
    );
  }
}

/// Dedicated composer pill displaying Plan Mode status and toggling Act <-> Plan on click.
Widget buildComposerPlanModePill(
  BuildContext context,
  FolioController ctrl, {
  Key? key,
  bool compact = false,
}) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  final isPlan = ctrl.activeThreadMode == 'plan', label = l.t(L10nKey.modePlan);
  return ComposerGhostChip(
    key: key,
    label: compact && !isPlan ? '' : label,
    semanticsLabel: isPlan ? label : l.t(L10nKey.shortcutTogglePlanMode),
    active: isPlan,
    leading: BistreUiIcon.document.glyph(
      14,
      isPlan ? t.accentBrass : t.inkSecondary,
    ),
    onPressed: () =>
        unawaited(ctrl.setActiveThreadMode(isPlan ? 'act' : 'plan')),
  );
}

Widget _statusRow(
  BistreThemeData theme, {
  required BistreUiIcon icon,
  required String label,
  String? detail,
  bool active = false,
  bool muted = false,
}) {
  final accent = active ? theme.statusOk : theme.inkMuted;
  Widget line(String s, Color c) =>
      InkText.caption(s, color: c, singleLine: true);
  return Row(
    spacing: BistreSpacing.s8,
    children: [
      BistreIcon(icon, size: 13, color: accent),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          line(label, muted ? theme.inkMuted : theme.inkPrimary),
          // A folder path keeps its own order in RTL.
          if (detail case final text?)
            OwnDirection(text: text, child: line(text, accent)),
        ],
      ).exp,
    ],
  );
}
