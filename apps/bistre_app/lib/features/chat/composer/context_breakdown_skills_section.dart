import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Displays skills that were disabled or excluded from automatic model invocation (`A-061`).
class ContextNotSentSkillsSection extends StatelessWidget {
  const ContextNotSentSkillsSection({super.key, required this.skillsState});

  final List<EngineSkillStateEntry> skillsState;

  @override
  Widget build(BuildContext context) {
    final skipped = skillsState
        .where((s) => s.notSent || !s.effectiveEnabled)
        .toList();
    if (skipped.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        const FolioDivider(),
        const SizedBox(height: 6),
        InkText(
          l10n.t(L10nKey.chatContextNotSentSkills, {'count': skipped.length}),
          role: InkTextRole.captionMeta,
          isHeader: true,
        ),
        for (final sk in skipped)
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 3),
            child: Row(
              children: [
                Expanded(
                  child: InkText(
                    sk.name,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                InkText(
                  l10n.t(
                    !sk.effectiveEnabled
                        ? L10nKey.skillsStateDisabled
                        : L10nKey.skillsStateNotSent,
                  ),
                  role: InkTextRole.captionMeta,
                  color: theme.inkMuted,
                ),
              ],
            ),
          ),
      ],
    );
  }
}
