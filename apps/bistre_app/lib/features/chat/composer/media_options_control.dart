import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_phone_controls.dart'
    show ComposerPopoverAnchorScope, buildComposerInteractivePill;
import 'media_options_models.dart';
import 'media_options_popover.dart';

export 'media_options_models.dart';

/// Composer chip `Format: ...` opening modality-scoped Image, Video, or Audio options.
class MediaOptionsControl extends StatefulWidget {
  const MediaOptionsControl({
    super.key,
    required this.info,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
    this.compact = false,
  });

  final EngineModelCatalogInfo info;
  final MediaOptions value;
  final ValueChanged<MediaOptions> onChanged;
  final bool reduceMotionOverride, compact;

  @override
  State<MediaOptionsControl> createState() => _MediaOptionsControlState();
}

class _MediaOptionsControlState extends State<MediaOptionsControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  void dispose() {
    _popover.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final summary = widget.value.summaryFor(l10n, widget.info);
    final full = l10n.t(L10nKey.chatMediaChip, {'value': summary});
    final active = widget.value.hasActiveFor(widget.info);
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final displayLabel = widget.compact ? summary : full;
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      reduceMotionOverride: widget.reduceMotionOverride,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => AdaptiveTapTarget(
        child: HoverHint(
          message: full,
          child: BistreInteractive(
            onTap: _popover.toggle,
            semanticsLabel: full,
            expanded: isOpen,
            pressScale: 0.96,
            hoverScale: 1.012,
            focusBorderRadius: BistreRadius.r6,
            builder: (_, hovered, _) => buildComposerInteractivePill(
              theme,
              open: isOpen,
              hovered: hovered,
              reducedMotion: reduced,
              accent: theme.accentBrass,
              bordered: isOpen || (hovered && theme.reducedEffects),
              child: BistreSpacing.xy(7, 4).pad(
                bistreRow([
                  BistreUiIcon.sliders.glyph(
                    13,
                    active ? theme.accentBrass : theme.inkSecondary,
                  ),
                  if (displayLabel.isNotEmpty)
                    InkText.label(
                      displayLabel,
                      softWrap: false,
                      color: active || isOpen
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                      singleLine: true,
                    ).flexible,
                ], spacing: 5),
              ),
            ).constrain(minHeight: 32),
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) => BistreAnchoredPopover(
    anchorContext: this.context,
    verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(this.context),
    link: _link,
    onDismiss: _popover.hide,
    preferredWidth: 360,
    preferredMaxHeight: MediaQuery.sizeOf(context).height * 0.65,
    reduceMotionOverride: widget.reduceMotionOverride,
    child: ScrollEdgeFade(
      child: MediaOptionsPopoverBody(
        info: widget.info,
        value: widget.value,
        reduceMotionOverride: widget.reduceMotionOverride,
        onChanged: widget.onChanged,
      ),
    ),
  );
}

/// A frame drawn at the shape's true proportions inside a 16 px square.
class MediaShapeGlyph extends StatelessWidget {
  const MediaShapeGlyph({super.key, required this.aspect});

  final double aspect;
  static const double _box = 16;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final safe = isPositiveFinite(aspect) ? aspect : 1.0;
    final w = safe >= 1 ? _box : (_box * safe).clamp(3.0, _box);
    final h = safe >= 1 ? (_box / safe).clamp(3.0, _box) : _box;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: _box,
        child: SizedBox(
          width: w,
          height: h,
          child: bistrePanel(
            null,
            radius: BistreRadius.tiny,
            border: theme.inkSecondary,
            borderWidth: 1.2,
          ),
        ).centered,
      ),
    );
  }
}
