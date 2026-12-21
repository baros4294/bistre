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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final effectivePreset = ctrl.effectiveTrustPreset;
    final toolsOff = effectivePreset == 'off';
    final webSearch = ctrl.effectiveWebSearchEndpoint;
    final hasActiveTool =
        (!toolsOff &&
            (ctrl.workspaceRootPath.isNotEmpty || webSearch.isNotEmpty)) ||
        ctrl.replyPrefill.isNotEmpty ||
        ctrl.activeThreadMode == 'plan' ||
        !ctrl.isPersistentMode;
    final label = l10n.t(L10nKey.chatToolsButton);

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
            BistreIcon(
              BistreUiIcon.terminal,
              size: 14,
              color: hasActiveTool ? theme.accentBrass : theme.inkSecondary,
            ),
            if (hasActiveTool)
              SizedBox.square(
                dimension: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.accentBrass,
                    shape: BoxShape.circle,
                  ),
                ),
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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final workspace = ctrl.workspaceRootPath;
    final effectivePreset = ctrl.effectiveTrustPreset;
    final toolsOff = effectivePreset == 'off';
    final webSearch = ctrl.effectiveWebSearchEndpoint;
    final asst = ctrl.activeAssistant;
    final hasOverride = ctrl.activeAssistantHasToolOverrides;

    final maxPopoverHeight = (MediaQuery.sizeOf(context).height * 0.72).clamp(
      240.0,
      560.0,
    );
    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: _hidePopover,
      preferredWidth: 412,
      minWidth: 340,
      preferredMaxHeight: maxPopoverHeight,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      scrollable: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: BistreSpacing.s8,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.chatToolsTitle),
                  role: InkTextRole.labelStrong,
                ),
              ),
              BistreIconButton(
                icon: BistreUiIcon.settings,
                size: 13,
                dimension: 28,
                semanticsLabel: l10n.t(L10nKey.settingsTitle),
                onPressed: () {
                  _hidePopover();
                  ctrl.openSettings(SettingsTab.agent);
                },
              ),
            ],
          ),
          const FolioDivider(),
          // 1. Universal Conversation Mode (Act | Plan) + Persistent Mode
          if (ctrl.activeThread != null) ...[
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6,
              children: [
                InkText.caption(
                  l10n.t(L10nKey.chatModeHeading),
                  color: theme.inkSecondary,
                ),
                BistreSegmentedControl(
                  expand: true,
                  semanticsLabel: l10n.t(L10nKey.chatModeHeading),
                  selected: ctrl.activeThreadMode == 'plan' ? 'plan' : 'act',
                  onSelected: (m) => unawaited(ctrl.setActiveThreadMode(m)),
                  options: [
                    for (final (v, k) in const [
                      ('act', L10nKey.modeAct),
                      ('plan', L10nKey.modePlan),
                    ])
                      BistreSegmentedOption<String>(value: v, label: l10n.t(k)),
                  ],
                ),
              ],
            ),
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Column(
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
                  ),
                ),
                BistreSwitch(
                  value: ctrl.isPersistentMode,
                  semanticsLabel: l10n.t(L10nKey.chatPersistentMode),
                  onChanged: (v) => unawaited(ctrl.setThreadPersistentMode(v)),
                ),
              ],
            ),
            const FolioDivider(),
          ],
          // 2. Tool access quick switch (No tools / Ask / Balanced / Allow all)
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: InkText.caption(
                  l10n.t(L10nKey.settingsTrustPresetHeading),
                  color: theme.inkSecondary,
                ),
              ),
              BistreDropdown(
                key: const ValueKey('composer_tool_access_dropdown'),
                semanticsLabel: l10n.t(L10nKey.settingsTrustPresetHeading),
                selected: normalizeTrustPreset(effectivePreset),
                onSelected: (v) => unawaited(ctrl.setEffectiveTrustPreset(v)),
                options: trustPresetOptions(l10n),
              ),
            ],
          ),
          if (hasOverride && asst != null)
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: InkText.caption(
                    l10n.t(L10nKey.chatToolsAssistantOverrideBadge, {
                      'assistant': asst.name,
                    }),
                    color: theme.accentBrass,
                  ),
                ),
                EngravedButton(
                  label: l10n.t(L10nKey.chatToolsResetToGlobal),
                  compact: true,
                  onPressed: () => unawaited(
                    ctrl.saveAssistantTools(asst.id, AssistantToolConfig.empty),
                  ),
                ),
              ],
            ),
          InkText.caption(l10n.t(trustPresetDescriptionKey(effectivePreset))),
          const FolioDivider(),
          // 3. Workspace folder with native OS folder picker
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: _StatusRow(
                  icon: BistreUiIcon.folder,
                  label: l10n.t(L10nKey.chatToolsWorkspace),
                  // No "Off" caption; the empty detail and the button say it.
                  detail: workspace.isNotEmpty ? workspace : null,
                  active: workspace.isNotEmpty,
                ),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.settingsAgentChooseFolder),
                compact: true,
                onPressed: () => unawaited(
                  chooseChatFolder(
                    ctrl,
                    l10n.t(L10nKey.settingsAgentWorkspaceDir),
                    add: false,
                  ),
                ),
              ),
            ],
          ),
          // 4. Web search toggle (keyless Free default or configured endpoint)
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: _StatusRow(
                  icon: BistreUiIcon.globe,
                  label: l10n.t(L10nKey.chatToolsWebSearch),
                  muted: toolsOff,
                  detail: toolsOff && webSearch.isNotEmpty
                      ? l10n.t(L10nKey.chatToolsPausedByTrustOff)
                      : webSearch.isNotEmpty
                      ? (webSearch == 'auto' || webSearch == 'duckduckgo'
                            ? l10n.t(L10nKey.settingsAgentWebFree)
                            : webSearch.startsWith('searxng:')
                            ? webSearch.substring('searxng:'.length)
                            : webSearch)
                      : null,
                  active: !toolsOff && webSearch.isNotEmpty,
                ),
              ),
              BistreSwitch(
                value: webSearch.isNotEmpty,
                semanticsLabel: l10n.t(L10nKey.chatToolsWebSearch),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (on) => unawaited(
                  ctrl.setEffectiveWebSearchEndpoint(on ? 'auto' : ''),
                ),
              ),
            ],
          ),
          const FolioDivider(),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s4,
            children: [
              InkText.caption(
                l10n.t(L10nKey.chatToolsPrefillLabel),
                color: theme.inkSecondary,
              ),
              QuillInput(
                controller: _prefillCtrl,
                focusNode: _prefillFocus,
                placeholder: l10n.t(L10nKey.chatToolsPrefillPlaceholder),
                semanticsLabel: l10n.t(L10nKey.chatToolsPrefillLabel),
                maxLines: 2,
                compact: true,
                submitOnEnter: false,
                onSubmitted: () {},
                onChanged: ctrl.setReplyPrefill,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.icon,
    required this.label,
    required this.detail,
    required this.active,
    this.muted = false,
  });

  final BistreUiIcon icon;
  final String label;
  final String? detail;
  final bool active, muted;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
      spacing: BistreSpacing.s8,
      children: [
        BistreIcon(
          icon,
          size: 13,
          color: active ? theme.statusOk : theme.inkMuted,
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkText.caption(
                label,
                color: muted ? theme.inkMuted : theme.inkPrimary,
                singleLine: true,
              ),
              // A folder path keeps its own order in RTL.
              if (detail case final text?)
                OwnDirection(
                  text: text,
                  child: InkText.caption(
                    text,
                    color: active ? theme.statusOk : theme.inkMuted,
                    singleLine: true,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
