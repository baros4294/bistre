import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../../bridge/bistre_engine.dart';
import '../../../../l10n/l10n_keys.g.dart';
import '../../../../platform/desktop_host.dart';
import '../../../chat/timeline/tool_timeline_view.dart';
import '../../../settings/agent/mcp_permission_helpers.dart'
    show loadCachedMcpToolsForServers;
import '../folio_controller_base.dart';
import '../folio_controller_models.dart';
import '../kv_persistence_helper.dart';

/// Resolves a sent attachment's absolute on-disk path under the active data directory.
String resolveSentAttachmentPath(
  FolioControllerBase ctrl,
  EngineNodeAttachment attachment,
) {
  final dir =
      ctrl.catalog.storageStats?.dataDir ?? ctrl.session.bootDataDir ?? '';
  final sep = Platform.pathSeparator;
  final rel = attachment.blobRelPath.replaceAll('/', sep);
  return dir.isEmpty ? rel : '$dir$sep$rel';
}

/// Builds a [ComposerAttachment] preview descriptor for a previously sent message attachment.
ComposerAttachment buildSentAttachmentPreview(
  FolioControllerBase ctrl,
  EngineNodeAttachment attachment,
) => ComposerAttachment(
  id: attachment.blobRelPath,
  name: attachment.name,
  mimeType: attachment.mimeType,
  path: resolveSentAttachmentPath(ctrl, attachment),
  sizeBytes: attachment.sizeBytes,
  isImage: attachment.mimeType.startsWith('image/'),
);

const _kSkipDirs = <String>{'node_modules', 'target', 'build'};

