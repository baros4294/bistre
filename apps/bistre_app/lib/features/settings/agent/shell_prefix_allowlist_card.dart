import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/controls/bistre_two_press_confirm.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';

/// Shared removable monospace row used by Workspace Folders and Allowed Shell Command Prefixes.
Widget buildAgentRemovableListRow(
  BistreThemeData t,
  BistreUiIcon icon,
  String title, {
  String? subtitle,
  required String removeLabel,
  required VoidCallback onRemove,
}) => BistreSpacing.xy(BistreSpacing.s4, 10).pad(
  bistreRow([
    BistreIcon.accent(icon, size: 13),
    const SizedBox(width: 8),
    bistreColumn([
      for (final (s, r, c) in [
        (title, InkTextRole.codeBlock, null),
        if (subtitle != null) (subtitle, InkTextRole.captionMeta, t.inkMuted),
      ])
        OwnDirection(
          text: s,
          child: InkText(s, role: r, color: c, singleLine: true),
        ),
    ], start: true).exp,
    AdaptiveTapTarget(
      compact: true,
      child: bistreCloseButton(removeLabel, onRemove, size: 12),
    ),
  ], max: true),
);

/// Settings ledger listing locally saved workspace-scoped shell command prefixes.
class ShellPrefixAllowlistCard extends StatelessWidget {
  const ShellPrefixAllowlistCard({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context),
        l = BistreLocalizations.of(context),
        c = controller;
    final rows = [
      for (final e in c.threadWorkspaceController.shellPrefixAllowlist.entries)
        for (final p in e.value)
          buildAgentRemovableListRow(
            t,
            BistreUiIcon.terminal,
            p,
            subtitle: e.key,
            removeLabel: l.t(L10nKey.settingsAgentShellAllowlistRemove, {
              'prefix': p,
            }),
            onRemove: () => unawaited(
              c.threadWorkspaceController.removeShellPrefixAllowlistEntry(
                e.key,
                p,
              ),
            ),
          ),
    ];
    return BistreSettingsSection(
      anchorKey: 'agent.shell_allowlist',
      title: l.t(L10nKey.settingsAgentShellAllowlistTitle),
      children: [
        if (rows.isEmpty)
          BistreSpacing.xy(BistreSpacing.s4, 14).pad(
            FolioEmptyState.compact(
              icon: BistreUiIcon.terminal,
              title: l.t(L10nKey.settingsAgentShellAllowlistEmpty),
            ),
          )
        else ...[
          ...rows,
          BistreSpacing.xy(BistreSpacing.s4, 10).pad(
            AdaptiveTapTarget(
              compact: true,
              child: BistreTwoPressConfirmButton.labeled(
                key: const Key('shell_allowlist_clear_all'),
                label: l.t(L10nKey.settingsAgentShellAllowlistClear),
                confirmLabel: l.t(
                  L10nKey.settingsAgentShellAllowlistClearConfirm,
                ),
                icon: BistreUiIcon.trash,
                onConfirmed: () => unawaited(
                  c.threadWorkspaceController.clearShellPrefixAllowlist(),
                ),
              ),
            ).align(AlignmentDirectional.centerStart),
          ),
        ],
      ],
    );
  }
}
