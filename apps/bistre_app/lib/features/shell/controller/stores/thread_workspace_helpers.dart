import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../../bridge/bistre_engine.dart';
import '../../../../l10n/l10n_keys.g.dart';
import '../../../../platform/desktop_host.dart';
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

/// Reads the workspace's top-level entries once per root asynchronously for the `@` menu.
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
    final found = <(String, bool)>[];
    try {
      await for (final ent in Directory(clean).list(followLinks: false)) {
        final name = ent.path
            .replaceAll(r'\', '/')
            .split('/')
            .where((p) => p.isNotEmpty)
            .lastOrNull;
        if (name == null || name.startsWith('.')) continue;
        found.add((name, ent is Directory));
        if (found.length >= maxEntries) break;
      }
    } on FileSystemException catch (e) {
      ctrl.noteNonFatal('workspace_entries', e);
    }
    store.workspaceEntries = found;
    store.workspaceEntriesRoot = clean;
    store.workspaceEntriesLoading = null;
    ctrl.notify(StoreMask.thread);
  }();
}

/// Runs a thread compaction mutation with pending-delete flush, generation check, and reload.
Future<bool> runThreadCompactionMutation(
  FolioControllerBase ctrl, {
  required Future<void> Function(String threadId) flushPendingNodeDeletes,
  required Future<void> Function(String threadId) action,
  L10nKey? toast,
  bool clearDiagnostic = false,
}) async {
  final active = ctrl.threadStore.activeThread;
  if (active == null) return false;
  final gen = ctrl.threadStore.threadGeneration;
  try {
    await flushPendingNodeDeletes(active.id);
    if (!ctrl.isStillOn(active.id, gen)) return false;
    await action(active.id);
    await ctrl.reloadActiveNodes(active.id);
    if (clearDiagnostic) ctrl.session.lastDiagnosticKey = null;
    if (toast != null) ctrl.showToast(toast);
    ctrl.notify(
      clearDiagnostic
          ? StoreMask.thread | StoreMask.sessionComposer
          : StoreMask.thread,
    );
    return true;
  } catch (e) {
    ctrl.fail(e);
    return false;
  }
}

/// Persists a single tool permission override optimistically in KV storage.
Future<void> persistToolPermission(
  FolioControllerBase ctrl,
  String toolId,
  String mode,
) async {
  final next = Map<String, String>.from(ctrl.threadStore.toolPermissions)
    ..[toolId] = mode;
  await persistOptimistic<Map<String, String>>(
    ctrl,
    next,
    () => ctrl.threadStore.toolPermissions,
    (v) => ctrl.threadStore.toolPermissions = v,
    () => persistControllerKv(ctrl, 'agent.tool_permissions', jsonEncode(next)),
    notifyMask: StoreMask.thread,
  );
}

/// Loads agent workspace KV config (root, search endpoint, permissions, shell allowlist, MCP servers).
Future<void> loadAgentWorkspaceConfigIntoStore(FolioControllerBase ctrl) async {
  Object? decode(String? raw) =>
      raw != null && raw.trim().isNotEmpty ? jsonDecode(raw) : null;
  try {
    final (rawRoot, rawSearch, rawPerms, rawAllowlist, rawMcp) = await (
      ctrl.gateway.getKvMeta('agent.workspace_root'),
      ctrl.gateway.getKvMeta('agent.web_search'),
      ctrl.gateway.getKvMeta('agent.tool_permissions'),
      ctrl.gateway.getKvMeta('agent.shell_prefix_allowlist'),
      ctrl.gateway.getKvMeta('agent.mcp_servers'),
    ).wait;
    if (ctrl.session.disposed) return;
    ctrl.threadStore.workspaceRootPath = rawRoot ?? '';
    ctrl.catalog.webSearchEndpoint = rawSearch ?? '';
    ctrl.prefs.profileAvatarPath = ctrl.prefs.settings.userAvatarPath;
    if (decode(rawPerms) case final Map<String, Object?> perms) {
      ctrl.threadStore.toolPermissions = <String, String>{
        for (final e in perms.entries)
          if (e.value is String) e.key: e.value! as String,
      };
    }
    ctrl.threadStore.shellPrefixAllowlist = parseShellPrefixAllowlist(
      decode(rawAllowlist),
    );
    if (decode(rawMcp) case final List<Object?> servers) {
      ctrl.catalog.mcpServers = servers
          .whereType<Map<String, Object?>>()
          .map(EngineMcpServerConfig.fromJson)
          .toList(growable: false);
    }
  } catch (e) {
    ctrl.noteNonFatal('agent_workspace_config_load', e);
  }
}

/// Parses `kv_meta["agent.shell_prefix_allowlist"]` JSON into a normalized workspace -> prefixes map.
Map<String, List<String>> parseShellPrefixAllowlist(Object? decoded) {
  if (decoded is! Map<String, Object?>) return <String, List<String>>{};
  return <String, List<String>>{
    for (final e in decoded.entries)
      if (e.key.trim().isNotEmpty && e.value is List<Object?>)
        if (<String>[
              for (final p in e.value! as List<Object?>)
                if (p is String && p.trim().isNotEmpty) p.trim(),
            ]..sort()
            case final list when list.isNotEmpty)
          e.key.trim(): list,
  };
}

/// Reloads `agent.shell_prefix_allowlist` from KV storage into [ctrl.threadStore].
Future<void> reloadShellPrefixAllowlist(FolioControllerBase ctrl) async {
  try {
    final raw = await ctrl.gateway.getKvMeta('agent.shell_prefix_allowlist');
    if (ctrl.session.disposed) return;
    ctrl.threadStore.shellPrefixAllowlist = parseShellPrefixAllowlist(
      raw != null && raw.trim().isNotEmpty ? jsonDecode(raw) : null,
    );
    ctrl.notify(StoreMask.thread);
  } catch (e) {
    ctrl.noteNonFatal('shell_prefix_allowlist_load', e);
  }
}

/// Removes one saved shell command prefix (or clears all when [workspaceRoot] is null).
Future<void> persistShellPrefixAllowlistUpdate(
  FolioControllerBase ctrl, {
  String? workspaceRoot,
  String? prefix,
}) async {
  final next = workspaceRoot == null
      ? const <String, List<String>>{}
      : <String, List<String>>{
          for (final e in ctrl.threadStore.shellPrefixAllowlist.entries)
            if (e.key != workspaceRoot)
              e.key: List<String>.from(e.value)
            else if (e.value.where((p) => p != prefix).toList() case final kept
                when kept.isNotEmpty)
              e.key: kept,
        };
  await persistOptimistic<Map<String, List<String>>>(
    ctrl,
    next,
    () => ctrl.threadStore.shellPrefixAllowlist,
    (v) => ctrl.threadStore.shellPrefixAllowlist = v,
    () => persistControllerKv(
      ctrl,
      'agent.shell_prefix_allowlist',
      jsonEncode(next),
    ),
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
    ctrl.notify(StoreMask.catalog);
  }
}
