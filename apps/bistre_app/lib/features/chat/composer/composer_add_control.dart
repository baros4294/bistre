import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_popover_anchor.dart';
import 'composer_tools_control.dart';

const Map<ShortcutActivator, Intent> _kAddMenuTriggerShortcuts = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
};

/// Picks a workspace folder via the native OS folder picker and activates it.
Future<void> chooseChatFolder(FolioController ctrl, String title) async {
  final picked = await BistreHostBridge.pickLocalFolder(title: title);
  if (picked == null || picked.isEmpty) return;
  await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(picked);
}

/// Rounded-square `+` button on the composer bar that groups file attach, workspace folder
/// picker, `/` commands, `@` context mentions, and the Tools sub-panel into one anchored menu.
class ComposerAddControl extends StatefulWidget {
  const ComposerAddControl({
    super.key,
    required this.controller,
    required this.onInsertTrigger,
    this.compact = false,
  });

  final FolioController controller;
  final ValueChanged<String> onInsertTrigger;
  final bool compact;

  @override
  State<ComposerAddControl> createState() => _ComposerAddControlState();
}

class _ComposerAddControlState extends State<ComposerAddControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller,
        isPlan = ctrl.activeThreadMode == 'plan',
        hasFolder = ctrl.workspaceRootPath.isNotEmpty,
        toolsActive = isComposerToolsActive(ctrl),
        marked = hasFolder || toolsActive;

    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      overlayBuilder: (_) => _ComposerAddPopover(
        anchorContext: context,
        link: _link,
        controller: ctrl,
        onInsertTrigger: widget.onInsertTrigger,
        onDismiss: _popover.hide,
      ),
      builder: (_, isOpen) {
        final baseLabel = l10n.t(
          isOpen ? L10nKey.composerToolsHide : L10nKey.composerToolsShow,
        );
        final semanticsLabel = isPlan
            ? '$baseLabel (${l10n.t(L10nKey.modePlan)})'
            : baseLabel;
        final openFill = theme.reducedEffects
            ? theme.hoverTint
            : BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                theme.bgElevated,
              );
        final restFill = theme.reducedEffects
            ? theme.bgSurface
            : theme.bgSurface.withValues(alpha: theme.isDark ? 0.65 : 0.72);
        final outline = theme.reducedEffects
            ? theme.borderControl
            : theme.borderHairline;
        final dim = 30.0 * iconScaleOf(context);
        return AdaptiveTapTarget(
          child: HoverHint(
            message: semanticsLabel,
            child: BistreInteractive(
              key: const Key('composer_add_button'),
              onTap: _popover.toggle,
              semanticsLabel: semanticsLabel,
              expanded: isOpen,
              shortcuts: _kAddMenuTriggerShortcuts,
              pressScale: 0.96,
              hoverScale: 1.012,
              focusBorderRadius: BistreRadius.r6,
              builder: (_, hovered, _) {
                final bg = isOpen
                    ? openFill
                    : (_pressed || hovered)
                    ? theme.hoverTint
                    : restFill;
                final border = Border.all(
                  color: isOpen
                      ? theme.accentBrass
                      : (_pressed || hovered)
                      ? theme.borderControl
                      : outline,
                );
                return Listener(
                  onPointerDown: (_) => _setPressed(true),
                  onPointerUp: (_) => _setPressed(false),
                  onPointerCancel: (_) => _setPressed(false),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      SizedBox.square(
                        dimension: dim,
                        child: EaseDecoration(
                          decoration: BoxDecoration(
                            color: bg,
                            borderRadius: BistreRadius.chip,
                            border: border,
                          ),
                          child: BistreUiIcon.plus
                              .glyph(
                                15,
                                isOpen ? theme.accentBrass : theme.inkSecondary,
                              )
                              .centered,
                        ),
                      ),
                      if (marked && !isOpen)
                        PositionedDirectional(
                          top: 3,
                          end: 3,
                          child: IgnorePointer(
                            child: bistreDot(theme.accentBrass, 5),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _ComposerAddPopover extends StatefulWidget {
  const _ComposerAddPopover({
    required this.anchorContext,
    required this.link,
    required this.controller,
    required this.onInsertTrigger,
    required this.onDismiss,
  });

  final BuildContext anchorContext;
  final LayerLink link;
  final FolioController controller;
  final ValueChanged<String> onInsertTrigger;
  final VoidCallback onDismiss;

  @override
  State<_ComposerAddPopover> createState() => _ComposerAddPopoverState();
}

class _ComposerAddPopoverState extends State<_ComposerAddPopover> {
  bool _showTools = false;
  int _highlightedIndex = -1;

  static const int _menuItemCount = 5;

  void _runItem(int index, BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    switch (index) {
      case 0:
        final attach = l10n.t(L10nKey.composerAttachFile);
        widget.onDismiss();
        unawaited(
          ctrl.attachmentController.pickComposerAttachment(
            title: attach,
            filterLabel: attach,
          ),
        );
      case 1:
        final title = l10n.t(L10nKey.settingsAgentWorkspaceDir);
        widget.onDismiss();
        unawaited(chooseChatFolder(ctrl, title));
      case 2:
        widget.onDismiss();
        widget.onInsertTrigger('/');
      case 3:
        widget.onDismiss();
        widget.onInsertTrigger('@');
      case 4:
        setState(() => _showTools = true);
    }
  }

  KeyEventResult _handleMenuKey(
    KeyEvent event,
    BistreLocalizationController l10n,
  ) {
    if (_showTools || (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        _highlightedIndex >= 0 &&
        _highlightedIndex < _menuItemCount) {
      _runItem(_highlightedIndex, l10n);
      return KeyEventResult.handled;
    }
    if (_highlightedIndex < 0 &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() => _highlightedIndex = 0);
      return KeyEventResult.handled;
    }
    if (_highlightedIndex < 0 &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() => _highlightedIndex = _menuItemCount - 1);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex < 0 ? 0 : _highlightedIndex,
      itemCount: _menuItemCount,
      allowHomeEnd: true,
      allowRepeat: true,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() => _highlightedIndex = next);
    return KeyEventResult.handled;
  }

  Widget _menuRow({
    required Key key,
    required int index,
    required BistreThemeData theme,
    required BistreUiIcon icon,
    required Color iconColor,
    required String label,
    required VoidCallback onTap,
    Widget? trailing,
  }) {
    final highlighted = _highlightedIndex == index;
    return BistreInteractive(
      key: key,
      onTap: onTap,
      semanticsLabel: label,
      selected: highlighted,
      focusBorderRadius: BistreRadius.r6,
      onHoverChanged: (inside) {
        if (inside && _highlightedIndex != index) {
          setState(() => _highlightedIndex = index);
        } else if (!inside && _highlightedIndex == index) {
          setState(() => _highlightedIndex = -1);
        }
      },
      builder: (_, hovered, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: (hovered || highlighted) ? theme.hoverTint : null,
          borderRadius: BistreRadius.chip,
        ),
        child: BistreSpacing.xy(10, 7).pad(
          bistreRow(
            [
              icon.glyph(15, iconColor),
              InkText.compact(
                label,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              ?trailing,
            ],
            spacing: 10,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller,
        hasFolder = ctrl.workspaceRootPath.isNotEmpty,
        toolsActive = isComposerToolsActive(ctrl);
    Widget shortcutHint(String symbol) => Text(
      symbol,
      textDirection: TextDirection.ltr,
      maxLines: 1,
      softWrap: false,
      style: BistreTypography.codeBlock(
        theme.inkMuted,
        config: theme.typography,
        tabularFigures: true,
      ).copyWith(fontSize: 11.5, height: 1.2),
    );

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleMenuKey(event, l10n),
      child: bistreColumn([
        _menuRow(
          key: const Key('composer_add_attach_file'),
          index: 0,
          theme: theme,
          icon: BistreUiIcon.paperclip,
          iconColor: theme.inkSecondary,
          label: l10n.t(L10nKey.composerAttachFile),
          onTap: () => _runItem(0, l10n),
        ),
        _menuRow(
          key: const Key('composer_add_folder'),
          index: 1,
          theme: theme,
          icon: BistreUiIcon.folder,
          iconColor: hasFolder ? theme.accentBrass : theme.inkSecondary,
          label: l10n.t(L10nKey.settingsAgentAddFolder),
          trailing: hasFolder ? bistreDot(theme.accentBrass, 6) : null,
          onTap: () => _runItem(1, l10n),
        ),
        BistreSpacing.sym(6, 4).pad(const FolioDivider()),
        _menuRow(
          key: const Key('composer_add_slash'),
          index: 2,
          theme: theme,
          icon: BistreUiIcon.code,
          iconColor: theme.inkSecondary,
          label: l10n.t(L10nKey.composerSlashTitle),
          trailing: shortcutHint('/'),
          onTap: () => _runItem(2, l10n),
        ),
        _menuRow(
          key: const Key('composer_add_mention'),
          index: 3,
          theme: theme,
          icon: BistreUiIcon.document,
          iconColor: theme.inkSecondary,
          label: l10n.t(L10nKey.composerMentionTitle),
          trailing: shortcutHint('@'),
          onTap: () => _runItem(3, l10n),
        ),
        _menuRow(
          key: const Key('composer_add_tools'),
          index: 4,
          theme: theme,
          icon: BistreUiIcon.terminal,
          iconColor: toolsActive ? theme.accentBrass : theme.inkSecondary,
          label: l10n.t(L10nKey.chatToolsButton),
          trailing: bistreRow([
            if (toolsActive) bistreDot(theme.accentBrass, 6),
            BistreUiIcon.chevronEnd.glyph(12, theme.inkMuted),
          ], spacing: 6),
          onTap: () => _runItem(4, l10n),
        ),
      ], spacing: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxH = (MediaQuery.sizeOf(context).height * 0.72).clamp(240.0, 560.0);
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller,
        widget.controller.catalog,
        widget.controller.threadStore,
      ]),
      builder: (context, _) => BistreAnchoredPopover(
        anchorContext: widget.anchorContext,
        verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(
          widget.anchorContext,
        ),
        link: widget.link,
        onDismiss: widget.onDismiss,
        preferredWidth: _showTools ? 320 : 240,
        minWidth: _showTools ? 280 : 200,
        borderRadius: BistreRadius.r10,
        preferredMaxHeight: maxH,
        padding: _showTools
            ? const EdgeInsetsDirectional.all(14)
            : const EdgeInsetsDirectional.all(4),
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        scrollable: true,
        child: _showTools
            ? ComposerToolsPanel(
                controller: widget.controller,
                onBack: () => setState(() => _showTools = false),
                onDismiss: widget.onDismiss,
              )
            : _buildMenu(context),
      ),
    );
  }
}
