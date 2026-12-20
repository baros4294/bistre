import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/scroll_edge_fade.dart';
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
        child: ValueListenableBuilder<bool>(
          valueListenable: _popover.openListenable,
          builder: (_, isOpen, _) => ComposerGhostChip(
            label: widget.compact ? summary : full,
            semanticsLabel: widget.compact
                ? full
                : l10n.t(L10nKey.chatMediaHint),
            active: active,
            expanded: isOpen,
            leading: BistreIcon(
              BistreUiIcon.sliders,
              size: 13,
              color: active ? theme.accentBrass : theme.inkSecondary,
            ),
            onPressed: _popover.toggle,
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    return BistreAnchoredPopover(
      anchorContext: this.context,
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
