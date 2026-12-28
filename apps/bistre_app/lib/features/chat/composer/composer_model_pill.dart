import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../model_picker/model_picker_popover.dart';
import 'composer_popover_anchor.dart';
import 'thinking_control.dart';

const Map<ShortcutActivator, Intent> _kModelTriggerShortcuts = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
};

/// Quiet borderless model switcher placed directly on the composer dock surface.
/// Shows the provider mark, inline `Model · Effort` label (no colored pills),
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
    final effortLabel = supportsThinking
        ? thinkingDisplayLabel(l10n, effort)
        : '';
    final thinkingLabel = supportsThinking
        ? l10n.t(L10nKey.chatThinkingChip, {'level': effortLabel})
        : '';
    final switchLabel = l10n.t(L10nKey.chatFixSwitchModel);
    final tooltip = supportsThinking
        ? '$switchLabel ($thinkingLabel)'
        : switchLabel;
    final semantics = supportsThinking
        ? '$switchLabel: $label, $thinkingLabel'
        : '$switchLabel: $label';
    final maxW = widget.compact
        ? 96.0
        : (textScaleOf(context) >= 1.5 ? 164.0 : 220.0);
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
            shortcuts: _kModelTriggerShortcuts,
            pressScale: 0.97,
            hoverScale: 1.012,
            focusBorderRadius: BistreRadius.r6,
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
              return Listener(
                onPointerDown: (_) => _setPressed(true),
                onPointerUp: (_) => _setPressed(false),
                onPointerCancel: (_) => _setPressed(false),
                child: EaseDecoration(
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BistreRadius.chip,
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
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: label,
                              style: BistreTypography.bodyCompact(
                                theme.inkPrimary,
                                config: theme.typography,
                              ).copyWith(fontWeight: FontWeight.w600),
                            ),
                            if (supportsThinking)
                              TextSpan(
                                text: ' \u00B7 $effortLabel',
                                style: BistreTypography.bodyCompact(
                                  theme.inkMuted,
                                  config: theme.typography,
                                ).copyWith(fontWeight: FontWeight.w500),
                              ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textDirection: TextDirection.ltr,
                      ).constrain(maxWidth: maxW).flexible,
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
