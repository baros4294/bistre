import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Result card rendered inside `GlobalSearchModal` displaying the chat title,
/// speaker role, formatted timestamp, and matched snippet.
class GlobalSearchHitCard extends StatelessWidget {
  const GlobalSearchHitCard({
    super.key,
    required this.controller,
    required this.hit,
    required this.isSelected,
    required this.use24Hour,
    required this.onHoverEnter,
    required this.onTap,
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final bool isSelected;
  final bool use24Hour;
  final VoidCallback onHoverEnter;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final title = resolveGlobalSearchThreadTitle(controller, hit, l10n);
    final timestamp = formatGlobalSearchTimestamp(
      hit.createdAtMs,
      l10n,
      use24Hour: use24Hour,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: BistreInteractive(
        semanticsLabel: '$title, $roleLabel, $timestamp: ${hit.snippet}',
        selected: isSelected,
        onHoverChanged: (inside) {
          if (inside) onHoverEnter();
        },
        onTap: onTap,
        builder: (_, _, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: isSelected ? theme.bgSurface : null,
            borderRadius: BistreRadius.control,
            border: isSelected ? Border.all(color: theme.borderControl) : null,
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 8,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _HitHeaderRow(
                  title: title,
                  roleLabel: roleLabel,
                  timestamp: timestamp,
                  isSelected: isSelected,
                ),
                const SizedBox(height: 4),
                InkText(
                  hit.snippet,
                  role: InkTextRole.bodyCompact,
                  color: theme.inkSecondary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HitHeaderRow extends StatelessWidget {
  const _HitHeaderRow({
    required this.title,
    required this.roleLabel,
    required this.timestamp,
    required this.isSelected,
  });

  final String title;
  final String roleLabel;
  final String timestamp;
  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
      children: [
        BistreIcon(
          BistreUiIcon.chat,
          size: 13,
          color: isSelected ? theme.accentBrass : theme.inkSecondary,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: InkText(
            title,
            role: isSelected
                ? InkTextRole.labelStrong
                : InkTextRole.bodyCompact,
            color: theme.inkPrimary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 8),
        InkText(
          roleLabel,
          role: InkTextRole.captionMeta,
          color: theme.accentBrass,
        ),
        if (timestamp.isNotEmpty) ...[
          const SizedBox(width: 8),
          InkText(
            timestamp,
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
        ],
      ],
    );
  }
}

/// Desktop keyboard shortcut footer matching `CommandPalette`.
class GlobalSearchKeycapFooter extends StatelessWidget {
  const GlobalSearchKeycapFooter({super.key});

  static const String _kArrowsKey = '↑+↓';
  static const String _kEnterKey = 'Enter';
  static const String _kEscKey = 'Esc';

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const FolioDivider(),
        ColoredBox(
          color: theme.bgSurface,
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 14,
              vertical: 7,
            ),
            child: Row(
              children: [
                _searchKeycaps(theme, _kArrowsKey),
                const SizedBox(width: 10),
                _searchKeycaps(theme, _kEnterKey),
                const Spacer(),
                _searchKeycaps(theme, _kEscKey),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

String resolveGlobalSearchThreadTitle(
  FolioController ctrl,
  EngineSearchHit hit,
  BistreLocalizationController l10n,
) {
  final fromHit = hit.threadTitle.trim();
  if (fromHit.isNotEmpty) return fromHit;
  for (final t in ctrl.threads) {
    if (t.id == hit.threadId && t.title.trim().isNotEmpty) return t.title;
  }
  return l10n.t(L10nKey.shellThreadDefaultTitle);
}

String formatGlobalSearchTimestamp(
  int createdAtMs,
  BistreLocalizationController l10n, {
  required bool use24Hour,
}) {
  if (createdAtMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
  final mm = dt.month.toString().padLeft(2, '0');
  final dd = dt.day.toString().padLeft(2, '0');
  final clock = l10n.formatClockTime(dt, use24Hour: use24Hour);
  return '${dt.year}-$mm-$dd · $clock';
}

Widget _searchKeycaps(BistreThemeData theme, String combo) {
  final keys = combo.split('+');
  return Directionality(
    textDirection: TextDirection.ltr,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < keys.length; i++) ...[
          if (i > 0) const SizedBox(width: 3),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BistreRadius.chip,
              border: Border.all(color: theme.borderHairline),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 6,
                vertical: 2,
              ),
              child: Text(
                keys[i],
                style: BistreTypography.codeBlock(
                  theme.inkMuted,
                  config: theme.typography,
                ).copyWith(fontSize: 11, height: 14 / 11),
              ),
            ),
          ),
        ],
      ],
    ),
  );
}
