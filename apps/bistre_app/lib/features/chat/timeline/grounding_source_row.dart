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
  final title = source.title.isEmpty ? source.url : source.title;
  Widget actionBtn(BistreUiIcon icon, L10nKey k, VoidCallback fn) =>
      BistreIconButton(
        icon: icon,
        size: 13,
        dimension: 28,
        semanticsLabel: l10n.t(k),
        onPressed: fn,
      );
  return BistreActionRow(
    builder: (ctx, hovered, hasFocusWithin) {
      final actions = bistreRow([
        actionBtn(BistreUiIcon.globe, L10nKey.chatSourceOpen, onOpenLink),
        actionBtn(BistreUiIcon.copy, L10nKey.chatSourcesCopyUrl, onCopyLink),
      ]);
      final showQuiet =
          !quietDesktopActions ||
          !ViewportLayoutScope.isWideOf(ctx) ||
          hovered ||
          hasFocusWithin;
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
                        color: theme.accentBrass,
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
                OwnDirection(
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
            quietDesktopActions
                ? RestAccessibleActions(
                    visible: showQuiet,
                    collapseWhenHidden: false,
                    reduceMotionOverride: reduceMotionOverride,
                    child: actions,
                  )
                : actions,
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.start,
        ),
      );
    },
  );
}
