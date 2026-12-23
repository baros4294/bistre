import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Displays skills that were disabled or excluded from automatic model invocation (`A-061`).
Widget buildContextNotSentSkillsSection(
  BuildContext context,
  List<EngineSkillStateEntry> skillsState,
) {
  final skipped = skillsState
      .where((s) => s.notSent || !s.effectiveEnabled)
      .toList();
  if (skipped.isEmpty) return const SizedBox.shrink();
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 6,
    children: [
      const SizedBox.shrink(),
      const FolioDivider(),
      InkText.caption(
        l10n.t(L10nKey.chatContextNotSentSkills, {'count': skipped.length}),
        isHeader: true,
      ),
      for (final sk in skipped)
        Row(
          spacing: 8,
          children: [
            InkText.compact(
              sk.name,
              color: theme.inkMuted,
              singleLine: true,
            ).exp,
            InkText.caption(
              l10n.t(
                !sk.effectiveEnabled
                    ? L10nKey.skillsStateDisabled
                    : L10nKey.skillsStateNotSent,
              ),
              color: theme.inkMuted,
            ),
          ],
        ),
    ],
  );
}