Future<void> _scanWorkspaceDir(
  Directory dir,
  String prefix,
  int depth,
  int maxEntries,
  List<(String, bool)> out,
  void Function(Object e) onError,
) async {
  if (out.length >= maxEntries) return;
  final subdirs = <(Directory, String)>[];
  try {
    await for (final ent in dir.list(followLinks: false)) {
      final name = ent.path
          .replaceAll(r'\', '/')
          .split('/')
          .where((p) => p.isNotEmpty)
          .lastOrNull;
      if (name == null || name.startsWith('.')) continue;
      final rel = prefix.isEmpty ? name : '$prefix/$name';
      final isDir = ent is Directory;
      out.add((rel, isDir));
      if (isDir && depth < 2 && !_kSkipDirs.contains(name)) {
        subdirs.add((ent, rel));
      }
      if (out.length >= maxEntries) return;
    }
  } on FileSystemException catch (e) {
    onError(e);
  }
  for (final (sub, rel) in subdirs) {
    if (out.length >= maxEntries) break;
    await _scanWorkspaceDir(sub, rel, depth + 1, maxEntries, out, onError);
  }
}

/// Reads bounded workspace entries across all mounted workspace roots for the `@` menu.
Future<void> loadWorkspaceEntriesIntoStore(
  FolioControllerBase ctrl, {
  required String root,
  required int maxEntries,
}) {
  final clean = root.trim();
  if (clean.isEmpty || !BistreDesktopHost.isSafeLocalFolder(clean)) {
    return Future<void>.value();
  }
  final store = ctrl.threadStore;
  if (store.workspaceEntriesRoot == clean) return Future<void>.value();
  return store.workspaceEntriesLoading ??= () async {
    store.workspaceEntryLoads++;
    final roots = <String>[clean];
    final rawFolders = await ctrl.runNonFatal(
      'workspace_folders_list',
      () => ctrl.gateway.getKvMeta('agent.workspace_folders'),
      null,
    );
    if (decodeKvJson(rawFolders) case final List<Object?> items) {
      for (final item in items.whereType<String>()) {
        final f = item.trim();
        if (f.isNotEmpty &&
            !roots.contains(f) &&
            BistreDesktopHost.isSafeLocalFolder(f)) {
          roots.add(f);
        }
      }
    }
    final found = <(String, bool)>[];
    for (var i = 0; i < roots.length && found.length < maxEntries; i++) {
      final r = roots[i];
      final prefix = i == 0
          ? ''
          : (r
                    .replaceAll(r'\', '/')
                    .split('/')
                    .where((p) => p.isNotEmpty)
                    .lastOrNull ??
                '');
      await _scanWorkspaceDir(
        Directory(r),
        prefix,
        0,
        maxEntries,
        found,
        (e) => ctrl.noteNonFatal('workspace_entries', e),
      );
    }
    store.workspaceEntries = found;
    store.workspaceEntriesRoot = clean;
    store.workspaceEntriesLoading = null;
    ctrl.notify(StoreMask.thread);
  }();
}

/// Persists or clears (`mode == null`) a single tool permission override optimistically in KV storage.
Future<void> persistToolPermission(
  FolioControllerBase ctrl,
  String toolId,
  String? mode,
) async {
  final next = Map<String, String>.from(ctrl.threadStore.toolPermissions);
  mode == null ? next.remove(toolId) : next[toolId] = mode;
  await persistOptimistic<Map<String, String>>(
    ctrl,
    next,
    () => ctrl.threadStore.toolPermissions,
    (v) => ctrl.threadStore.toolPermissions = v,
    () async {
      final ok = await persistControllerKv(
        ctrl,
        'agent.tool_permissions',
        jsonEncode(next),
      );
      if (ok) {
        ctrl.threadStore.contextUsageKey = null;
        ctrl.syncContextUsage();
      }
      return ok;
    },
    notifyMask: StoreMask.thread,
  );
}

const _kShellAllowlistKey = 'agent.shell_prefix_allowlist';

/// Loads agent workspace KV config (root, search endpoint, permissions, shell allowlist, MCP servers).
Future<void> loadAgentWorkspaceConfigIntoStore(FolioControllerBase ctrl) =>
    ctrl.nonFatalVoid('agent_workspace_config_load', () async {
      final g = ctrl.gateway, ts = ctrl.threadStore;
      final (root, search, perms, allow, mcp) = await (
        g.getKvMeta('agent.workspace_root'),
        g.getKvMeta('agent.web_search'),
        g.getKvMeta('agent.tool_permissions'),
        g.getKvMeta(_kShellAllowlistKey),
        g.getKvMeta('agent.mcp_servers'),
      ).wait;
      if (ctrl.session.disposed) return;
      ts.workspaceRootPath = root ?? '';
      ctrl.catalog.webSearchEndpoint = search ?? '';
      ctrl.prefs.profileAvatarPath = ctrl.prefs.settings.userAvatarPath;
      if (decodeKvJsonMap(perms) case final m?) {
        ts.toolPermissions = {
          for (final e in m.entries)
            if (e.value is String) e.key: e.value! as String,
        };
      }
      ts.shellPrefixAllowlist = parseShellPrefixAllowlist(allow);
      if (decodeKvJson(mcp) case final List<Object?> s) {
        ctrl.catalog.mcpServers = [
          for (final x in s.whereType<Map<String, Object?>>())
            EngineMcpServerConfig.fromJson(x),
        ];
        ctrl.catalog.mcpCachedTools = await loadCachedMcpToolsForServers(
          ctrl,
          ctrl.catalog.mcpServers,
        );
      }
    });

/// Parses `kv_meta["agent.shell_prefix_allowlist"]` JSON into a normalized workspace -> prefixes map.
Map<String, List<String>> parseShellPrefixAllowlist(String? raw) =>
    switch (decodeKvJson(raw)) {
      final Map<String, Object?> d => {
        for (final e in d.entries)
          if (e.key.trim().isNotEmpty && e.value is List<Object?>)
            if ([
                  for (final p in e.value! as List<Object?>)
                    if (p is String && p.trim().isNotEmpty) p.trim(),
                ]..sort()
                case final l when l.isNotEmpty)
              e.key.trim(): l,
      },
      _ => {},
    };

/// Reloads `agent.shell_prefix_allowlist` from KV storage into [ctrl.threadStore].
Future<void> reloadShellPrefixAllowlist(FolioControllerBase ctrl) =>
    ctrl.nonFatalVoid('shell_prefix_allowlist_load', () async {
      final raw = await ctrl.gateway.getKvMeta(_kShellAllowlistKey);
      if (ctrl.session.disposed) return;
      ctrl.threadStore.shellPrefixAllowlist = parseShellPrefixAllowlist(raw);
      ctrl.notify(StoreMask.thread);
    });

/// Removes one saved shell command prefix (or clears all when [ws] is null).
Future<void> persistShellPrefixAllowlistUpdate(
  FolioControllerBase ctrl, [
  String? ws,
  String? prefix,
]) {
  final ts = ctrl.threadStore;
  final next = ws == null
      ? const <String, List<String>>{}
      : {
          for (final e in ts.shellPrefixAllowlist.entries)
            if (e.key != ws)
              e.key: [...e.value]
            else if (e.value.where((p) => p != prefix).toList() case final k
                when k.isNotEmpty)
              e.key: k,
        };
  return persistOptimistic(
    ctrl,
    next,
    () => ts.shellPrefixAllowlist,
    (v) => ts.shellPrefixAllowlist = v,
    () => persistControllerKv(ctrl, _kShellAllowlistKey, jsonEncode(next)),
    notifyMask: StoreMask.thread,
  );
}

/// Persists the web search endpoint KV override and notifies catalog listeners.
Future<void> persistWebSearchEndpoint(
  FolioControllerBase ctrl,
  String url,
) async {
  final clean = url.trim();
  ctrl.catalog.webSearchEndpoint = clean;
  if (await persistControllerKv(
    ctrl,
    'agent.web_search',
    clean,
    savedToastKey: L10nKey.toastSettingsSaved,
  )) {
    ctrl.notify(StoreMask.catalog | StoreMask.composerCatalog);
  }
}

const Duration _kApprovalTimeout = Duration(seconds: 15);

/// Refreshes `catalog.skillsState` for the active thread on `ContextStateInvalidatedEvent`.
void runRefreshSkillsState(FolioControllerBase ctrl) {
  unawaited(
    ctrl.gateway
        .listSkillsState(threadId: ctrl.threadStore.activeThread?.id)
        .then((list) {
          if (ctrl.session.disposed) return;
          ctrl.catalog.skillsState = list;
          ctrl.notify(StoreMask.catalog);
        }, onError: (Object e) => ctrl.noteNonFatal('skills_state', e)),
  );
}

/// Refreshes memory entries, cron jobs, skill states, and unified skills (workspace + app).
Future<void> refreshAgentWorkspace(
  FolioControllerBase ctrl, {
  String? workspaceRootPath,
}) async {
  try {
    final tid = ctrl.threadStore.activeThread?.id;
    final (memories, jobs, skillsState, skills) = await (
      ctrl.gateway.listMemoryEntries(),
      ctrl.gateway.listCronJobs(),
      ctrl.gateway.listSkillsState(threadId: tid),
      ctrl.gateway.discoverSkills(threadId: tid),
    ).wait;
    if (ctrl.session.disposed) return;
    ctrl.catalog.memoryEntries = memories;
    ctrl.catalog.cronJobs = jobs;
    ctrl.catalog.skillsState = skillsState;
    ctrl.catalog.discoveredSkills = skills;
    ctrl.notify(StoreMask.catalog);
  } catch (e) {
    ctrl.noteNonFatal('memory_cron_skills_refresh', e);
  }
}

/// Toggles a skill's enabled state and invalidates cached context usage.
Future<void> runSetSkillEnabled(
  FolioControllerBase ctrl, {
  required String slug,
  required bool enabled,
  String? threadId,
}) => ctrl.guardVoid(() async {
  await ctrl.gateway.setSkillEnabled(
    slug: slug,
    enabled: enabled,
    threadId: threadId,
  );
  ctrl.catalog.skillsState = await ctrl.gateway.listSkillsState(
    threadId: threadId ?? ctrl.threadStore.activeThread?.id,
  );
  ctrl.invalidateContextUsage();
  ctrl.notify(StoreMask.catalog | StoreMask.threadCtx);
});

ToolActivityEntry? _findToolActivity(
  FolioControllerBase ctrl,
  String callId, {
  String? threadId,
  String? runId,
}) {
  final tid = threadId ?? ctrl.threadStore.activeThread?.id;
  if (tid == null) return null;
  final rows =
      ctrl.session.toolActivitiesByThread[tid] ?? const <ToolActivityEntry>[];
  for (final e in rows) {
    if (e.id == callId && (runId == null || e.runId == runId)) return e;
  }
  return null;
}

/// Dispatches a tool approval decision addressed to the exact `(threadId, runId, callId)`.
Future<void> runRespondToolApproval(
  FolioControllerBase ctrl, {
  required String callId,
  required String decision,
  required void Function(ToolActivityEntry entry) recordActivity,
  String? threadId,
  String? runId,
  bool scoped = false,
  String? feedback,
  bool saveAllowlist = false,
}) async {
  final entry = _findToolActivity(
    ctrl,
    callId,
    threadId: threadId,
    runId: runId,
  );
  final tid = (threadId != null && threadId.isNotEmpty)
      ? threadId
      : (entry?.threadId ?? '');
  final rid = (runId != null && runId.isNotEmpty)
      ? runId
      : (entry?.runId ?? '');
  if (tid.isEmpty || rid.isEmpty) return;
  final useScoped = scoped || ctrl.session.isSubagentRun(rid);
  final fb = feedback?.trim() ?? '';
  try {
    final rpcCall = useScoped
        ? ctrl.gateway.respondToolApprovalScoped(
            threadId: tid,
            runId: rid,
            callId: callId,
            decision: decision,
            feedback: fb.isEmpty ? null : fb,
            saveAllowlist: saveAllowlist,
          )
        : ctrl.gateway.respondToolApproval(
            threadId: tid,
            runId: rid,
            callId: callId,
            decision: decision,
            feedback: fb.isEmpty ? null : fb,
            saveAllowlist: saveAllowlist,
          );
    await rpcCall.timeout(_kApprovalTimeout);
    if (ctrl.session.disposed) return;
    ctrl.session.markApprovalResolved(rid, callId);
    if (entry != null) {
      final refused = decision == 'deny' || decision == 'stop';
      recordActivity(entry.withStatus(refused ? 'failed' : 'running'));
    }
    if (saveAllowlist) await reloadShellPrefixAllowlist(ctrl);
  } on TimeoutException {
    ctrl.fail(StateError('diag.daemon.unavailable'), threadId: tid);
  } catch (e) {
    ctrl.fail(e, threadId: tid);
  }
}
