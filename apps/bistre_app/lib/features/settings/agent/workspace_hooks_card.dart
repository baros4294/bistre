import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Maps a Rust `HookEventKind` string (PascalCase or snake_case) to its
/// plain-language localized [L10nKey] trigger label.
L10nKey workspaceHookEventKey(String event) =>
    switch (event.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '')) {
      'pretooluse' => L10nKey.settingsAgentHooksEventPreToolUse,
      'posttooluse' => L10nKey.settingsAgentHooksEventPostToolUse,
      'runfinished' => L10nKey.settingsAgentHooksEventRunFinished,
      'runfailed' => L10nKey.settingsAgentHooksEventRunFailed,
      _ => L10nKey.settingsAgentHooksEventOther,
    };

/// A folder's hooks file for review: each hook's event, tool filter, and command, then
/// Allow. Hooks run only once the user allowed exactly this file (core checks its digest).
/// Settings > Agent shows the app folder's hooks; Settings > Projects a project folder's.
class WorkspaceHooksCard extends StatelessWidget {
  const WorkspaceHooksCard({
    super.key,
    required this.hooks,
    required this.onAllow,
  });

  final EngineWorkspaceHooksStatus hooks;
  final VoidCallback onAllow;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsAgentHooksTitle),
      children: [
        BistreSpacing.steb(
          16,
          12,
          16,
          4,
        ).pad(InkText.caption(l10n.t(L10nKey.settingsAgentHooksBody))),
        for (final hook in hooks.hooks)
          BistreSettingRow(
            label: l10n.joinMeta(<String>[
              l10n.t(workspaceHookEventKey(hook.event)),
              if (hook.toolFilter case final f? when f.isNotEmpty)
                bidiIsolateLtr(f),
            ]),
            description: bidiIsolateLtr(hook.command),
          ),
        BistreSettingRow(
          label: l10n.t(
            hooks.approved
                ? L10nKey.settingsAgentHooksAllowed
                : L10nKey.settingsAgentHooksPending,
          ),
          trailing: hooks.approved
              ? null
              : EngravedButton(
                  label: l10n.t(L10nKey.settingsAgentHooksAllow),
                  primary: true,
                  compact: true,
                  onPressed: onAllow,
                ),
        ),
      ],
    );
  }
}
