import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';

/// Shared removable monospace row used by Workspace Folders and Allowed Shell Command Prefixes.
Widget buildAgentRemovableListRow(
  BistreThemeData t, {
  required BistreUiIcon icon,
  required String title,
  String? subtitle,
  required String removeLabel,
  required VoidCallback onRemove,
}) {
  Widget line(String text, InkTextRole role, [Color? color]) => OwnDirection(
    text: text,
    child: InkText(
      text,
      role: role,
      color: color,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );
  return Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      children: [
        BistreIcon(icon, size: 13, color: t.accentBrass),
        const SizedBox(width: 8),
        Expanded(
          child: subtitle == null
              ? line(title, InkTextRole.codeBlock)
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    line(title, InkTextRole.codeBlock),
                    line(subtitle, InkTextRole.captionMeta, t.inkMuted),
                  ],
                ),
        ),
        BistreIconButton(
          icon: BistreUiIcon.close,
          size: 12,
          dimension: 28,
          semanticsLabel: removeLabel,
          onPressed: onRemove,
        ),
      ],
    ),
  );
}

/// Settings card listing locally saved workspace-scoped shell command prefixes.
class ShellPrefixAllowlistCard extends StatelessWidget {
  const ShellPrefixAllowlistCard({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final entries = [
      for (final ws in controller.shellPrefixAllowlist.entries)
        for (final p in ws.value) (ws.key, p),
    ];
    return BistreSettingsSection(
      anchorKey: 'agent.shell_allowlist',
      title: l.t(L10nKey.settingsAgentShellAllowlistTitle),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          child: entries.isEmpty
              ? InkText(
                  l.t(L10nKey.settingsAgentShellAllowlistEmpty),
                  role: InkTextRole.bodyCompact,
                  color: t.inkMuted,
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (ws, p) in entries)
                      buildAgentRemovableListRow(
                        t,
                        icon: BistreUiIcon.terminal,
                        title: p,
                        subtitle: ws,
                        removeLabel: l.t(
                          L10nKey.settingsAgentShellAllowlistRemove,
                        ),
                        onRemove: () => unawaited(
                          controller.removeShellPrefixAllowlistEntry(ws, p),
                        ),
                      ),
                    const SizedBox(height: 4),
                    EngravedButton(
                      label: l.t(L10nKey.settingsAgentShellAllowlistClear),
                      compact: true,
                      onPressed: () =>
                          unawaited(controller.clearShellPrefixAllowlist()),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
