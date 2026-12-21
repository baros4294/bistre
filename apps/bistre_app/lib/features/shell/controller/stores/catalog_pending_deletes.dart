import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../../../../bridge/bistre_engine.dart';
import '../../../../l10n/l10n_keys.g.dart';
import '../folio_controller_base.dart';
import '../folio_controller_models.dart';
import '../kv_persistence_helper.dart';
import 'pending_delete_queue.dart';

class _Slot<T> {
  _Slot(this.read, this.write, this.idOf);

  final List<T> Function(FolioControllerBase) read;
  final void Function(FolioControllerBase, List<T>) write;
  final String Function(T) idOf;
  final q = PendingDeleteQueue<String>();
  final _snaps = <String, (T, int)>{};

  List<T> filter(List<T> xs) => q.isEmpty
      ? xs
      : xs.where((x) => !q.containsKey(idOf(x))).toList(growable: false);

  int? stage(FolioControllerBase c, String id) {
    final cur = read(c);
    final i = cur.indexWhere((x) => idOf(x) == id);
    if (i < 0) return null;
    _snaps[id] = (cur[i], i);
    write(c, cur.where((x) => idOf(x) != id).toList(growable: false));
    return q.register(id);
  }

  bool undo(FolioControllerBase c, String id) {
    if (!q.cancel(id)) return false;
    final s = _snaps.remove(id);
    final cur = read(c);
    if (s != null && !cur.any((x) => idOf(x) == id)) {
      write(
        c,
        List<T>.unmodifiable(
          List<T>.of(cur)..insert(s.$2.clamp(0, cur.length), s.$1),
        ),
      );
    }
    return true;
  }

  bool claim(String id, int tok) {
    if (!q.claim(id, tok)) return false;
    _snaps.remove(id);
    return true;
  }

  List<String> drain() => q.drain()..forEach(_snaps.remove);
}

class _ApiKeySnap {
  _ApiKeySnap(this.id, this.remaining, this.prev, this.prevModels);
  final String id;
  final List<String> remaining;
  final EngineProvider? prev;
  final List<EngineProviderModel>? prevModels;
  void wipe() => remaining.clear();
  @override
  String toString() => 'PendingApiKeyDelete($id)';
}

/// Manages 20 s extendable Undo delete queues for assistants, provider API keys,
/// MCP servers, memory entries, and scheduled tasks, plus shutdown flushing.
class CatalogPendingDeletes {
  final _assistants = _Slot<EngineAssistant>(
    (c) => c.catalog.assistants,
    (c, v) => c.catalog.assistants = v,
    (a) => a.id,
  );
  final _prevActiveAssistant = <String, String>{};
  final _apiKeys = PendingDeleteQueue<String>();
  final _apiKeySnaps = <String, _ApiKeySnap>{};
  final _mcp = _Slot<EngineMcpServerConfig>(
    (c) => c.catalog.mcpServers,
    (c, v) => c.catalog.mcpServers = v,
    (s) => s.id,
  );
  final _memory = _Slot<EngineMemoryEntry>(
    (c) => c.catalog.memoryEntries,
    (c, v) => c.catalog.memoryEntries = v,
    (e) => e.id,
  );
  final _cron = _Slot<EngineCronJob>(
    (c) => c.catalog.cronJobs,
    (c, v) => c.catalog.cronJobs = v,
    (j) => j.id,
  );

  List<EngineAssistant> filterAssistants(List<EngineAssistant> xs) =>
      _assistants.filter(xs);
  List<EngineMemoryEntry> filterMemory(List<EngineMemoryEntry> xs) =>
      _memory.filter(xs);
  List<EngineCronJob> filterCron(List<EngineCronJob> xs) => _cron.filter(xs);

  List<String>? effectiveApiKeys(String pid) => _apiKeySnaps[pid] == null
      ? null
      : List<String>.of(_apiKeySnaps[pid]!.remaining);

