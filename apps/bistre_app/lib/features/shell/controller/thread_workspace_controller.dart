import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages workspace folders, entries, git branch, hooks, tool permissions,
/// shell prefix allowlists, checkpoints/rewind, and prompt inspection.
class ThreadWorkspaceController {
  ThreadWorkspaceController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  UiPrefsStore get _prefs => _folio.prefs;

  Future<void> loadAgentWorkspaceConfig() =>
      loadAgentWorkspaceConfigIntoStore(_folio);

  String toolPermissionFor(String toolId) =>
      _ts.toolPermissions[toolId] ??
      switch (toolId) {
        'read_file' || 'grep' || 'glob' => 'allow',
        'agent_delegate' => 'off',
        _ => 'ask',
      };

  Future<void> setToolPermission(String toolId, String mode) =>
      persistToolPermission(_folio, toolId, mode);

  Map<String, List<String>> get shellPrefixAllowlist =>
      _ts.shellPrefixAllowlist;

  Future<void> refreshShellPrefixAllowlist() =>
      reloadShellPrefixAllowlist(_folio);

  Future<void> removeShellPrefixAllowlistEntry(String ws, String p) =>
      persistShellPrefixAllowlistUpdate(_folio, ws, p);

  Future<void> clearShellPrefixAllowlist() =>
      persistShellPrefixAllowlistUpdate(_folio);

  List<String> get _activeWorkspaceRoots {
    final out = <String>[];
    void addUnique(String raw) {
      final clean = raw.trim();
      if (clean.isNotEmpty && !out.contains(clean)) out.add(clean);
    }

    addUnique(_folio.workspaceRootPath);
    for (final folder in _ts.workspaceFolders) {
      addUnique(folder);
    }
    return out;
  }

  List<(String, bool)> get workspaceEntries =>
      _ts.workspaceEntriesRoot == _activeWorkspaceRoots.join('\n')
      ? _ts.workspaceEntries
      : const <(String, bool)>[];

  int get workspaceEntryLoads => _ts.workspaceEntryLoads;

  Future<void> loadWorkspaceEntries() => loadWorkspaceEntriesIntoStore(
    _folio,
    roots: _activeWorkspaceRoots,
    maxEntries: kMaxWorkspaceEntries,
  );

  Future<void> setWorkspaceRootPath(String path) =>
      setActiveWorkspaceFolder(path);

  List<String> get workspaceFolders => _ts.workspaceFolders;
  String get activeGitBranch => _ts.activeGitBranch;
  EngineWorkspaceHooksStatus? get workspaceHooks => _ts.workspaceHooks;

  Future<void> refreshWorkspaceHooks() async {
    final root = _ts.workspaceRootPath;
    if (root.isEmpty) {
      if (_ts.workspaceHooks == null) return;
      _ts.workspaceHooks = null;
      _folio.notify(StoreMask.thread | StoreMask.catalog);
      return;
    }
    _ts.workspaceHooks = await _folio.guardNullable(
      () => _gw.workspaceHooksStatus(root),
    );
    _folio.notify(StoreMask.thread | StoreMask.catalog);
  }

  Future<void> approveWorkspaceHooks() async {
    final status = _ts.workspaceHooks;
    final root = _ts.workspaceRootPath;
    if (status == null || root.isEmpty) return;
    await _folio.guardVoid(() async {
      await _gw.approveWorkspaceHooks(root, status.digest);
      _folio.showToast(L10nKey.toastSettingsSaved);
    });
    await refreshWorkspaceHooks();
  }

  Future<void> _applyWorkspaceFolders(
    List<String> next,
    String activeRoot,
  ) async {
    final cleanRoot = activeRoot.trim();
    _ts.workspaceFolders = next;
    _ts.workspaceRootPath = cleanRoot;
    _ts.workspaceEntriesRoot = null;
    _ts.workspaceEntries = const <(String, bool)>[];
    final (persistedFolders, persistedRoot) = await (
      persistControllerKv(_folio, 'agent.workspace_folders', jsonEncode(next)),
      persistControllerKv(_folio, 'agent.workspace_root', cleanRoot),
    ).wait;
    if (_ses.disposed || (!persistedFolders && !persistedRoot)) return;
    _folio.notify(StoreMask.thread | StoreMask.catalog);
    await (
      refreshGitBranch(),
      refreshWorkspaceHooks(),
      refreshAgentWorkspace(_folio),
    ).wait;
  }

