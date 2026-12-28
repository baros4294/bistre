import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/context_menu.dart' show ContextMenuRow;
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_folder_button.dart' show chooseChatFolder;
import 'composer_popover_anchor.dart';

/// Unified "+" composer trigger opening an above-sheet popover for attaching files,
/// mounting a workspace folder, and invoking `/` commands or `@` context mentions.
class ComposerPlusControl extends StatefulWidget {
  const ComposerPlusControl({
    super.key,
    required this.controller,
    required this.onTriggerSlash,
    required this.onTriggerMention,
    this.compact = false,
  });

  final FolioController controller;
  final VoidCallback onTriggerSlash;
  final VoidCallback onTriggerMention;
  final bool compact;

  @override
  State<ComposerPlusControl> createState() => _ComposerPlusControlState();
}

class _ComposerPlusControlState extends State<ComposerPlusControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  void _runAndClose(VoidCallback action) {
    _popover.hide();
    action();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final hasFolder = ctrl.workspaceRootPath.isNotEmpty;
    final label = l10n.t(L10nKey.composerToolsShow);
    final dim = 30.0 * iconScaleOf(context);

    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => AdaptiveTapTarget(
        child: HoverHint(
          message: label,
          child: BistreInteractive(
            key: const Key('composer_plus_button'),
            onTap: _popover.toggle,
            semanticsLabel: label,
            expanded: isOpen,
            pressScale: 0.96,
            hoverScale: 1.012,
            focusBorderRadius: 10,
            builder: (_, hovered, _) {
              final openFill = theme.reducedEffects
                  ? theme.hoverTint
                  : BistreHsv.blendOver(
                      theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.16 : 0.10,
                      ),
                      theme.bgElevated,
                    );
              final restFill = theme.reducedEffects
                  ? theme.bgSurface
                  : theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.65 : 0.80,
                    );
              final bg = isOpen
                  ? openFill
                  : (_pressed || hovered)
                  ? BistreHsv.blendOver(theme.hoverTint, restFill)
                  : restFill;
              final Border? border = isOpen
                  ? Border.all(color: theme.accentBrass)
                  : theme.reducedEffects
                  ? Border.all(color: theme.borderControl)
                  : null;
              return Listener(
                onPointerDown: (_) => _setPressed(true),
                onPointerUp: (_) => _setPressed(false),
                onPointerCancel: (_) => _setPressed(false),
                child: SizedBox.square(
                  dimension: dim,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: EaseDecoration(
                          decoration: BoxDecoration(
                            color: bg,
                            borderRadius: const BorderRadius.all(
                              Radius.circular(10),
                            ),
                            border: border,
                          ),
                          child: BistreUiIcon.plus
                              .glyph(
                                15,
                                isOpen || hasFolder
                                    ? theme.accentBrass
                                    : theme.inkSecondary,
                              )
                              .centered,
                        ),
                      ),
                      if (hasFolder && !isOpen)
                        PositionedDirectional(
                          top: 4,
                          end: 4,
                          child: IgnorePointer(
                            child: bistreDot(theme.accentBrass, 5),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final attachLabel = l10n.t(L10nKey.composerAttachFile);
    final folderLabel = l10n.t(L10nKey.settingsAgentAddFolder);
    final workspaceTitle = l10n.t(L10nKey.settingsAgentWorkspaceDir);
    final hasFolder = ctrl.workspaceRootPath.isNotEmpty;
    final reduce = ctrl.reduceMotionOverride;

    return BistreAnchoredPopover(
      anchorContext: this.context,
      verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(this.context),
      link: _link,
      onDismiss: _popover.hide,
      preferredWidth: 232,
      minWidth: 204,
      padding: const EdgeInsetsDirectional.fromSTEB(6, 6, 6, 6),
      surfaceKey: const Key('composer_plus_menu'),
      reduceMotionOverride: reduce,
      restoreFocusOnlyIfUnclaimed: true,
      child: bistreColumn([
        ContextMenuRow(
          key: const Key('composer_plus_attach'),
          autofocus: true,
          icon: BistreUiIcon.paperclip,
          label: attachLabel,
          onSelected: () => _runAndClose(
            () => unawaited(
              ctrl.attachmentController.pickComposerAttachment(
                title: attachLabel,
                filterLabel: attachLabel,
              ),
            ),
          ),
        ),
        ContextMenuRow(
          key: const Key('composer_plus_folder'),
          icon: BistreUiIcon.folder,
          label: folderLabel,
          active: hasFolder,
          onSelected: () => _runAndClose(
            () => unawaited(chooseChatFolder(ctrl, workspaceTitle)),
          ),
        ),
        BistreSpacing.xy(6, 4).pad(const FolioDivider()),
        ContextMenuRow(
          key: const Key('composer_plus_slash'),
          icon: BistreUiIcon.code,
          label: l10n.t(L10nKey.composerSlashTitle),
          trailing: BistreKeycap(label: '/', reduceMotionOverride: reduce),
          onSelected: () => _runAndClose(widget.onTriggerSlash),
        ),
        ContextMenuRow(
          key: const Key('composer_plus_mention'),
          icon: BistreUiIcon.bookOpen,
          label: l10n.t(L10nKey.composerMentionTitle),
          trailing: BistreKeycap(label: '@', reduceMotionOverride: reduce),
          onSelected: () => _runAndClose(widget.onTriggerMention),
        ),
      ], spacing: 2),
    );
  }
}
