import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'grounding_source_row.dart';

/// Accessible keyboard + touch tap surface for borderless activity timeline disclosure rows.
/// Reveals a quiet borderless tonal wash strictly on hover, press, or keyboard focus.
class ActivityRowTap extends StatelessWidget {
  const ActivityRowTap({
    super.key,
    required this.semanticsLabel,
    required this.onPressed,
    required this.child,
    this.expanded,
  });

  final String semanticsLabel;
  final VoidCallback? onPressed;
  final Widget child;
  final bool? expanded;

  @override
  Widget build(BuildContext context) {
    if (onPressed == null) return child;
    final theme = BistreTheme.of(context);
    return AdaptiveTapTarget(
      child: BistreInteractive(
        semanticsLabel: semanticsLabel,
        expanded: expanded,
        pressScale: 1.0,
        onTap: onPressed,
        builder: (_, hovered, focused) {
          final active = hovered || focused;
          return DecoratedBox(
            decoration: BoxDecoration(
              color: active ? theme.hoverTint : null,
              borderRadius: BistreRadius.chip,
            ),
            child: BistreSpacing.sym(4).pad(child),
          );
        },
      ),
    );
  }
}

/// Compact expandable `{count} Sources` drawer placed directly beneath an assistant reply
/// when built-in `web_fetch`/`web_search` or provider-native grounding supplied web sources.
class InlineSourcesDrawer extends StatefulWidget {
  const InlineSourcesDrawer({
    super.key,
    required this.sources,
    required this.onOpenLink,
    required this.onCopyLink,
    this.reduceMotionOverride = false,
  });

  final List<EngineGroundingSource> sources;
  final ValueChanged<String> onOpenLink, onCopyLink;
  final bool reduceMotionOverride;

  @override
  State<InlineSourcesDrawer> createState() => _InlineSourcesDrawerState();
}

class _InlineSourcesDrawerState extends State<InlineSourcesDrawer> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (widget.sources.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatSourcesDrawerLabel, {
      'count': widget.sources.length,
    });
    final iconInk = theme.reducedEffects
        ? theme.inkPrimary
        : Color(
            BistreContrast.ensureContrast(
              theme.accentBrass.toARGB32(),
              <int>[theme.bgCanvas.toARGB32()],
              towardArgb: theme.inkPrimary.toARGB32(),
              minApcaLc: 60.0,
            ),
          );
    final pillBg = theme.reducedEffects
        ? theme.bgSurface
        : (theme.isDark
              ? theme.bgElevated
              : BistreHsv.blendOver(
                  theme.bgSurface.withValues(alpha: 0.45),
                  theme.bgElevated,
                ));
    return const EdgeInsetsDirectional.only(top: 8).pad(
      bistreColumn([
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.reducedEffects ? pillBg : null,
            gradient: folioCardSurfaceGradient(theme, base: pillBg),
            borderRadius: BistreRadius.control,
            border: Border.all(color: folioBorderColor(theme)),
            boxShadow: folioKeycapShadows(theme),
          ),
          child: ClipRRect(
            borderRadius: BistreRadius.control,
            child: Folio3DBevelOverlay(
              radius: BistreRadius.control,
              child: EngravedButton(
                key: const Key('inline_sources_toggle'),
                label: label,
                semanticsLabel: label,
                expanded: _open,
                compact: true,
                borderless: true,
                quiet: true,
                icon: BistreUiIcon.globe,
                iconSize: 12,
                iconColor: iconInk,
                trailing: VSyncDisclosureChevron(
                  open: _open,
                  size: 11,
                  color: _open ? theme.inkSecondary : theme.inkMuted,
                  reduceMotionOverride: widget.reduceMotionOverride,
                ),
                onPressed: () => setState(() => _open = !_open),
              ),
            ),
          ),
        ),
        DisclosureReveal(
          open: _open,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: const EdgeInsetsDirectional.only(top: 6).pad(
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgElevated,
                borderRadius: BistreRadius.card,
                border: Border.all(color: folioBorderColor(theme)),
                boxShadow: folioCardShadows(theme),
              ),
              child:
                  const EdgeInsetsDirectional.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ).pad(
                    bistreColumn([
                      for (var i = 0; i < widget.sources.length; i++) ...[
                        if (i > 0) const FolioDivider(),
                        buildGroundingSourceRow(
                          theme,
                          l10n,
                          source: widget.sources[i],
                          citationIndex: i + 1,
                          quietDesktopActions: true,
                          reduceMotionOverride: widget.reduceMotionOverride,
                          onOpenLink: () =>
                              widget.onOpenLink(widget.sources[i].url),
                          onCopyLink: () =>
                              widget.onCopyLink(widget.sources[i].url),
                        ),
                      ],
                    ]),
                  ),
            ),
          ),
        ),
      ], start: true),
    );
  }
}