  bool _stage<T>(
    FolioControllerBase c,
    _Slot<T> slot,
    String id,
    Future<void> Function() commit, {
    L10nKey toastKey = L10nKey.toastDeleted,
    int mask = StoreMask.catalog,
    VoidCallback? onStaged,
    VoidCallback? onUndone,
  }) {
    final tok = slot.stage(c, id);
    if (tok == null) return false;
    onStaged?.call();
    showExtendableUndoToast(
      c,
      toastKey,
      onUndo: () {
        if (c.session.disposed || !slot.undo(c, id)) return;
        onUndone?.call();
        c.dismissToast();
        c.showToast(L10nKey.toastRestored);
        c.notify(mask);
      },
      onExpire: () => unawaited(() async {
        if (!c.session.disposed && slot.claim(id, tok)) await commit();
      }()),
    );
    c.notify(mask);
    return true;
  }

  bool deleteAssistant(FolioControllerBase c, String id) {
    if (c.catalog.assistants.length <= 1) return false;
    final prev = c.catalog.activeAssistantId;
    return _stage(
      c,
      _assistants,
      id,
      () async {
        _prevActiveAssistant.remove(id);
        await c.guardVoid(() async {
          await c.gateway.deleteAssistant(id);
          if (c.session.disposed) return;
          c.catalog.assistants = filterAssistants(
            await c.gateway.listAssistants(),
          );
          c.threadStore.threads = c.withoutPendingDeletes(
            await c.gateway.listThreads(),
          );
          c.threadStore.syncActiveThreadFromList();
          c.notify(StoreMask.provider | StoreMask.thread);
        });
      },
      toastKey: L10nKey.toastAssistantDeleted,
      mask: StoreMask.provider | StoreMask.thread,
      onStaged: () {
        _prevActiveAssistant[id] = prev;
        if (c.catalog.activeAssistantId == id &&
            c.catalog.assistants.isNotEmpty) {
          c.catalog.activeAssistantId = c.catalog.assistants.first.id;
        }
      },
      onUndone: () {
        if (_prevActiveAssistant.remove(id) == id) {
          c.catalog.activeAssistantId = id;
        }
      },
    );
  }

  Future<void> commitApiKeyNow(FolioControllerBase c, String pid) =>
      _finishApiKey(c, pid);

  Future<bool> stageApiKeyDelete(
    FolioControllerBase c,
    String pid, {
    int? removeIndex,
  }) async {
    if (_apiKeys.containsKey(pid)) await commitApiKeyNow(c, pid);
    final existing = await c.guardOr<List<String>?>(
      null,
      () async => List<String>.of(await c.gateway.getProviderApiKeys(pid)),
    );
    if (existing == null) return false;
    final rem = removeIndex == null ? <String>[] : List<String>.of(existing);
    if (removeIndex != null) {
      if (removeIndex < 0 || removeIndex >= existing.length) return false;
      rem.removeAt(removeIndex);
    }
    final prev = c.catalog.providers.where((p) => p.id == pid).firstOrNull;
    final prevModels = rem.isEmpty
        ? c.catalog.modelsByProvider.remove(pid)
        : null;
    final tok = _apiKeys.register(pid);
    _apiKeySnaps[pid] = _ApiKeySnap(pid, rem, prev, prevModels);
    if (rem.isEmpty && prev != null) _replaceProvider(c, _withClearedKey(prev));
    c.catalog.providerKeysRevision++;
    showExtendableUndoToast(
      c,
      L10nKey.toastKeyRemoved,
      onUndo: () => _undoApiKey(c, pid),
      onExpire: () => unawaited(_finishApiKey(c, pid, tok: tok)),
    );
    c.notify(StoreMask.provider);
    return true;
  }

  void _undoApiKey(FolioControllerBase c, String pid) {
    if (c.session.disposed || !_apiKeys.cancel(pid)) return;
    final s = _apiKeySnaps.remove(pid);
    c.dismissToast();
    if (s != null) {
      if (s.prev != null) _replaceProvider(c, s.prev!);
      if (s.prevModels != null) c.catalog.modelsByProvider[pid] = s.prevModels!;
      s.wipe();
    }
    c.catalog.providerKeysRevision++;
    c.showToast(L10nKey.toastRestored);
    c.notify(StoreMask.provider);
  }

