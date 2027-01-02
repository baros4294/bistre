import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart' show oklchSurfaceState;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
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
import 'composer_phone_controls.dart'
    show ComposerPopoverAnchorScope, buildComposerInteractivePill;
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
    this.headerEmbedded = false,
  });

  final FolioController controller;
  final bool compact;
  final bool headerEmbedded;

  @override
  State<ComposerModelPill> createState() => _ComposerModelPillState();
}

class _ComposerModelPillState extends State<ComposerModelPill> {
  final FolioOverlayController _popoverCtrl = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final GlobalKey _anchorKey = GlobalKey();

  @override
  void dispose() {
    _popoverCtrl.dispose();
    super.dispose();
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
    final supportsThinking = supportsThinkingForModel(
      ctrl.diagnosticsController.activeModelInfo,
    );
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
        ? 240.0
        : (textScaleOf(context) >= 1.5 ? 260.0 : 280.0);
    final reducedMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    );
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final showEffortInline = supportsThinking && !widget.compact;
    return anchoredPopoverTrigger(
      targetKey: _anchorKey,
      controller: _popoverCtrl,
      link: _link,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      overlayBuilder: (_) => ModelPickerPopover(
        controller: ctrl,
        link: _link,
        anchorKey: _anchorKey,
        verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(context),
        preferBelow: false,
        onDismiss: _popoverCtrl.hide,
      ),
      builder: (_, open) {
        final interactive = HoverHint(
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
            stateBuilder: (_, hovered, _, pressed) {
              final isDesktopDeckPill =
                  !widget.headerEmbedded && !widget.compact;
              final baseFill = isDesktopDeckPill
                  ? oklchSurfaceState(
                      open
                          ? theme.activeSelectionFill(theme.bgElevated)
                          : theme.bgElevated,
                      theme,
                      hovered: hovered,
                      pressed: pressed,
                    )
                  : null;
              final pressedFill = theme.reducedEffects
                  ? theme.hoverTint
                  : BistreHsv.blendOver(
                      theme.hoverTint,
                      theme.bgSurface.withValues(
                        alpha: theme.isDark ? 0.55 : 0.65,
                      ),
                    );
              final innerContent =
                  (widget.headerEmbedded
                          ? BistreSpacing.steb(0, 1, 4, 1)
                          : widget.compact
                          ? BistreSpacing.xy(4, 4)
                          : BistreSpacing.steb(9, 5, 8, 5))
                      .pad(
                        bistreRow([
                          LabIcon(
                            iconSlug: activeProv.iconSlug,
                            customIconPath: activeProv.customIconPath,
                            dialect: activeProv.dialect,
                            providerName: activeProv.name,
                            modelId: modelName,
                            size: widget.headerEmbedded ? 12 : 14,
                          ),
                          Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textDirection: TextDirection.ltr,
                            style:
                                (widget.headerEmbedded
                                        ? BistreTypography.captionMeta(
                                            theme.inkSecondary,
                                            config: theme.typography,
                                          )
                                        : BistreTypography.bodyCompact(
                                            theme.inkPrimary,
                                            config: theme.typography,
                                          ))
                                    .copyWith(
                                      fontWeight: widget.headerEmbedded
                                          ? FontWeight.w500
                                          : FontWeight.w600,
                                    ),
                          ).constrain(maxWidth: maxW).flexible,
                          if (showEffortInline) ...[
                            SizedBox(
                              width: 1,
                              height: 12,
                              child: ColoredBox(color: hairline),
                            ),
                            Text(
                              effortLabel,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              style: BistreTypography.bodyCompact(
                                isExplicitThinkingValue(effort)
                                    ? theme.accentBrass
                                    : theme.inkMuted,
                                config: theme.typography,
                              ).copyWith(fontWeight: FontWeight.w500),
                            ),
                          ],
                          VSyncDisclosureChevron(
                            open: open,
                            vertical: true,
                            size: widget.headerEmbedded ? 11 : 12,
                            color: theme.inkMuted,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                          ),
                        ], spacing: widget.compact ? 4 : 6),
                      );
              final isRaisedKeycap = isDesktopDeckPill && !theme.reducedEffects;
              final keycapBorder = open
                  ? theme.accentBrass
                  : (hovered
                        ? BistreHsv.blendOver(
                            theme.accentBrass.withValues(
                              alpha: theme.isDark ? 0.36 : 0.28,
                            ),
                            folioBorderColor(theme),
                          )
                        : folioBorderColor(theme));
              return Center(
                widthFactor: 1.0,
                heightFactor: 1.0,
                child:
                    (isRaisedKeycap
                            ? DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: folioCardSurfaceGradient(
                                    theme,
                                    base: baseFill,
                                  ),
                                  borderRadius: BistreRadius.chip,
                                  border: Border.all(color: keycapBorder),
                                  boxShadow: pressed
                                      ? folioCardPressedShadows(theme)
                                      : folioKeycapShadows(theme),
                                ),
                                child: ClipRRect(
                                  borderRadius: BistreRadius.chip,
                                  child: Folio3DBevelOverlay(
                                    radius: BistreRadius.chip,
                                    child: innerContent,
                                  ),
                                ),
                              )
                            : buildComposerInteractivePill(
                                theme,
                                open: open,
                                hovered: hovered,
                                reducedMotion: reducedMotion,
                                accent: theme.accentBrass,
                                restFill: pressed ? pressedFill : baseFill,
                                restBorder: isDesktopDeckPill ? hairline : null,
                                bordered:
                                    isDesktopDeckPill ||
                                    open ||
                                    ((hovered || pressed) &&
                                        theme.reducedEffects),
                                child: innerContent,
                              ))
                        .constrain(minHeight: widget.headerEmbedded ? 18 : 32),
              );
            },
          ),
        );
        return widget.headerEmbedded
            ? interactive
            : AdaptiveTapTarget(compact: true, child: interactive);
      },
    );
  }
}
