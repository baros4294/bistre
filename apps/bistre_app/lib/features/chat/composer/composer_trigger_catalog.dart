import 'package:flutter/widgets.dart' show TextDirection;

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_context_mentions.dart' show encodeComposerFileMention;
import 'composer_trigger_model.dart';

const _kContinueSpecs = [
  ('/continue', L10nKey.composerSlashContinueDesc, BistreUiIcon.reply),
  ('/guide', L10nKey.composerSlashGuideDesc, BistreUiIcon.refresh),
];

const _kIdleSpecs = [
  ('/fork', L10nKey.chatActionBranchNewChat, BistreUiIcon.branchTree),
];

const _kMentionSpecs = [
  ('@file:', '@file', L10nKey.composerMentionFileDesc, BistreUiIcon.document),
  ('@diff ', '@diff', L10nKey.composerMentionDiffDesc, BistreUiIcon.code),
  (
    '@memory ',
    '@memory',
    L10nKey.composerMentionMemoryDesc,
    BistreUiIcon.bookOpen,
  ),
  ('@thread:', '@thread', L10nKey.composerMentionThreadDesc, BistreUiIcon.chat),
  ('@mcp:', '@mcp', L10nKey.composerMentionMcpDesc, BistreUiIcon.server),
  ('@mount', '@mount', L10nKey.composerMentionMountDesc, BistreUiIcon.folder),
];

String _slashSettingDescription(
  BistreLocalizationController l10n,
  EngineSettingRowSpec row,
) {
  final label = l10n.tRawKey(row.labelKey);
  final hint = switch (row.control) {
    EngineToggleControlSpec() => 'on | off',
    EngineChoiceControlSpec(:final choices) when choices.isNotEmpty =>
      choices.map((c) => c.value).join(' | '),
    EngineSliderControlSpec(:final min, :final max) => '$min-$max',
    _ => '',
  };
  return hint.isEmpty ? label : '$label ($hint)';
}

/// Slash and mention suggestions offered by the composer, ranked by the Rust action stream.
List<ComposerTriggerItem> buildComposerTriggerItems(
  String prefix,
  String query,
  BistreLocalizationController l10n,
  FolioController ctrl,
) => buildComposerTriggerResult(prefix, query, l10n, ctrl).items;

List<ComposerTriggerItem> _buildSlashCandidates(
  BistreLocalizationController l10n,
  FolioController ctrl,
  String slashGroup,
  String skillsGroup,
) {
  final nodes = ctrl.visibleBranchNodes;
  final idle = !ctrl.isStreaming;
  final settingsGroup = l10n.t(L10nKey.sidebarSettings);
  final specs = [
    ('/compare', L10nKey.composerSlashCompareDesc, BistreUiIcon.branchTree),
    if (BistreHostBridge.desktop != null)
      ('/diff', L10nKey.composerSlashDiffDesc, BistreUiIcon.code),
    ('/clear', L10nKey.composerSlashClearDesc, BistreUiIcon.newChat),
    if (idle && nodes.any((n) => n.role == 'user'))
      ('/rewind', L10nKey.composerSlashRewindDesc, BistreUiIcon.rewind),
    ('/draft', L10nKey.composerSlashDraftDesc, BistreUiIcon.edit),
    if (nodes.isNotEmpty) ...[
      ('/btw', L10nKey.composerSlashBtwDesc, BistreUiIcon.chat),
      if (idle && nodes.last.role == 'assistant') ..._kContinueSpecs,
      if (idle) ..._kIdleSpecs,
    ],
  ];
  return [
    for (final (token, descKey, icon) in specs)
      ComposerTriggerItem(
        token: token,
        label: token.trimRight(),
        description: l10n.t(descKey),
        icon: icon,
        group: slashGroup,
      ),
    for (final sec in ctrl.settingsController.settingsProjection.sections)
      for (final row in sec.rows)
        if (row.slashVerb case final verb? when verb.startsWith('/'))
          ComposerTriggerItem(
            token: verb,
            label: verb,
            description: _slashSettingDescription(l10n, row),
            icon: BistreUiIcon.settings,
            group: settingsGroup,
          ),
    for (final s in ctrl.catalog.enabledInvokableSkills)
      ComposerTriggerItem(
        token: '/${s.name}',
        label: '/${s.name}',
        description: s.description,
        icon: BistreUiIcon.think,
        badge: skillsGroup,
        group: skillsGroup,
      ),
  ];
}

