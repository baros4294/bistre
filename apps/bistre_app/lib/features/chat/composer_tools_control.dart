import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../design/bistre_controls.dart';
import '../../design/bistre_dropdown.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_motion_widgets.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../design/popover_placement.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';
import 'composer_folder_button.dart';
import 'composer_phone_controls.dart';
import 'content_direction.dart';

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

  void _hidePopover() {
    AnchoredPopoverRegistry.unregister(_hidePopover);
    _popover.hide();
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_hidePopover);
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

    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: ComposerGhostChip(
          label: widget.compact ? '' : label,
          semanticsLabel: label,
          active: hasActiveTool,
          leading: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              BistreIcon(
                BistreUiIcon.terminal,
                size: 14,
                color: hasActiveTool ? theme.accentBrass : theme.inkSecondary,
              ),
              if (hasActiveTool) ...[
                const SizedBox(width: 4),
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
            ],
          ),
          onPressed: () {
            _prefillCtrl.text = ctrl.replyPrefill;
            if (_popover.isShowing) {
              AnchoredPopoverRegistry.unregister(_hidePopover);
              _popover.hide();
            } else {
              _popover.show();
              AnchoredPopoverRegistry.register(_hidePopover);
            }
          },
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final ctrl = widget.controller;
    final workspace = ctrl.workspaceRootPath;
    final effectivePreset = ctrl.effectiveTrustPreset;
    final toolsOff = effectivePreset == 'off';
    final webSearch = ctrl.effectiveWebSearchEndpoint;
    final asst = ctrl.activeAssistant;
    final hasOverride = ctrl.activeAssistantHasToolOverrides;
    final isPhone = MediaQuery.sizeOf(context).width < 720;

    final maxPopoverWidth = PopoverPlacement.popoverWidthFor(context, 412);
    final minPopoverWidth = maxPopoverWidth < 340.0 ? maxPopoverWidth : 340.0;
    final maxPopoverHeight = (MediaQuery.sizeOf(context).height * 0.72).clamp(
      240.0,
      560.0,
    );
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: maxPopoverWidth,
      alignStart: true,
    );

    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: maxPopoverHeight,
    );
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _hidePopover,
            child: isPhone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.45))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.bottomStart
                      : AlignmentDirectional.topStart)
                  .resolve(dir),
          followerAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.topStart
                      : AlignmentDirectional.bottomStart)
                  .resolve(dir),
          // Moved back inside the window on a narrow screen (never off its edge).
          offset: Offset(shift, vertical.openBelow ? 8 : -8),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.06 : 0.06),
            fade: false,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: minPopoverWidth,
                maxWidth: maxPopoverWidth,
                maxHeight: vertical.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                borderRadius: 12,
                boxShadow: theme.floatingShadow,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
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
                      const SizedBox(height: BistreSpacing.s8),
                      const FolioDivider(),
                      const SizedBox(height: BistreSpacing.s8),
                      // 1. Universal Conversation Mode (Act | Plan) + Persistent Mode
                      if (ctrl.activeThread != null) ...[
                        InkText(
                          l10n.t(L10nKey.chatModeHeading),
                          role: InkTextRole.captionMeta,
                          color: theme.inkSecondary,
                        ),
                        const SizedBox(height: 6),
                        BistreSegmentedControl<String>(
                          expand: true,
                          selected: ctrl.activeThreadMode == 'plan'
                              ? 'plan'
                              : 'act',
                          onSelected: (m) =>
                              unawaited(ctrl.setActiveThreadMode(m)),
                          options: <BistreSegmentedOption<String>>[
                            BistreSegmentedOption<String>(
                              value: 'act',
                              label: l10n.t(L10nKey.modeAct),
                            ),
                            BistreSegmentedOption<String>(
                              value: 'plan',
                              label: l10n.t(L10nKey.modePlan),
                            ),
                          ],
                        ),
                        const SizedBox(height: BistreSpacing.s8),
                        Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  InkText(
                                    l10n.t(L10nKey.chatPersistentMode),
                                    role: InkTextRole.captionMeta,
                                    color: theme.inkPrimary,
                                  ),
                                  const SizedBox(height: 2),
                                  InkText(
                                    l10n.t(L10nKey.chatPersistentModeHint),
                                    role: InkTextRole.captionMeta,
                                    color: theme.inkMuted,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            BistreSwitch(
                              value: ctrl.isPersistentMode,
                              semanticsLabel: l10n.t(
                                L10nKey.chatPersistentMode,
                              ),
                              onChanged: (v) =>
                                  unawaited(ctrl.setThreadPersistentMode(v)),
                            ),
                          ],
                        ),
                        const SizedBox(height: BistreSpacing.s8),
                        const FolioDivider(),
                        const SizedBox(height: BistreSpacing.s8),
                      ],
                      // 2. Tool access quick switch (No tools / Ask / Balanced / Allow all)
                      Row(
                        children: [
                          Expanded(
                            child: InkText(
                              l10n.t(L10nKey.settingsTrustPresetHeading),
                              role: InkTextRole.captionMeta,
                              color: theme.inkSecondary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          BistreDropdown<String>(
                            key: const ValueKey<String>(
                              'composer_tool_access_dropdown',
                            ),
                            semanticsLabel: l10n.t(
                              L10nKey.settingsTrustPresetHeading,
                            ),
                            selected: effectivePreset,
                            onSelected: (v) =>
                                unawaited(ctrl.setEffectiveTrustPreset(v)),
                            options: <BistreDropdownOption<String>>[
                              BistreDropdownOption<String>(
                                value: 'off',
                                label: l10n.t(L10nKey.settingsTrustOffLabel),
                              ),
                              BistreDropdownOption<String>(
                                value: 'strict',
                                label: l10n.t(L10nKey.settingsTrustParchment),
                              ),
                              BistreDropdownOption<String>(
                                value: 'guided_craft',
                                label: l10n.t(L10nKey.settingsTrustGuided),
                              ),
                              BistreDropdownOption<String>(
                                value: 'unchained_sandbox',
                                label: l10n.t(L10nKey.settingsTrustUnchained),
                              ),
                            ],
                          ),
                        ],
                      ),
                      if (hasOverride && asst != null) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: InkText(
                                l10n.t(
                                  L10nKey.chatToolsAssistantOverrideBadge,
                                  <String, Object?>{'assistant': asst.name},
                                ),
                                role: InkTextRole.captionMeta,
                                color: theme.accentBrass,
                              ),
                            ),
                            const SizedBox(width: 8),
                            EngravedButton(
                              label: l10n.t(L10nKey.chatToolsResetToGlobal),
                              compact: true,
                              onPressed: () => unawaited(
                                ctrl.saveAssistantTools(
                                  asst.id,
                                  AssistantToolConfig.empty,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 5),
                      InkText(
                        l10n.t(trustPresetDescriptionKey(effectivePreset)),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      const FolioDivider(),
                      const SizedBox(height: BistreSpacing.s8),
                      // 3. Workspace folder with native OS folder picker
                      Row(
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
                          const SizedBox(width: 6),
                          EngravedButton(
                            label: l10n.t(L10nKey.settingsAgentChooseFolder),
                            compact: true,
                            onPressed: () {
                              // A project chat's pick opens Settings; the popover closes first.
                              if (ctrl.folderProject != null) _popover.hide();
                              unawaited(
                                chooseChatFolder(
                                  ctrl,
                                  l10n.t(L10nKey.settingsAgentWorkspaceDir),
                                  add: false,
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      // 4. Web search toggle (keyless Free default or configured endpoint)
                      Row(
                        children: [
                          Expanded(
                            child: _StatusRow(
                              icon: BistreUiIcon.globe,
                              label: l10n.t(L10nKey.chatToolsWebSearch),
                              muted: toolsOff,
                              detail: toolsOff && webSearch.isNotEmpty
                                  ? l10n.t(L10nKey.chatToolsPausedByTrustOff)
                                  : webSearch.isNotEmpty
                                  ? (webSearch == 'auto' ||
                                            webSearch == 'duckduckgo'
                                        ? l10n.t(L10nKey.settingsAgentWebFree)
                                        : webSearch.startsWith('searxng:')
                                        ? webSearch.substring('searxng:'.length)
                                        : webSearch)
                                  : null,
                              active: !toolsOff && webSearch.isNotEmpty,
                            ),
                          ),
                          const SizedBox(width: 6),
                          BistreSwitch(
                            value: webSearch.isNotEmpty,
                            semanticsLabel: l10n.t(L10nKey.chatToolsWebSearch),
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            onChanged: (on) => unawaited(
                              ctrl.setEffectiveWebSearchEndpoint(
                                on ? 'auto' : '',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      const FolioDivider(),
                      const SizedBox(height: BistreSpacing.s8),
                      InkText(
                        l10n.t(L10nKey.chatToolsPrefillLabel),
                        role: InkTextRole.captionMeta,
                        color: theme.inkSecondary,
                      ),
                      const SizedBox(height: BistreSpacing.s4),
                      QuillInput(
                        controller: _prefillCtrl,
                        focusNode: _prefillFocus,
                        placeholder: l10n.t(
                          L10nKey.chatToolsPrefillPlaceholder,
                        ),
                        maxLines: 2,
                        compact: true,
                        submitOnEnter: false,
                        onSubmitted: () {},
                        onChanged: ctrl.setReplyPrefill,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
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
  final bool active;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
      children: [
        BistreIcon(
          icon,
          size: 13,
          color: active ? theme.statusOk : theme.inkMuted,
        ),
        const SizedBox(width: BistreSpacing.s8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkText(
                label,
                role: InkTextRole.captionMeta,
                color: muted ? theme.inkMuted : theme.inkPrimary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              // A folder path keeps its own order in RTL.
              if (detail case final text?)
                OwnDirection(
                  text: text,
                  child: InkText(
                    text,
                    role: InkTextRole.captionMeta,
                    color: active ? theme.statusOk : theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
