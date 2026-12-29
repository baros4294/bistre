import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_rows.dart' show settingsTrailingActionWidth;

/// Calm archival hairline-ruled ledger for destructive local data reset and wipe actions.
///
/// Separates irreversible operations from routine storage inspection using directional
/// `2.5 px` `statusErr` rubric rails and inline two-press confirmation (zero modal
/// boilerplate or nested boxes).
class StorageResetLedger extends StatelessWidget {
  const StorageResetLedger({super.key, required this.controller});

  final FolioController controller;

  Widget _confirmButton(
    BuildContext context,
    BistreLocalizationController l10n,
    L10nKey labelKey,
    L10nKey confirmKey,
    BistreUiIcon icon,
    Future<void> Function() action, {
    Key? key,
    Map<String, Object?> confirmArgs = const <String, Object?>{},
  }) => SizedBox(
    width: settingsTrailingActionWidth(context),
    child: BistreTwoPressConfirmButton.labeled(
      key: key,
      label: l10n.t(labelKey),
      confirmLabel: l10n.t(confirmKey, confirmArgs),
      icon: icon,
      iconSize: 13,
      dangerHint: true,
      onConfirmed: () => unawaited(action()),
    ),
  );

  Widget _rubricRow(
    BistreThemeData theme, {
    required Key rubricKey,
    required Widget child,
  }) => SettingsRubricRow(
    rubricKey: rubricKey,
    rubricColor: theme.statusErr,
    padding: const EdgeInsetsDirectional.fromSTEB(10, 0, 0, 0),
    rubricInset: 10,
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = controller;
    final wipePending = ctrl.libraryController.dataWipePending;
    return BistreSettingsSection(
      key: const Key('storage_reset_ledger'),
      children: [
        if (ctrl.threads.isNotEmpty)
          _rubricRow(
            theme,
            rubricKey: const Key('storage_reset_chats_rubric'),
            child: BistreSettingRow(
              label: tr(L10nKey.settingsStorageDeleteAllChats),
              trailing: _confirmButton(
                context,
                l10n,
                L10nKey.sidebarClearAll,
                L10nKey.sidebarClearAllConfirm,
                BistreUiIcon.trash,
                ctrl.threadController.clearAllThreads,
                key: const Key('storage_delete_all_chats_btn'),
                confirmArgs: {'count': ctrl.threads.length},
              ),
            ),
          ),
        _rubricRow(
          theme,
          rubricKey: const Key('storage_reset_settings_rubric'),
          child: BistreSettingRow(
            anchorKey: 'updates.reset_settings',
            label: tr(L10nKey.settingsStorageResetSettings),
            trailing: _confirmButton(
              context,
              l10n,
              L10nKey.settingsStorageResetSettingsAction,
              L10nKey.settingsStorageResetSettingsConfirm,
              BistreUiIcon.refresh,
              ctrl.resetUserSettings,
              key: const Key('storage_reset_settings_btn'),
            ),
          ),
        ),
        _rubricRow(
          theme,
          rubricKey: const Key('storage_erase_all_rubric'),
          child: BistreSettingRow(
            anchorKey: 'updates.erase_all',
            label: tr(L10nKey.settingsStorageEraseAll),
            description: wipePending
                ? tr(L10nKey.settingsStorageErasePending)
                : null,
            trailing: wipePending
                ? SizedBox(
                    width: settingsTrailingActionWidth(context),
                    child: EngravedButton(
                      key: const Key('storage_erase_cancel_btn'),
                      label: tr(L10nKey.settingsStorageEraseCancel),
                      compact: true,
                      onPressed: () =>
                          unawaited(ctrl.libraryController.cancelDataWipe()),
                    ),
                  )
                : _confirmButton(
                    context,
                    l10n,
                    L10nKey.settingsStorageEraseAction,
                    L10nKey.settingsStorageEraseConfirm,
                    BistreUiIcon.trash,
                    ctrl.libraryController.requestDataWipe,
                    key: const Key('storage_erase_all_btn'),
                  ),
          ),
        ),
      ],
    );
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
  String? _pendingRestorePath;
  bool _busy = false;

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

  Future<void> _restoreDatabase(String srcPath) async {
    if (_busy) return;
    setState(() => _busy = true);
    final ctrl = widget.controller;
    try {
      await ctrl.gateway.restoreDatabase(srcPath);
      await ctrl.rehydrateAfterDatabaseRestore();
      if (ctrl.disposed) return;
      ctrl.showToast(L10nKey.toastDatabaseRestored, tone: ToastTone.ok);
    } catch (e) {
      ctrl.noteNonFatal('restore_database', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final tr = BistreLocalizations.of(context).t, ctrl = widget.controller;
    EngravedButton btn(
      L10nKey k,
      VoidCallback? onTap, {
      Key? key,
      BistreUiIcon? icon,
      Color? iconColor,
      bool quiet = true,
    }) => EngravedButton(
      key: key,
      label: tr(k),
      compact: true,
      borderless: quiet,
      quiet: quiet,
      icon: icon,
      iconColor: iconColor,
      onPressed: onTap,
    );
    return ListenableBuilder(
      listenable: ctrl.session.runProjectionRevision,
      builder: (context, _) {
        final blocked = _busy || ctrl.hasAnyActiveRun;
        final bar = BistreActionBar(
          secondary: [
            btn(
              L10nKey.settingsStorageBackupDb,
              widget.onBackup,
              icon: BistreUiIcon.download,
              iconColor: theme.accentBrass,
              quiet: false,
            ),
            if (_pendingRestorePath case final restorePath?) ...[
              EngravedButton(
                key: const Key('storage.restore.confirm'),
                label: tr(L10nKey.settingsStorageRestoreDbConfirm, {
                  'name': restorePath.split(RegExp(r'[/\\]')).last,
                }),
                compact: true,
                icon: BistreUiIcon.refresh,
                iconColor: theme.statusErr,
                onPressed: blocked
                    ? null
                    : () {
                        setState(() => _pendingRestorePath = null);
                        unawaited(_restoreDatabase(restorePath));
                      },
              ),
              btn(
                L10nKey.settingsStorageRestoreDbCancel,
                () => setState(() => _pendingRestorePath = null),
                key: const Key('storage.restore.cancel'),
              ),
            ] else
              btn(
                L10nKey.settingsStorageRestoreDb,
                blocked ? null : () => unawaited(_pickRestoreFile()),
                key: const Key('storage.restore'),
                icon: BistreUiIcon.refresh,
              ),
            btn(
              L10nKey.settingsStorageCleanUnused,
              blocked
                  ? null
                  : () => unawaited(
                      ctrl.otaStorageController.cleanUnusedStorageFiles(),
                    ),
              key: const Key('storage.cleanUnused'),
              icon: BistreUiIcon.trash,
            ),
          ],
        );
        if (!ctrl.hasAnyActiveRun) return bar;
        return bistreColumn(
          [
            bar,
            InkText.caption(
              tr(L10nKey.settingsStorageActiveRunsNotice),
              color: theme.statusWarn,
            ),
          ],
          spacing: 6,
          start: true,
        );
      },
    );
  }
}
