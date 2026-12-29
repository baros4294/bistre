import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show FolioSwitchTransition;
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final isPlan = ctrl.activeThreadMode == 'plan';
    final marked =
        ctrl.workspaceRootPath.isNotEmpty || isComposerToolsActive(ctrl);
    final reducedMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    );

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
                final dec = BoxDecoration(
                  color: isOpen
                      ? openFill
                      : hovered
                      ? theme.hoverTint
                      : restFill,
                  borderRadius: BistreRadius.chip,
                  border: Border.all(
                    color: isOpen
                        ? theme.accentBrass
                        : hovered
                        ? theme.borderControl
                        : outline,
                  ),
                );
                final glyph = BistreUiIcon.plus
                    .glyph(15, isOpen ? theme.accentBrass : theme.inkSecondary)
                    .centered;
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    SizedBox.square(
                      dimension: dim,
                      child: reducedMotion
                          ? DecoratedBox(decoration: dec, child: glyph)
                          : EaseDecoration(decoration: dec, child: glyph),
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
  final ValueNotifier<int> _highlightedIndex = ValueNotifier<int>(-1);
  bool _showTools = false;

  static const int _menuItemCount = 5;

  @override
  void dispose() {
    _highlightedIndex.dispose();
    super.dispose();
  }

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
        widget.onDismiss();
        unawaited(
          chooseChatFolder(ctrl, l10n.t(L10nKey.settingsAgentWorkspaceDir)),
        );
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
    final cur = _highlightedIndex.value;
    final key = event.logicalKey;
    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) &&
        cur >= 0 &&
        cur < _menuItemCount) {
      _runItem(cur, l10n);
      return KeyEventResult.handled;
    }
    if (cur < 0 &&
        (key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowUp)) {
      _highlightedIndex.value = key == LogicalKeyboardKey.arrowDown
          ? 0
          : _menuItemCount - 1;
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: cur < 0 ? 0 : cur,
      itemCount: _menuItemCount,
      allowHomeEnd: true,
      allowRepeat: true,
    );
    if (next == null) return KeyEventResult.ignored;
    _highlightedIndex.value = next;
    return KeyEventResult.handled;
  }

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final hasFolder = ctrl.workspaceRootPath.isNotEmpty;
    final toolsActive = isComposerToolsActive(ctrl);
    Widget hint(String symbol) => Text(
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
    Widget row(
      String keyName,
      int index,
      BistreUiIcon icon,
      L10nKey labelKey, {
      bool accented = false,
      Widget? trailing,
    }) {
      final label = l10n.t(labelKey);
      return ValueListenableBuilder<int>(
        valueListenable: _highlightedIndex,
        builder: (_, activeIndex, _) {
          final highlighted = activeIndex == index;
          return BistreInteractive(
            key: Key(keyName),
            onTap: () => _runItem(index, l10n),
            semanticsLabel: label,
            selected: highlighted,
            focusBorderRadius: BistreRadius.r6,
            onHoverChanged: (inside) {
              if (inside && _highlightedIndex.value != index) {
                _highlightedIndex.value = index;
              } else if (!inside && _highlightedIndex.value == index) {
                _highlightedIndex.value = -1;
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
                    icon.glyph(
                      15,
                      accented ? theme.accentBrass : theme.inkSecondary,
                    ),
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
        },
      );
    }

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleMenuKey(event, l10n),
      child: bistreColumn([
        row(
          'composer_add_attach_file',
          0,
          BistreUiIcon.paperclip,
          L10nKey.composerAttachFile,
        ),
        row(
          'composer_add_folder',
          1,
          BistreUiIcon.folder,
          L10nKey.settingsAgentAddFolder,
          accented: hasFolder,
          trailing: hasFolder ? bistreDot(theme.accentBrass, 6) : null,
        ),
        BistreSpacing.sym(6, 4).pad(const FolioDivider()),
        row(
          'composer_add_slash',
          2,
          BistreUiIcon.code,
          L10nKey.composerSlashTitle,
          trailing: hint('/'),
        ),
        row(
          'composer_add_mention',
          3,
          BistreUiIcon.document,
          L10nKey.composerMentionTitle,
          trailing: hint('@'),
        ),
        row(
          'composer_add_tools',
          4,
          BistreUiIcon.terminal,
          L10nKey.chatToolsButton,
          accented: toolsActive,
          trailing: bistreRow([
            if (toolsActive) bistreDot(theme.accentBrass, 6),
            BistreUiIcon.chevronEnd.glyph(12, theme.inkMuted),
          ], spacing: 6),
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
        child: FolioSwitchTransition(
          transitionKey: _showTools,
          beginOffset: Offset(_showTools ? 0.03 : -0.03, 0),
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          child: _showTools
              ? ComposerToolsPanel(
                  controller: widget.controller,
                  onBack: () => setState(() => _showTools = false),
                  onDismiss: widget.onDismiss,
                )
              : _buildMenu(context),
        ),
      ),
    );
  }
}
