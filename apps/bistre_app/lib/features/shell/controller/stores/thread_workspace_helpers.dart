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

/// Persists or clears (`mode == null`) a single tool permission override optimistically in KV storage.
Future<void> persistToolPermission(
  FolioControllerBase ctrl,
  String toolId,
  String? mode,
) async {
  final next = Map<String, String>.from(ctrl.threadStore.toolPermissions);
  if (mode == null) {
    next.remove(toolId);
  } else {
    next[toolId] = mode;
  }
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