List<ComposerTriggerItem> _buildMentionCandidates(
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final mentionGroup = l10n.t(L10nKey.composerMentionTitle);
  final filesGroup = l10n.t(L10nKey.studioTabFiles);
  final chatsGroup = l10n.t(L10nKey.sidebarTabChat);
  final mcpGroup = l10n.t(L10nKey.chatContextMcpPageTitle);
  final rootPath = ctrl.workspaceRootPath.trim();
  return [
    for (final (token, label, descKey, icon) in _kMentionSpecs)
      ComposerTriggerItem(
        token: token,
        label: label,
        description: l10n.t(descKey),
        icon: icon,
        group: mentionGroup,
      ),
    for (final (name, isDir) in ctrl.threadWorkspaceController.workspaceEntries)
      () {
        final encoded = encodeComposerFileMention(name, isDirectory: isDir);
        return ComposerTriggerItem(
          token: encoded.token,
          cursorOffset: encoded.cursorOffset,
          label: '@file:$name',
          description: rootPath,
          icon: isDir ? BistreUiIcon.folder : BistreUiIcon.document,
          group: filesGroup,
          descriptionDirection: TextDirection.ltr,
        );
      }(),
    for (final t
        in ctrl.threads.where((t) => t.id != ctrl.activeThread?.id).take(5))
      ComposerTriggerItem(
        token: '@thread:${t.id} ',
        label: '@thread:${t.title}',
        description: t.id,
        icon: BistreUiIcon.chat,
        group: chatsGroup,
      ),
    for (final srv in ctrl.mcpServers.where((s) => s.enabled))
      ComposerTriggerItem(
        token: '@mcp:${srv.id} ',
        label: '@mcp:${srv.name}',
        description: srv.id,
        icon: BistreUiIcon.server,
        group: mcpGroup,
      ),
  ];
}

/// Ranked slash and mention suggestions paired with the unfiltered candidate count.
({List<ComposerTriggerItem> items, int totalCount}) buildComposerTriggerResult(
  String prefix,
  String query,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final isSlash = prefix == '/';
  final skillsGroup = l10n.t(L10nKey.skillsHubTitle);
  final filesGroup = l10n.t(L10nKey.studioTabFiles);
  final candidates = isSlash
      ? _buildSlashCandidates(
          l10n,
          ctrl,
          l10n.t(L10nKey.composerSlashTitle),
          skillsGroup,
        )
      : _buildMentionCandidates(l10n, ctrl);
  final trigger = isSlash ? ActionTriggerKind.slash : ActionTriggerKind.mention;
  final inputs = [
    for (var i = 0; i < candidates.length; i++)
      ActionItemInput(
        id: '$i',
        trigger: trigger,
        source: isSlash
            ? (candidates[i].group == skillsGroup
                  ? ActionSourceKind.skill
                  : ActionSourceKind.slashCommand)
            : (candidates[i].group != filesGroup
                  ? ActionSourceKind.mentionKind
                  : ActionSourceKind.workspaceFile),
        token: candidates[i].token,
        label: candidates[i].label,
        description: candidates[i].description,
        badge: candidates[i].badge ?? '',
      ),
  ];
  final proj = queryActionStream(trigger: trigger, query: query, items: inputs);
  return (
    items: [
      for (final item in proj.items)
        if (int.tryParse(item.id) case final idx?
            when idx >= 0 && idx < candidates.length)
          candidates[idx],
    ],
    totalCount: candidates.length,
  );
}
