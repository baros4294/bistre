import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../model_picker/model_picker_popover.dart';
import 'composer_popover_anchor.dart';
import 'thinking_control.dart';

/// Quiet borderless model switcher placed directly on the composer dock surface.
/// Shows the provider mark, clean model name, concise active thinking depth cue,
/// and subtle chevron at rest, revealing soft tonal feedback on hover, press,
/// keyboard focus, or while [ModelPickerPopover] is open.
class ComposerModelPill extends StatefulWidget {
  const ComposerModelPill({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final FolioController controller;
  final bool compact;

  @override
  State<ComposerModelPill> createState() => _ComposerModelPillState();
}

class _ComposerModelPillState extends State<ComposerModelPill> {
  final FolioOverlayController _popoverCtrl = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final GlobalKey _anchorKey = GlobalKey();
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final activeProv = ctrl.activeProvider;
    if (!ctrl.hasConfiguredProvider || activeProv == null) {
      return const SizedBox.shrink();
    }
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final modelName = ctrl.activeProviderModelDisplay.trim();
    final label = modelName.isEmpty ? activeProv.name : modelName;
    final supportsThinking = supportsThinkingForModel(ctrl.activeModelInfo);
    final effort = ctrl.settings.reasoningEffort;
    final explicitThinking =
        supportsThinking && isExplicitThinkingValue(effort);
    final isOff = normalizeThinkingValue(effort).toLowerCase() == 'off';
    final thinkingLabel = supportsThinking
        ? l10n.t(L10nKey.chatThinkingChip, {
            'level': thinkingDisplayLabel(l10n, effort),
          })
        : '';
    final switchLabel = l10n.t(L10nKey.chatFixSwitchModel);
    final tooltip = supportsThinking
        ? '$switchLabel ($thinkingLabel)'
        : switchLabel;
    final semantics = supportsThinking
        ? '$switchLabel: $label, $thinkingLabel'
        : '$switchLabel: $label';
    final maxW = widget.compact ? 148.0 : 164.0;
    return anchoredPopoverTrigger(
      targetKey: _anchorKey,
      controller: _popoverCtrl,
      link: _link,
      overlayBuilder: (_) => ModelPickerPopover(
        controller: ctrl,
        link: _link,
        anchorKey: _anchorKey,
        verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(context),
        preferBelow: false,
        onDismiss: _popoverCtrl.hide,
      ),
      builder: (_, open) => TapTargetExpander(
        minSize: minTapTarget,
        child: HoverHint(
          message: tooltip,
          child: BistreInteractive(
            key: const Key('composer_model_switcher'),
            semanticsLabel: semantics,
            expanded: open,
            pressScale: 0.97,
            hoverScale: 1.012,
            focusBorderRadius: 10,
            onTap: _popoverCtrl.toggle,
            builder: (_, hovered, _) {
              final openFill = theme.reducedEffects
                  ? theme.hoverTint
                  : BistreHsv.blendOver(
                      theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.16 : 0.10,
                      ),
                      theme.bgElevated,
                    );
              final pressedFill = theme.reducedEffects
                  ? theme.hoverTint
                  : BistreHsv.blendOver(
                      theme.hoverTint,
                      theme.bgSurface.withValues(
                        alpha: theme.isDark ? 0.55 : 0.65,
                      ),
                    );
              final Color? bg = open
                  ? openFill
                  : _pressed
                  ? pressedFill
                  : hovered
                  ? theme.hoverTint
                  : null;
              final Border? border = open
                  ? Border.all(color: theme.accentBrass)
                  : (hovered || _pressed) && theme.reducedEffects
                  ? Border.all(color: theme.borderControl)
                  : null;
              final hairline = theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline;
              return Listener(
                onPointerDown: (_) => _setPressed(true),
                onPointerUp: (_) => _setPressed(false),
                onPointerCancel: (_) => _setPressed(false),
                child: EaseDecoration(
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: const BorderRadius.all(Radius.circular(10)),
                    border: border,
                  ),
                  child: BistreSpacing.steb(6, 5, 6, 5).pad(
                    bistreRow([
                      LabIcon(
                        iconSlug: activeProv.iconSlug,
                        customIconPath: activeProv.customIconPath,
                        dialect: activeProv.dialect,
                        providerName: activeProv.name,
                        modelId: modelName,
                        size: 14,
                      ),
                      InkText.compact(
                        label,
                        color: theme.inkPrimary,
                        fontWeight: FontWeight.w600,
                        textDirection: TextDirection.ltr,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ).constrain(maxWidth: maxW).flexible,
                      if (explicitThinking) ...[
                        ColoredBox(
                          color: hairline,
                          child: const SizedBox(width: 1, height: 12),
                        ),
                        ThinkingDepthBars(
                          value: effort,
                          width: 14,
                          height: 11,
                          activeColor: isOff
                              ? theme.inkMuted
                              : theme.accentBrass,
                          mutedColor: theme.inkMuted.withValues(
                            alpha: theme.reducedEffects ? 0.55 : 0.34,
                          ),
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                        ),
                      ],
                      (open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                          .glyph(11, theme.inkMuted),
                    ], spacing: 6),
                  ),
                ).constrain(minHeight: 30),
              );
            },
          ),
        ),
      ),
    );
  }
}