  Future<void> _finishApiKey(
    FolioControllerBase c,
    String pid, {
    int? tok,
    bool reload = true,
  }) async {
    if (reload && c.session.disposed) return;
    if (!(tok == null ? _apiKeys.cancel(pid) : _apiKeys.claim(pid, tok))) {
      return;
    }
    final snap = _apiKeySnaps.remove(pid);
    if (snap == null) return;
    final rem = List<String>.of(snap.remaining);
    final clearedAll = rem.isEmpty;
    snap.wipe();
    try {
      await (clearedAll
          ? c.gateway.clearProviderApiKey(pid)
          : c.gateway.setProviderApiKey(
              providerId: pid,
              apiKey: rem.join('\n'),
            ));
    } catch (e) {
      reload ? c.fail(e) : c.noteNonFatal('flush_pending_key_delete', e);
      return;
    } finally {
      rem.clear();
    }
    if (!reload || c.session.disposed) return;
    await c.guardVoid(() async {
      c.catalog.providers = await c.gateway.listProviders();
      if (clearedAll) c.catalog.modelsByProvider.remove(pid);
      c.catalog.providerKeysRevision++;
      c.notify(StoreMask.provider);
    });
  }

  void _replaceProvider(FolioControllerBase c, EngineProvider u) {
    c.catalog.providers = c.catalog.providers
        .map((p) => p.id == u.id ? u : p)
        .toList(growable: false);
  }

  static EngineProvider _withClearedKey(EngineProvider p) => EngineProvider(
    id: p.id,
    name: p.name,
    dialect: p.dialect,
    baseUrl: p.baseUrl,
    defaultModel: p.defaultModel,
    keyHint: '',
    hasApiKey: false,
    isEnabled: p.isEnabled,
    isBuiltin: p.isBuiltin,
    useServerStateCache: p.useServerStateCache,
    iconSlug: p.iconSlug,
    customIconPath: p.customIconPath,
    createdAtMs: p.createdAtMs,
    updatedAtMs: p.updatedAtMs,
    isLocal: p.isLocal,
    requiresApiKey: p.requiresApiKey,
  );

  void removeMcpServer(FolioControllerBase c, String id) =>
      _stage(c, _mcp, id, () {
        if (c.catalog.mcpCachedTools.containsKey(id)) {
          c.catalog.mcpCachedTools = Map<String, List<String>>.from(
            c.catalog.mcpCachedTools,
          )..remove(id);
        }
        return c.persistMcpServers();
      });

  void _stageReload<T>(
    FolioControllerBase c,
    _Slot<T> slot,
    String id,
    Future<void> Function() del,
    Future<List<T>> Function() list,
  ) => _stage(
    c,
    slot,
    id,
    () => c.guardVoid(() async {
      await del();
      if (c.session.disposed) return;
      slot.write(c, slot.filter(await list()));
      c.notify(StoreMask.catalog);
    }),
  );

  void deleteMemoryEntry(FolioControllerBase c, String id) => _stageReload(
    c,
    _memory,
    id,
    () => c.gateway.deleteMemoryEntry(id),
    c.gateway.listMemoryEntries,
  );

  void deleteCronJob(FolioControllerBase c, String id) => _stageReload(
    c,
    _cron,
    id,
    () => c.gateway.deleteCronJob(id),
    c.gateway.listCronJobs,
  );

  Future<void> flushAll(FolioControllerBase c) async {
    var flushed = false;
    Future<void> run(String tag, Future<void> Function() fn) async {
      flushed = true;
      await c.nonFatalVoid(tag, fn);
    }

    for (final id in _assistants.drain()) {
      _prevActiveAssistant.remove(id);
      await run('flush_assistant', () => c.gateway.deleteAssistant(id));
    }
    for (final pid in _apiKeys.drain()) {
      flushed = true;
      final snap = _apiKeySnaps.remove(pid);
      if (snap != null) {
        final rem = List<String>.of(snap.remaining);
        snap.wipe();
        await run(
          'flush_key',
          () => rem.isEmpty
              ? c.gateway.clearProviderApiKey(pid)
              : c.gateway.setProviderApiKey(
                  providerId: pid,
                  apiKey: rem.join('\n'),
                ),
        );
        rem.clear();
      }
    }
    if (_mcp.drain().isNotEmpty) {
      await run('flush_mcp', () => c.persistMcpServers());
    }
    for (final id in _memory.drain()) {
      await run('flush_memory', () => c.gateway.deleteMemoryEntry(id));
    }
    for (final id in _cron.drain()) {
      await run('flush_cron', () => c.gateway.deleteCronJob(id));
    }
    if (flushed && !c.session.disposed) c.dismissToast();
  }
}
