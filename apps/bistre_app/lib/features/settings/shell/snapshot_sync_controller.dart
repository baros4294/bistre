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

  Future<void> loadConfig() async {
    try {
      config = await _folio.gateway.getSyncConfig();
      _emit();
    } catch (e) {
      _folio.noteNonFatal('load_sync_config', e);
    }
  }

  Future<T> _runBusy<T>({
    required T fallbackValue,
    required L10nKey errorKey,
    required Future<T> Function() action,
  }) async {
    if (busy) return fallbackValue;
    busy = true;
    _emit();
    try {
      return await action();
    } catch (e) {
      _reportError(e, fallback: errorKey);
      return fallbackValue;
    } finally {
      busy = false;
      _emit();
    }
  }

  Future<bool> saveConfig(EngineSyncConfigInput input) => _runBusy<bool>(
    fallbackValue: false,
    errorKey: L10nKey.diagSyncFailed,
    action: () async {
      config = await _folio.gateway.saveSyncConfig(input);
      conflictManifest = null;
      _folio.showToast(L10nKey.toastSyncSaved);
      return true;
    },
  );

  Future<EngineSyncTestResult?> testConnection() =>
      _runBusy<EngineSyncTestResult?>(
        fallbackValue: null,
        errorKey: L10nKey.diagSyncFailed,
        action: () async {
          final result = await _folio.gateway.testSyncConnection();
          _folio.showToast(L10nKey.toastSyncTestOk);
          return result;
        },
      );

  Future<EngineSyncPushResult?> pushSnapshot({
    String? passphrase,
    bool forceOverwrite = false,
  }) => _runBusy<EngineSyncPushResult?>(
    fallbackValue: null,
    errorKey: L10nKey.diagSyncFailed,
    action: () async {
      final clean = passphrase?.trim();
      final result = await _folio.gateway.pushSyncSnapshot(
        passphrase: clean != null && clean.isNotEmpty ? clean : null,
        forceOverwrite: forceOverwrite,
      );
      if (result.isConflict) {
        conflictManifest = result.remoteManifest;
        _folio.showToast(L10nKey.diagSyncConflict, tone: ToastTone.error);
        return result;
      }
      conflictManifest = null;
      config = await _folio.gateway.getSyncConfig();
      _folio.showToast(L10nKey.toastSyncPushed);
      return result;
    },
  );

  Future<bool> pullSnapshot({String? passphrase}) => _runBusy<bool>(
    fallbackValue: false,
    errorKey: L10nKey.diagSyncFailed,
    action: () async {
      final clean = passphrase?.trim();
      await _folio.gateway.pullSyncSnapshot(
        passphrase: clean != null && clean.isNotEmpty ? clean : null,
      );
      conflictManifest = null;
      await _reloadAfterRestore();
      _folio.showToast(L10nKey.toastSyncPulled);
      return true;
    },
  );

  Future<bool> restoreDatabaseFrom(String srcPath) => _runBusy<bool>(
    fallbackValue: false,
    errorKey: L10nKey.diagStorageIoError,
    action: () async {
      await _folio.gateway.restoreDatabase(srcPath);
      await _reloadAfterRestore();
      _folio.showToast(L10nKey.toastDatabaseRestored);
      return true;
    },
  );

  void _reportError(Object error, {required L10nKey fallback}) {
    _folio.fail(error);
    _folio.showToast(
      L10nKey.byKey[FolioController.extractDiagnosticKey(error)] ?? fallback,
      tone: ToastTone.error,
    );
  }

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
    _folio.catalog.providers = snap.providers;
    _folio.catalog.assistants = snap.assistants;
    _folio.threadStore.threads = _folio.withoutPendingDeletes(snap.threads);
    if (_folio.threadStore.threads.isNotEmpty) {
      final first = _folio.threadStore.threads.first;
      await _folio.activateThread(
        first,
        snapshot: snap.activeThreadId == first.id ? snap : null,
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
      builder: (context, _) => BistreActionBar(
        breakpoint: 520,
        secondary: [
          EngravedButton(
            label: l10n.t(L10nKey.settingsStorageBackupDb),
            compact: true,
            onPressed: widget.onBackup,
          ),
          if (_pendingRestorePath case final restorePath?) ...[
            EngravedButton(
              key: const Key('storage.restore.confirm'),
              label: l10n.t(
                L10nKey.settingsStorageRestoreDbConfirm,
                <String, Object?>{
                  'name': restorePath.split(RegExp(r'[/\\]')).last,
                },
              ),
              compact: true,
              leading: BistreIcon(
                BistreUiIcon.refresh,
                size: 13,
                color: theme.statusErr,
              ),
              onPressed: _sync.busy || ctrl.hasAnyActiveRun
                  ? null
                  : () {
                      setState(() => _pendingRestorePath = null);
                      unawaited(_sync.restoreDatabaseFrom(restorePath));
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
              onPressed: _sync.busy || ctrl.hasAnyActiveRun
                  ? null
                  : () => unawaited(_pickRestoreFile()),
            ),
          EngravedButton(
            label: l10n.t(L10nKey.settingsStorageCleanUnused),
            compact: true,
            onPressed: () => unawaited(ctrl.cleanUnusedStorageFiles()),
          ),
        ],
      ),
    );
  }
}
