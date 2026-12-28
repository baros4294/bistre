import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart' show iconScaleOf;
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';
import 'bistre_live_status.dart';
import 'engraved_button.dart';
import 'ink_text.dart';
import 'ink_text_style.dart';

/// Visual density for [FolioEmptyState].
enum FolioEmptyStateDensity {
  /// Full pane or modal empty state (sidebar, global search, command palette, pinned modal).
  standard,

  /// Inline section or popover empty state (Studio Workbench sections, dropdowns, model picker).
  compact,
}

/// Architectural hairline-anchored empty state shared across Bistre surfaces.
///
/// Communicates empty or zero-match states with a directional start-edge rubric hairline,
/// an unboxed `.vec` glyph, concise copy, and an optional direct recovery action.
class FolioEmptyState extends StatelessWidget {
  const FolioEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.cue,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    this.secondaryActionLabel,
    this.onSecondaryAction,
    this.secondaryActionKey,
    this.density = FolioEmptyStateDensity.standard,
    this.emphasizeRail = false,
    this.padding,
    this.isHeader = false,
    this.announce = false,
    this.announceDebounce = BistreLiveStatus.defaultDebounce,
  });

  const FolioEmptyState.compact({
    super.key,
    required this.icon,
    required this.title,
    this.cue,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    this.secondaryActionLabel,
    this.onSecondaryAction,
    this.secondaryActionKey,
    this.emphasizeRail = false,
    this.padding,
    this.isHeader = false,
    this.announce = false,
    this.announceDebounce = BistreLiveStatus.defaultDebounce,
  }) : density = FolioEmptyStateDensity.compact;

  final BistreUiIcon icon;
  final String title;
  final String? cue;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Key? actionKey;
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;
  final Key? secondaryActionKey;
  final FolioEmptyStateDensity density;
  final bool emphasizeRail;
  final EdgeInsetsGeometry? padding;
  final bool isHeader;
  final bool announce;
  final Duration announceDebounce;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isCompact = density == FolioEmptyStateDensity.compact;
    final hasCue = cue != null && cue!.trim().isNotEmpty;
    final hasAction =
        actionLabel != null &&
        actionLabel!.trim().isNotEmpty &&
        onAction != null;
    final hasSecondaryAction =
        secondaryActionLabel != null &&
        secondaryActionLabel!.trim().isNotEmpty &&
        onSecondaryAction != null;
    final iconColor = emphasizeRail || hasAction
        ? BistreAccentOption.readableInk(
            theme.accentBrass,
            <Color>[theme.bgCanvas, theme.bgSurface, theme.bgElevated],
            theme.inkPrimary,
            minRatio: theme.reducedEffects ? 7.0 : 4.5,
          )
        : theme.inkSecondary;
    final rawIconSize = isCompact ? 13.0 : 15.0;
    final scaledIconSize = rawIconSize * iconScaleOf(context);
    final titleRole = isCompact
        ? InkTextRole.bodyCompact
        : InkTextRole.labelStrong;
    final titleColor = isCompact ? theme.inkSecondary : theme.inkPrimary;
    final titleStyle = resolveInkTextStyle(
      titleRole,
      theme,
      color: titleColor,
      boldText: MediaQuery.boldTextOf(context),
    );
    final firstLineHeight =
        MediaQuery.textScalerOf(context).scale(titleStyle.fontSize ?? 14.0) *
        (titleStyle.height ?? 1.38);
    final iconTopInset = ((firstLineHeight - scaledIconSize) / 2).clamp(
      0.0,
      double.infinity,
    );
    final contentIndent = scaledIconSize + BistreSpacing.s8;

    final fill = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.48),
            theme.bgCanvas,
          );
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    final body = DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: isCompact ? BistreRadius.chip : BistreRadius.card,
        border: Border.all(color: hairline),
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          isCompact ? 10 : BistreSpacing.s12,
          isCompact ? 8 : 10,
          isCompact ? 10 : BistreSpacing.s12,
          isCompact ? 8 : 10,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: isCompact ? 6 : BistreSpacing.s8,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: BistreSpacing.s8,
              children: [
                Padding(
                  padding: EdgeInsetsDirectional.only(top: iconTopInset),
                  child: icon.glyph(rawIconSize, iconColor),
                ),
                Expanded(
                  child: announce
                      ? BistreLiveStatus(
                          announcement: hasCue
                              ? '$title. ${cue!.trim()}'
                              : title,
                          debounce: announceDebounce,
                          child: InkText(
                            title,
                            role: titleRole,
                            color: titleColor,
                            isHeader: isHeader,
                          ),
                        )
                      : InkText(
                          title,
                          role: titleRole,
                          color: titleColor,
                          isHeader: isHeader,
                        ),
                ),
              ],
            ),
            if (hasCue)
              Padding(
                padding: EdgeInsetsDirectional.only(start: contentIndent),
                child: InkText.caption(cue!, color: theme.inkMuted),
              ),
            if (hasAction || hasSecondaryAction)
              Padding(
                padding: EdgeInsetsDirectional.only(
                  start: contentIndent,
                  top: 2,
                ),
                child: Wrap(
                  spacing: BistreSpacing.s8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (hasAction)
                      EngravedButton(
                        key: actionKey,
                        label: actionLabel!,
                        compact: true,
                        tonal: !isCompact,
                        onPressed: onAction,
                      ),
                    if (hasSecondaryAction)
                      EngravedButton(
                        key: secondaryActionKey,
                        label: secondaryActionLabel!,
                        compact: true,
                        onPressed: onSecondaryAction,
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );

    final effectivePadding =
        padding ??
        (isCompact
            ? const EdgeInsetsDirectional.symmetric(vertical: 6)
            : const EdgeInsetsDirectional.symmetric(
                horizontal: BistreSpacing.s16,
                vertical: 20,
              ));
    final framed = Padding(
      padding: effectivePadding,
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        heightFactor: 1,
        child: body,
      ),
    );
    return LayoutBuilder(
      builder: (_, constraints) => constraints.hasBoundedHeight
          ? SingleChildScrollView(child: framed)
          : framed,
    );
  }
}
