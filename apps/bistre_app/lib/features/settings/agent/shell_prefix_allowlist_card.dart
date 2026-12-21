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

/// Settings card listing locally saved workspace-scoped shell command prefixes.
class ShellPrefixAllowlistCard extends StatelessWidget {
  const ShellPrefixAllowlistCard({super.key, required this.controller});

  final FolioController controller;

  Widget _line(String text, InkTextRole role, Color? color) => OwnDirection(
    text: text,
    child: InkText(
      text,
      role: role,
      color: color,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final entries = [
      for (final ws in controller.shellPrefixAllowlist.entries)
        for (final prefix in ws.value) (ws.key, prefix),
    ];
    return BistreSettingsSection(
      anchorKey: 'agent.shell_allowlist',
      title: l10n.t(L10nKey.settingsAgentShellAllowlistTitle),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (entries.isEmpty)
                InkText(
                  l10n.t(L10nKey.settingsAgentShellAllowlistEmpty),
                  role: InkTextRole.bodyCompact,
                  color: theme.inkMuted,
                )
              else ...[
                for (final (ws, prefix) in entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        BistreIcon(
                          BistreUiIcon.terminal,
                          size: 13,
                          color: theme.accentBrass,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _line(prefix, InkTextRole.codeBlock, null),
                              _line(
                                ws,
                                InkTextRole.captionMeta,
                                theme.inkMuted,
                              ),
                            ],
                          ),
                        ),
                        BistreIconButton(
                          icon: BistreUiIcon.close,
                          size: 12,
                          dimension: 28,
                          semanticsLabel: l10n.t(
                            L10nKey.settingsAgentShellAllowlistRemove,
                          ),
                          onPressed: () => unawaited(
                            controller.removeShellPrefixAllowlistEntry(
                              ws,
                              prefix,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
                EngravedButton(
                  label: l10n.t(L10nKey.settingsAgentShellAllowlistClear),
                  compact: true,
                  onPressed: () =>
                      unawaited(controller.clearShellPrefixAllowlist()),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
