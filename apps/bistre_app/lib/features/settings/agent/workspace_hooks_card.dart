import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsRubricRow;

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
Widget buildWorkspaceHooksCard(
  BistreLocalizationController l10n, {
  required EngineWorkspaceHooksStatus hooks,
  required VoidCallback onAllow,
}) => _WorkspaceHooksSection(l10n: l10n, hooks: hooks, onAllow: onAllow);

class _WorkspaceHooksSection extends StatelessWidget {
  const _WorkspaceHooksSection({
    required this.l10n,
    required this.hooks,
    required this.onAllow,
  });

  final BistreLocalizationController l10n;
  final EngineWorkspaceHooksStatus hooks;
  final VoidCallback onAllow;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rawStatus = hooks.approved ? theme.statusOk : theme.statusWarn;
    final railColor = theme.reducedEffects ? theme.borderControl : rawStatus;
    final statusInk = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsAgentHooksTitle),
      children: [
        BistreSpacing.steb(16, 10, 16, 6).pad(
          InkText.caption(
            l10n.t(L10nKey.settingsAgentHooksBody),
            color: theme.inkMuted,
          ),
        ),
        for (final hook in hooks.hooks)
          _WorkspaceHookRow(l10n: l10n, hook: hook, railColor: railColor),
        SettingsRubricRow(
          rubricKey: const Key('workspace_hooks_status_rail'),
          rubricColor: railColor,
          rubricInset: 6,
          padding: BistreSpacing.steb(12, 10, BistreSpacing.s4, 10),
          child: LabelControlLayout(
            gap: 8,
            stackGap: 6,
            label: bistreRow(
              [
                bistreDot(statusInk, 6),
                InkText.label(
                  l10n.t(
                    hooks.approved
                        ? L10nKey.settingsAgentHooksAllowed
                        : L10nKey.settingsAgentHooksPending,
                  ),
                  color: statusInk,
                ).exp,
              ],
              spacing: 8,
              max: true,
            ),
            control: hooks.approved
                ? const SizedBox.shrink()
                : AdaptiveTapTarget(
                    compact: true,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentHooksAllow),
                      primary: true,
                      compact: true,
                      onPressed: onAllow,
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

class _WorkspaceHookRow extends StatelessWidget {
  const _WorkspaceHookRow({
    required this.l10n,
    required this.hook,
    required this.railColor,
  });

  final BistreLocalizationController l10n;
  final EngineWorkspaceHook hook;
  final Color railColor;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsRubricRow(
      rubricKey: ValueKey<String>(
        'workspace_hook_rail_${hook.event}_${hook.command}',
      ),
      rubricColor: railColor,
      rubricInset: 6,
      padding: BistreSpacing.steb(12, 10, BistreSpacing.s4, 10),
      child: bistreColumn(
        [
          InkText.label(
            l10n.joinMeta(<String>[
              l10n.t(workspaceHookEventKey(hook.event)),
              if (hook.toolFilter case final f? when f.isNotEmpty)
                bidiIsolateLtr(f),
            ]),
            color: theme.inkPrimary,
          ),
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              bidiIsolateLtr(hook.command),
              role: InkTextRole.codeBlock,
              color: theme.inkSecondary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
        spacing: 3,
        start: true,
      ),
    );
  }
}
