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
import '../../shell/chrome/model_picker_popover.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_phone_controls.dart'
    show ComposerQuietControlsScope, ComposerTrayPillScope;
import 'composer_popover_anchor.dart';

/// Ergonomic model switcher pill placed directly inside the composer control bar.
/// Shows the clean model name (without `"model on provider"` clutter) and opens
/// the searchable [ModelPickerPopover] with inline reasoning effort control.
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
    final tonal = ComposerTrayPillScope.isTonal(context);
    final quiet = ComposerQuietControlsScope.isQuiet(context);
    final quietResting = quiet && !theme.reducedEffects;
    final maxW = widget.compact ? (quietResting ? 124.0 : 108.0) : 148.0;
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
        minSize: widget.compact ? minTapTarget : 32,
        child: HoverHint(
          message: l10n.t(L10nKey.chatFixSwitchModel),
          child: BistreInteractive(
            key: const Key('composer_model_switcher'),
            semanticsLabel: '${l10n.t(L10nKey.chatFixSwitchModel)}: $label',
            expanded: open,
            pressScale: 0.97,
            showDefaultFocusRing: false,
            onTap: _popoverCtrl.toggle,
            builder: (_, hovered, focused) {
              final restingBg = quietResting
                  ? const Color(0x00000000)
                  : tonal
                  ? theme.bgElevated
                  : theme.reducedEffects
                  ? theme.bgSurface
                  : theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.65 : 0.78,
                    );
              final Border? border = focused
                  ? Border.all(color: theme.accentBrass, width: 2)
                  : open
                  ? Border.all(color: theme.accentBrass.withValues(alpha: 0.5))
                  : quietResting
                  ? null
                  : Border.all(
                      color: (tonal || theme.reducedEffects)
                          ? theme.borderControl
                          : theme.borderHairline,
                    );
              return EaseDecoration(
                decoration: BoxDecoration(
                  color: open
                      ? BistreHsv.blendOver(
                          theme.accentBrass.withValues(
                            alpha: theme.isDark ? 0.18 : 0.12,
                          ),
                          theme.bgElevated,
                        )
                      : hovered
                      ? (quietResting
                            ? theme.hoverTint
                            : BistreHsv.blendOver(theme.hoverTint, restingBg))
                      : restingBg,
                  borderRadius: BorderRadius.all(
                    Radius.circular(quietResting ? 8 : 10),
                  ),
                  border: border,
                ),
                child:
                    (quietResting
                            ? BistreSpacing.steb(4, 4, 4, 4)
                            : BistreSpacing.steb(9, 6, 8, 6))
                        .pad(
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
                              l10n.isolate(label),
                              color: theme.inkPrimary,
                              fontWeight: FontWeight.w600,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ).constrain(maxWidth: maxW).flexible,
                            (open
                                    ? BistreUiIcon.chevronUp
                                    : BistreUiIcon.chevronDown)
                                .glyph(11, theme.inkMuted),
                          ], spacing: quietResting ? 5 : 6),
                        ),
              );
            },
          ),
        ),
      ),
    );
  }
}