  void _clearActiveGitBranch() {
    if (_ts.activeGitBranch.isEmpty) return;
    _ts.activeGitBranch = '';
    _folio.notify(StoreMask.thread);
  }

  Future<void> setActiveWorkspaceFolder(String path) {
    final clean = path.trim();
    final cur = _ts.workspaceFolders;
    final next = clean.isEmpty || cur.contains(clean)
        ? cur
        : <String>[...cur, clean];
    return _applyWorkspaceFolders(next, clean);
  }

  Future<void> addAndActivateWorkspaceFolder(String path) async {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final cur = _ts.workspaceFolders;
    await _applyWorkspaceFolders(
      cur.contains(clean) ? cur : <String>[...cur, clean],
      clean,
    );
  }

  Future<void> addWorkspaceFolder(String path) =>
      addAndActivateWorkspaceFolder(path);

  Future<void> removeWorkspaceFolder(String path) {
    final clean = path.trim();
    final next = _ts.workspaceFolders.where((f) => f != clean).toList();
    final active = _ts.workspaceRootPath.trim();
    final nextRoot = active == clean || !next.contains(active)
        ? (next.firstOrNull ?? '')
        : active;
    return _applyWorkspaceFolders(next, nextRoot);
  }

  Future<void> clearWorkspaceFolders() =>
      _applyWorkspaceFolders(const <String>[], '');

  Future<void> refreshGitBranch() async {
    final root = _folio.workspaceRootPath.trim();
    _ts.branchRoot = root;
    if (root.isEmpty || !BistreDesktopHost.isSafeLocalFolder(root)) {
      _clearActiveGitBranch();
      return;
    }
    try {
      final head = File('$root/.git/HEAD');
      final raw = (await readFileStringCapped(head, kMaxGitHeadBytes)).trim();
      if (_ses.disposed || _ts.branchRoot != root) return;
      const prefix = 'ref: refs/heads/';
      _ts.activeGitBranch = raw.startsWith(prefix)
          ? raw.substring(prefix.length).trim()
          : (raw.length > 8 ? raw.substring(0, 8) : raw);
      _folio.notify(StoreMask.thread);
    } on FileSystemException {
      if (_ses.disposed || _ts.branchRoot != root) return;
      _clearActiveGitBranch();
    }
  }

  Future<String?> loadCheckpointDiff(String checkpointId) {
    final root = _folio.workspaceRootPath.trim();
    if (root.isEmpty) return Future<String?>.value();
    return _gw.getCheckpointDiff(
      workspaceRoot: root,
      checkpointId: checkpointId,
    );
  }

  Future<void> rewindCheckpoint(String checkpointId) async {
    final active = _ts.activeThread;
    final root = _folio.workspaceRootPath;
    if (active == null || root.isEmpty) return;
    await _folio.guardVoid(() async {
      await _gw.rewindCheckpoint(
        workspaceRoot: root,
        checkpointId: checkpointId,
      );
      _ts.checkpoints = await _gw.listCheckpoints(active.id);
      _folio.showToast(L10nKey.toolRewoundToast);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> applyRewindResult(EngineRewindResult res) async {
    final active = _ts.activeThread;
    if (active == null || _ses.disposed) return;
    _ts.checkpoints = await _gw.listCheckpoints(active.id);
    if (res.conversationRewound) {
      _ts.selectedChildIndex.clear();
      _ts.branchSelectionVersion++;
      _ts.transitions.invalidateBranch();
      await _folio.reloadActiveNodes(active.id);
    }
    await _folio.threadBranchController.refreshTodos(notifyOnComplete: false);
    if (_ses.disposed) return;
    _prefs.rewindMenuOpen = false;
    _prefs.rewindCheckpointId = null;
    _folio.showToast(L10nKey.rewindToastDone);
    _folio.notify(StoreMask.thread | StoreMask.prefs);
  }

  EngineInspectedRequest? get inspectedRequest => _ts.inspectedRequest;
  String? get inspectedRequestError => _ts.inspectedRequestError;

  Future<void> refreshPromptInspector() async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _folio.guardVoid(() async {
      try {
        final req = await _gw.inspectNextRequest(threadId: tid, draft: '');
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _ts.inspectedRequest = req;
        _ts.inspectedRequestError = null;
      } catch (e) {
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _ts.inspectedRequest = null;
        _ts.inspectedRequestError = FolioControllerBase.extractDiagKey(e);
      }
      _folio.notify(StoreMask.thread);
    });
  }
}
