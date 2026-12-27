import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineGroundingSource;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/content_direction.dart';

const double _kGroundingRubricWidth = 2.5;

/// Editorial grounding source row: fixed-width `[index]`, title, host, optional `Turn N`,
/// cited excerpt with hairline quote rule, Open, and Copy link.
Widget buildGroundingSourceRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineGroundingSource source,
  int? citationIndex,
  required VoidCallback onOpenLink,
  required VoidCallback onCopyLink,
  int? turnNumber,
  bool quietDesktopActions = false,
  bool reduceMotionOverride = false,
}) {
  final cited = source.citedText;
  final isRawUrlTitle = source.title.isEmpty;
  final title = isRawUrlTitle ? source.url : source.title;
  final indexInk = theme.reducedEffects
      ? theme.inkPrimary
      : BistreAccentOption.readableInk(theme.accentBrass, [
          theme.bgCanvas,
        ], theme.inkPrimary);
  return BistreActionRow(
    builder: (ctx, hovered, hasFocusWithin) {
      final showQuiet =
          !quietDesktopActions ||
          !ViewportLayoutScope.isWideOf(ctx) ||
          hovered ||
          hasFocusWithin;
      final reduceMotion =
          reduceMotionOverride || BistreMotion.shouldReduceMotion(ctx);
      Widget buildActions(double alphaScale) {
        final iconColor = theme.inkSecondary.withValues(
          alpha: theme.inkSecondary.a * alphaScale,
        );
        return bistreRow([
          BistreIconButton(
            icon: BistreUiIcon.globe,
            size: 13,
            dimension: 28,
            color: iconColor,
            deferChrome: true,
            semanticsLabel: l10n.t(L10nKey.chatSourceOpen),
            onPressed: onOpenLink,
          ),
          BistreCopyIconButton(
            dimension: 28,
            color: iconColor,
            copiedColor: theme.statusOk,
            deferChrome: true,
            semanticsLabel: l10n.t(L10nKey.chatSourcesCopyUrl),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            onCopy: onCopyLink,
          ),
        ]);
      }

      return bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.control,
        border: hasFocusWithin ? theme.accentBrass : null,
        padding: BistreSpacing.steb(4, 9, 2, 9),
        child: bistreRow(
          [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 22),
              child: BistreSpacing.only(t: 1).pad(
                citationIndex != null
                    ? InkText.caption(
                        '[$citationIndex]',
                        color: indexInk,
                        fontWeight: FontWeight.w500,
                        tabularFigures: true,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      )
                    : const BistreIcon.accent(BistreUiIcon.globe, size: 13),
              ),
            ),
            const SizedBox(width: 6),
            bistreColumn(
              [
                isRawUrlTitle
                    ? InkText.label(
                        title,
                        color: theme.inkPrimary,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      )
                    : OwnDirection(
                        text: title,
                        child: InkText.label(
                          title,
                          color: theme.inkPrimary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                bistreRow(
                  [
                    InkText.caption(
                      source.host,
                      color: theme.inkMuted,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ).flexible,
                    if (turnNumber != null)
                      InkText.caption(
                        l10n.t(L10nKey.chatSourcesTurnLabel, {
                          'turn': turnNumber,
                        }),
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      ),
                  ],
                  spacing: 6,
                  max: true,
                ),
                if (cited != null && cited.isNotEmpty)
                  BistreSpacing.only(t: 5).pad(
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: BorderDirectional(
                          start: BorderSide(
                            color: theme.reducedEffects
                                ? theme.borderControl
                                : theme.borderHairline,
                            width: _kGroundingRubricWidth,
                          ),
                        ),
                      ),
                      child: BistreSpacing.only(s: 8).pad(
                        InkText.compact(
                          cited,
                          color: theme.inkSecondary,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
              ],
              spacing: 2,
              start: true,
            ).exp,
            if (!quietDesktopActions)
              buildActions(1.0)
            else if (reduceMotion)
              buildActions(showQuiet ? 1.0 : 0.0)
            else
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: showQuiet ? 1.0 : 0.0),
                duration: BistreMotion.micro,
                curve: BistreMotion.easeOut,
                builder: (_, alphaScale, _) => buildActions(alphaScale),
              ),
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.start,
        ),
      );
    },
  );
}
