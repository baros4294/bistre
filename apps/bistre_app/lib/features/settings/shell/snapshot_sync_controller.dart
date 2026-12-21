import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show FolioControllerNonFatalExt, failControllerWithToast;

/// Standalone controller for local SQLite database restore and encrypted WebDAV/S3 snapshot sync.
class SnapshotSyncController extends ChangeNotifier {
  SnapshotSyncController(this._folio);

  final FolioController _folio;
  EngineSyncConfig config = const EngineSyncConfig();
  bool busy = false;
  EngineRemoteSyncManifest? conflictManifest;
  bool _disposed = false;

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<void> loadConfig() =>
      _folio.nonFatalVoid('load_sync_config', () async {
        config = await _folio.gateway.getSyncConfig();
        _emit();
      });

  static String? _cleanPassphrase(String? raw) => switch (raw?.trim()) {
    final s? when s.isNotEmpty => s,
    _ => null,
  };

  void _finishSuccess(L10nKey toast) {
    _folio.clearSettingsDiagnostic();
    _folio.showToast(toast);
  }

  Future<T> _runBusy<T>(
    T fallbackValue,
    Future<T> Function() run, {
    L10nKey errorFallback = L10nKey.diagSyncFailed,
  }) async {
    if (busy) return fallbackValue;
    busy = true;
    _emit();
    try {
      return await run();
    } catch (e) {
      failControllerWithToast(_folio, e, fallback: errorFallback);
      return fallbackValue;
    } finally {
      busy = false;
      _emit();
    }
  }

  Future<bool> saveConfig(EngineSyncConfigInput input) =>
      _runBusy<bool>(false, () async {
        config = await _folio.gateway.saveSyncConfig(input);
        conflictManifest = null;
        _finishSuccess(L10nKey.toastSyncSaved);
        return true;
      });

  Future<EngineSyncTestResult?> testConnection() =>
      _runBusy<EngineSyncTestResult?>(null, () async {
        final result = await _folio.gateway.testSyncConnection();
        _finishSuccess(L10nKey.toastSyncTestOk);
        return result;
      });

  Future<EngineSyncPushResult?> pushSnapshot({
    String? passphrase,
    bool forceOverwrite = false,
  }) => _runBusy<EngineSyncPushResult?>(null, () async {
    final result = await _folio.gateway.pushSyncSnapshot(
      passphrase: _cleanPassphrase(passphrase),
      forceOverwrite: forceOverwrite,
    );
    if (result.isConflict) {
      conflictManifest = result.remoteManifest;
      _folio.showToast(L10nKey.diagSyncConflict, tone: ToastTone.error);
      return result;
    }
    conflictManifest = null;
    config = await _folio.gateway.getSyncConfig();
    _finishSuccess(L10nKey.toastSyncPushed);
    return result;
  });

  Future<bool> pullSnapshot({String? passphrase}) =>
      _runBusy<bool>(false, () async {
        await _folio.gateway.pullSyncSnapshot(
          passphrase: _cleanPassphrase(passphrase),
        );
        conflictManifest = null;
        await _reloadAfterRestore();
        _finishSuccess(L10nKey.toastSyncPulled);
        return true;
      });

  Future<bool> restoreDatabaseFrom(String srcPath) =>
      _runBusy<bool>(false, () async {
        await _folio.gateway.restoreDatabase(srcPath);
        await _reloadAfterRestore();
        _finishSuccess(L10nKey.toastDatabaseRestored);
        return true;
      }, errorFallback: L10nKey.diagStorageIoError);

  Future<void> _reloadAfterRestore() async {
    final health = await _folio.gateway.getHealth();
    final snap = await SessionStore.loadBootPayload(
      gateway: _folio.gateway,
      initialHealth: health,
      nodeWindowLimit: ThreadStore.kInitialNodesPageSize,
      onSnapshotFallback: (e) =>
          _folio.noteNonFatal('restore_snapshot_fallback', e),
    );
    if (_folio.disposed) return;
    _folio.session.health = snap.health;
    _folio.replaceSettings(snap.settings);
    await _folio.onLocaleSynced?.call(_folio.prefs.settings.locale);
    _folio.catalog
      ..providers = snap.providers
      ..assistants = snap.assistants;
    final threads = _folio.withoutPendingDeletes(snap.threads);
    _folio.threadStore.threads = threads;
    if (threads.isNotEmpty) {
      await _folio.activateThread(
        threads.first,
        snapshot: snap.activeThreadId == threads.first.id ? snap : null,
      );
    }
    await _folio.refreshStorageFiles();
    await loadConfig();
    _folio.notify();
  }
}

/// Database backup, two-step validated restore, and unused-file cleanup bar.
class StorageDatabaseActions extends StatefulWidget {
  const StorageDatabaseActions({
    super.key,
    required this.controller,
    required this.onBackup,
  });

  final FolioController controller;
  final VoidCallback onBackup;

  @override
  State<StorageDatabaseActions> createState() => _StorageDatabaseActionsState();
}

class _StorageDatabaseActionsState extends State<StorageDatabaseActions> {
  late final SnapshotSyncController _sync = SnapshotSyncController(
    widget.controller,
  );
  String? _pendingRestorePath;

  @override
  void dispose() {
    _sync.dispose();
    super.dispose();
  }

  Future<void> _pickRestoreFile() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsStorageRestoreDb),
      filterLabel: l10n.t(L10nKey.fileFilterDatabase),
      filterSpec: '*.sqlite3',
    );
    if (chosen != null && chosen.isNotEmpty && mounted) {
      setState(() => _pendingRestorePath = chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: _sync,
      builder: (context, _) {
        final blocked = _sync.busy || ctrl.hasAnyActiveRun;
        return BistreActionBar(
          breakpoint: 520,
          secondary: [
            EngravedButton(
              label: l10n.t(L10nKey.settingsStorageBackupDb),
              compact: true,
              onPressed: widget.onBackup,
            ),
            if (_pendingRestorePath case final p?) ...[
              EngravedButton(
                key: const Key('storage.restore.confirm'),
                label: l10n.t(L10nKey.settingsStorageRestoreDbConfirm, {
                  'name': p.split(RegExp(r'[/\\]')).last,
                }),
                compact: true,
                icon: BistreUiIcon.refresh,
                iconColor: theme.statusErr,
                onPressed: blocked
                    ? null
                    : () {
                        setState(() => _pendingRestorePath = null);
                        unawaited(_sync.restoreDatabaseFrom(p));
                      },
              ),
              EngravedButton(
                key: const Key('storage.restore.cancel'),
                label: l10n.t(L10nKey.settingsStorageRestoreDbCancel),
                compact: true,
                onPressed: () => setState(() => _pendingRestorePath = null),
              ),
            ] else
              EngravedButton(
                key: const Key('storage.restore'),
                label: l10n.t(L10nKey.settingsStorageRestoreDb),
                compact: true,
                onPressed: blocked ? null : () => unawaited(_pickRestoreFile()),
              ),
            EngravedButton(
              label: l10n.t(L10nKey.settingsStorageCleanUnused),
              compact: true,
              onPressed: () => unawaited(ctrl.cleanUnusedStorageFiles()),
            ),
          ],
        );
      },
    );
  }
}
