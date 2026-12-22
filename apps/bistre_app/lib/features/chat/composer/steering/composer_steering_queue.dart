import 'package:flutter/widgets.dart';

import '../../../../bridge/bistre_engine.dart';
import '../../../../design/primitives/bistre_icons.dart';
import '../../../../design/primitives/ink_primitives.dart';
import '../../../../design/theme/bistre_theme.dart';
import '../../../../l10n/bistre_localizations.dart';
import '../../../../l10n/l10n_keys.g.dart';

/// Queued steering & follow-up banner rendered above the composer input.
class ComposerSteeringQueue extends StatelessWidget {
  const ComposerSteeringQueue({
    super.key,
    required this.items,
    required this.onEdit,
    required this.onPromote,
    required this.onRemove,
  });

  final List<EngineSteeringMessage> items;
  final void Function(EngineSteeringMessage item) onEdit, onPromote;
  final void Function(String steeringId) onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    Widget btn(String k, L10nKey lbl, VoidCallback fn) => EngravedButton(
      key: ValueKey<String>(k),
      label: l10n.t(lbl),
      compact: true,
      onPressed: fn,
    );
    return bistrePanel(
      theme.bgSurface.withValues(alpha: 0.65),
      radius: const BorderRadius.vertical(top: Radius.circular(15)),
      child: BistreSpacing.steb(BistreSpacing.s12, 8, 8, 8).pad(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: [
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: WaxSealBadge(
                label: l10n.t(L10nKey.composerSteerQueued, {
                  'count': items.length,
                }),
                status: WaxSealStatus.warn,
              ),
            ),
            for (final item in items)
              Row(
                spacing: 5,
                children: [
                  WaxSealBadge(
                    key: ValueKey<String>('steering_lane_${item.id}'),
                    label: l10n.t(
                      item.isSteerLane
                          ? L10nKey.composerSteerLaneSteer
                          : L10nKey.composerSteerLaneFollowUp,
                    ),
                    status: item.isSteerLane
                        ? WaxSealStatus.warn
                        : WaxSealStatus.neutral,
                  ),
                  InkText.caption(
                    item.content,
                    color: theme.inkPrimary,
                    singleLine: true,
                  ).exp,
                  btn(
                    'steering_edit_${item.id}',
                    L10nKey.chatActionEdit,
                    () => onEdit(item),
                  ),
                  if (!item.isSteerLane)
                    btn(
                      'steering_promote_${item.id}',
                      L10nKey.composerSteerNextAction,
                      () => onPromote(item),
                    ),
                  bistreCloseButton(
                    l10n.t(L10nKey.shellRemove),
                    () => onRemove(item.id),
                    size: 12,
                    dimension: 22,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
