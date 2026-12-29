import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineGroundingSource;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/content_direction.dart';

/// Grounding source row: fixed-width `[index]`, title, host, optional `Turn N`,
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
  final surfaces = <int>[theme.bgCanvas.toARGB32(), theme.bgSurface.toARGB32()];
  final indexInk = theme.reducedEffects
      ? theme.inkPrimary
      : Color(
          BistreContrast.ensureContrast(
            theme.accentBrass.toARGB32(),
            surfaces,
            towardArgb: theme.inkPrimary.toARGB32(),
            minApcaLc: 60.0,
          ),
        );
  final hostInk = Color(
    BistreContrast.ensureContrast(
      theme.inkMuted.toARGB32(),
      surfaces,
      towardArgb: theme.inkPrimary.toARGB32(),
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
      minApcaLc: theme.reducedEffects ? 75.0 : 55.0,
    ),
  );
  final turnLabel = turnNumber != null
      ? l10n.t(L10nKey.chatSourcesTurnLabel, {'turn': turnNumber})
      : null;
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
        padding: BistreSpacing.steb(4, 8, 2, 8),
        child: bistreRow(
          [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 28),
              child: BistreSpacing.only(t: 1).pad(
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: citationIndex != null
                      ? InkText.caption(
                          '[$citationIndex]',
                          color: indexInk,
                          fontWeight: FontWeight.w600,
                          tabularFigures: true,
                          singleLine: true,
                          textDirection: TextDirection.ltr,
                        )
                      : BistreUiIcon.globe.glyph(13, indexInk),
                ),
              ),
            ),
            const SizedBox(width: 8),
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
                bistreRow([
                  InkText.caption(
                    source.host,
                    color: hostInk,
                    singleLine: true,
                    textDirection: TextDirection.ltr,
                  ).flexible,
                  if (turnLabel != null) ...[
                    InkText.caption('·', color: hostInk, singleLine: true),
                    InkText.caption(
                      turnLabel,
                      color: hostInk,
                      tabularFigures: true,
                      singleLine: true,
                    ),
                  ],
                ], spacing: 6),
                if (cited != null && cited.isNotEmpty)
                  BistreSpacing.only(t: 5).pad(
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.recessedSurfaceOn(theme.bgSurface),
                        borderRadius: BistreRadius.chip,
                        border: Border.all(
                          color: theme.reducedEffects
                              ? theme.borderControl
                              : theme.borderHairline,
                        ),
                      ),
                      child: BistreSpacing.xy(10, 6).pad(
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
