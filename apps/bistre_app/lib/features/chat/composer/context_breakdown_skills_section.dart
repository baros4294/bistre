import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Displays skills that were disabled or excluded from automatic model invocation
/// using the editorial hairline ledger grammar shared with `ContextBreakdownPanel`.
Widget buildContextNotSentSkillsSection(
  BuildContext context,
  List<EngineSkillStateEntry> skillsState,
) {
  final skipped = skillsState
      .where((s) => s.notSent || !s.effectiveEnabled)
      .toList();
  if (skipped.isEmpty) return const SizedBox.shrink();
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return bistreColumn([
    const FolioDivider(),
    BistreSpacing.only(t: 10, b: 4).pad(
      InkText(
        l10n.t(L10nKey.chatContextNotSentSkills, {'count': skipped.length}),
        role: InkTextRole.sectionEyebrow,
        color: theme.inkMuted,
        isHeader: true,
      ),
    ),
    for (var i = 0; i < skipped.length; i++) ...[
      if (i > 0) const FolioDivider(),
      BistreSpacing.symV(5).pad(
        bistreRow(
          [
            InkText.compact(
              l10n.isolate(skipped[i].name),
              color: theme.inkSecondary,
              singleLine: true,
            ).exp,
            InkText.caption(
              l10n.t(
                !skipped[i].effectiveEnabled
                    ? L10nKey.skillsStateDisabled
                    : L10nKey.skillsStateNotSent,
              ),
              color: theme.inkMuted,
              singleLine: true,
            ),
          ],
          spacing: BistreSpacing.s12,
          max: true,
        ),
      ),
    ],
  ]);
}
