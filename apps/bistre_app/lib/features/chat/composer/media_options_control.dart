import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_phone_controls.dart';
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
  final bool reduceMotionOverride;
  final bool compact;

  @override
  State<MediaOptionsControl> createState() => _MediaOptionsControlState();
}

class _MediaOptionsControlState extends State<MediaOptionsControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final summary = widget.value.summaryFor(l10n, widget.info);
    final full = l10n.t(L10nKey.chatMediaChip, <String, Object?>{
      'value': summary,
    });
    final active = widget.value.hasActiveFor(widget.info);
    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: ComposerGhostChip(
          label: widget.compact ? summary : full,
          semanticsLabel: widget.compact ? full : l10n.t(L10nKey.chatMediaHint),
          active: active,
          leading: BistreIcon(
            BistreUiIcon.sliders,
            size: 13,
            color: active ? theme.accentBrass : theme.inkSecondary,
          ),
          onPressed: _popover.toggle,
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final width = PopoverPlacement.popoverWidthFor(context, 360);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: true,
    );
    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: MediaQuery.sizeOf(context).height * 0.65,
    );
    final isPhone = isPhoneWidth(context);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _popover.hide,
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
          offset: Offset(shift, vertical.openBelow ? 8 : -8),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.06 : 0.06),
            fade: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: width,
                maxWidth: width,
                maxHeight: vertical.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12),
                borderRadius: 12,
                boxShadow: theme.floatingShadow,
                child: MediaOptionsPopoverBody(
                  info: widget.info,
                  value: widget.value,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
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
        child: Center(
          child: SizedBox(
            width: w,
            height: h,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.tiny,
                border: Border.all(color: theme.inkSecondary, width: 1.2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
