import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_helpers.dart';
import 'settings_rows.dart';
import 'snapshot_sync_controller.dart';

/// Encrypted WebDAV / S3-compatible snapshot sync section rendered inside Storage settings.
class SnapshotSyncSection extends StatefulWidget {
  const SnapshotSyncSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<SnapshotSyncSection> createState() => _SnapshotSyncSectionState();
}

class _SnapshotSyncSectionState extends State<SnapshotSyncSection> {
  late SnapshotSyncController _sync;
  final TextEditingController _endpointCtrl = TextEditingController();
  final TextEditingController _prefixCtrl = TextEditingController();
  final TextEditingController _usernameCtrl = TextEditingController();
  final TextEditingController _secretCtrl = TextEditingController();
  final TextEditingController _bucketCtrl = TextEditingController();
  final TextEditingController _regionCtrl = TextEditingController();
  final TextEditingController _passphraseCtrl = TextEditingController();
  final FocusNode _endpointFocus = FocusNode();
  final FocusNode _prefixFocus = FocusNode();
  final FocusNode _usernameFocus = FocusNode();
  final FocusNode _secretFocus = FocusNode();
  final FocusNode _bucketFocus = FocusNode();
  final FocusNode _regionFocus = FocusNode();
  final FocusNode _passphraseFocus = FocusNode();

  String _backend = 'disabled';
  bool _includeProviders = false;
  bool _rememberPassphrase = false;
  bool _confirmingPull = false;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    _sync = SnapshotSyncController(widget.controller)
      ..addListener(_onSyncChanged);
    _hydrateFromConfig(_sync.config, force: true);
    unawaited(_sync.loadConfig());
  }

  @override
  void didUpdateWidget(covariant SnapshotSyncSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _sync
        ..removeListener(_onSyncChanged)
        ..dispose();
      _sync = SnapshotSyncController(widget.controller)
        ..addListener(_onSyncChanged);
      _hydrateFromConfig(_sync.config, force: true);
      unawaited(_sync.loadConfig());
    }
  }

  @override
  void dispose() {
    _sync
      ..removeListener(_onSyncChanged)
      ..dispose();
    disposeNotifiers(<ChangeNotifier>[
      _endpointCtrl,
      _prefixCtrl,
      _usernameCtrl,
      _secretCtrl,
      _bucketCtrl,
      _regionCtrl,
      _passphraseCtrl,
      _endpointFocus,
      _prefixFocus,
      _usernameFocus,
      _secretFocus,
      _bucketFocus,
      _regionFocus,
      _passphraseFocus,
    ]);
    super.dispose();
  }

  void _onSyncChanged() {
    if (!_dirty) _hydrateFromConfig(_sync.config, force: false);
    if (mounted) setState(() {});
  }

  void _hydrateFromConfig(EngineSyncConfig cfg, {required bool force}) {
    if (!force && _dirty) return;
    _backend = cfg.backend;
    _includeProviders = cfg.includeProviders;
    _rememberPassphrase = cfg.rememberPassphrase;
    _syncField(_endpointCtrl, _endpointFocus, cfg.endpoint);
    _syncField(_prefixCtrl, _prefixFocus, cfg.remotePrefix);
    _syncField(_usernameCtrl, _usernameFocus, cfg.username);
    _syncField(_bucketCtrl, _bucketFocus, cfg.bucket);
    _syncField(_regionCtrl, _regionFocus, cfg.region);
  }

  void _syncField(TextEditingController c, FocusNode f, String desired) {
    if (f.hasFocus || isImeComposing(c.value)) return;
    if (c.text != desired) c.text = desired;
  }

  Future<void> _saveConfig() async {
    final secretText = _secretCtrl.text.trim();
    final passText = _passphraseCtrl.text.trim();
    final saved = await _sync.saveConfig(
      EngineSyncConfigInput(
        backend: _backend,
        endpoint: _endpointCtrl.text.trim(),
        remotePrefix: _prefixCtrl.text.trim(),
        username: _usernameCtrl.text.trim(),
        bucket: _bucketCtrl.text.trim(),
        region: _regionCtrl.text.trim(),
        includeProviders: _includeProviders,
        rememberPassphrase: _rememberPassphrase,
        secret: secretText.isNotEmpty ? secretText : null,
        cachedPassphrase: _rememberPassphrase && passText.isNotEmpty
            ? passText
            : null,
        clearCachedPassphrase: !_rememberPassphrase,
      ),
    );
    if (!mounted || !saved) return;
    setState(() {
      _dirty = false;
      _secretCtrl.clear();
      if (_rememberPassphrase) _passphraseCtrl.clear();
    });
  }

  Future<bool> _ensureSaved() async {
    if (!_dirty) return true;
    await _saveConfig();
    return mounted && !_dirty;
  }

  Future<void> _testConnection() async {
    if (await _ensureSaved()) await _sync.testConnection();
  }

  Future<void> _push({bool forceOverwrite = false}) async {
    if (!await _ensureSaved()) return;
    await _sync.pushSnapshot(
      passphrase: _passphraseCtrl.text.trim(),
      forceOverwrite: forceOverwrite,
    );
  }

  Future<void> _pull() async {
    if (!await _ensureSaved()) return;
    setState(() => _confirmingPull = false);
    await _sync.pullSnapshot(passphrase: _passphraseCtrl.text.trim());
  }

  String _formatSyncTime(int unixMs) {
    if (unixMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixMs).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }

  Widget _field(
    BistreThemeData theme,
    String keyName,
    String label,
    TextEditingController ctrl,
    FocusNode focus, {
    String placeholder = '',
    bool obscure = false,
  }) => Padding(
    padding: const EdgeInsetsDirectional.only(bottom: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(label, role: InkTextRole.captionMeta, color: theme.inkMuted),
        const SizedBox(height: 4),
        QuillInput(
          key: Key(keyName),
          controller: ctrl,
          focusNode: focus,
          placeholder: placeholder,
          semanticsLabel: label,
          obscureText: obscure,
          onChanged: (_) {
            if (!_dirty) setState(() => _dirty = true);
          },
          onSubmitted: () => unawaited(_saveConfig()),
        ),
      ],
    ),
  );

  Widget _buildFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineSyncConfig cfg,
  ) {
    final isS3 = _backend == 's3';
    final savedHint = l10n.t(L10nKey.settingsSyncSecretSavedHint);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field(
            theme,
            'sync.endpoint',
            l10n.t(L10nKey.settingsSyncEndpoint),
            _endpointCtrl,
            _endpointFocus,
            placeholder: l10n.t(L10nKey.settingsSyncEndpointPlaceholder),
          ),
          if (isS3) ...[
            _field(
              theme,
              'sync.bucket',
              l10n.t(L10nKey.settingsSyncBucket),
              _bucketCtrl,
              _bucketFocus,
              placeholder: 'my-bistre-snapshots',
            ),
            _field(
              theme,
              'sync.region',
              l10n.t(L10nKey.settingsSyncRegion),
              _regionCtrl,
              _regionFocus,
              placeholder: 'us-east-1',
            ),
          ],
          _field(
            theme,
            'sync.prefix',
            l10n.t(L10nKey.settingsSyncPrefix),
            _prefixCtrl,
            _prefixFocus,
            placeholder: l10n.t(L10nKey.settingsSyncPrefixPlaceholder),
          ),
          _field(
            theme,
            'sync.username',
            l10n.t(
              isS3
                  ? L10nKey.settingsSyncAccessKey
                  : L10nKey.settingsSyncUsername,
            ),
            _usernameCtrl,
            _usernameFocus,
          ),
          _field(
            theme,
            'sync.secret',
            l10n.t(
              isS3
                  ? L10nKey.settingsSyncSecretKey
                  : L10nKey.settingsSyncPassword,
            ),
            _secretCtrl,
            _secretFocus,
            placeholder: cfg.hasCredentials ? savedHint : '',
            obscure: true,
          ),
          _field(
            theme,
            'sync.passphrase',
            l10n.t(L10nKey.settingsSyncPassphrase),
            _passphraseCtrl,
            _passphraseFocus,
            placeholder: cfg.hasCachedPassphrase
                ? savedHint
                : l10n.t(L10nKey.settingsSyncPassphrasePlaceholder),
            obscure: true,
          ),
        ],
      ),
    );
  }

  Widget _buildConflictBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineRemoteSyncManifest conflict,
  ) => ColoredBox(
    color: theme.bgSurface.withValues(alpha: 0.55),
    child: Padding(
      padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkText(
            l10n.t(L10nKey.settingsSyncConflictBanner, <String, Object?>{
              'rev': conflict.revision,
              'device': conflict.deviceId,
            }),
            role: InkTextRole.captionMeta,
            color: theme.statusWarn,
          ),
          const SizedBox(height: 10),
          BistreActionBar(
            breakpoint: 480,
            primary: EngravedButton(
              key: const Key('sync.conflict.pull'),
              label: l10n.t(L10nKey.settingsSyncPull),
              primary: true,
              compact: true,
              onPressed: _sync.busy || ctrl.hasAnyActiveRun
                  ? null
                  : () => unawaited(_pull()),
            ),
            secondary: [
              EngravedButton(
                key: const Key('sync.conflict.force'),
                label: l10n.t(L10nKey.settingsSyncForceOverwrite),
                compact: true,
                onPressed: _sync.busy
                    ? null
                    : () => unawaited(_push(forceOverwrite: true)),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => Padding(
    padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
    child: BistreActionBar(
      breakpoint: 520,
      primary: EngravedButton(
        key: const Key('sync.save'),
        label: l10n.t(L10nKey.settingsSyncSave),
        primary: _dirty,
        compact: true,
        onPressed: _sync.busy ? null : () => unawaited(_saveConfig()),
      ),
      secondary: [
        EngravedButton(
          key: const Key('sync.test'),
          label: l10n.t(L10nKey.settingsSyncTest),
          compact: true,
          onPressed: _sync.busy ? null : () => unawaited(_testConnection()),
        ),
        EngravedButton(
          key: const Key('sync.push'),
          label: l10n.t(L10nKey.settingsSyncPush),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.exportIcon,
            size: 13,
            color: theme.inkSecondary,
          ),
          onPressed: _sync.busy ? null : () => unawaited(_push()),
        ),
        EngravedButton(
          key: const Key('sync.pull'),
          label: _confirmingPull
              ? l10n.t(L10nKey.settingsSyncPullConfirm)
              : l10n.t(L10nKey.settingsSyncPull),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.download,
            size: 13,
            color: _confirmingPull ? theme.statusErr : theme.inkSecondary,
          ),
          onPressed: _sync.busy || ctrl.hasAnyActiveRun
              ? null
              : () => _confirmingPull
                    ? unawaited(_pull())
                    : setState(() => _confirmingPull = true),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final cfg = _sync.config;
    final statusText = cfg.lastSyncedRevision > 0
        ? l10n.t(L10nKey.settingsSyncStatusSynced, <String, Object?>{
            'rev': cfg.lastSyncedRevision,
            'time': _formatSyncTime(cfg.lastSyncedAtMs),
          })
        : l10n.t(L10nKey.settingsSyncStatusNever);

    return BistreSettingsSection(
      anchorKey: 'updates.sync',
      title: l10n.t(L10nKey.settingsSyncTitle),
      subtitle: l10n.t(L10nKey.settingsSyncSubtitle),
      children: [
        BistreSettingRow(
          label: l10n.t(L10nKey.settingsSyncBackend),
          description: statusText,
          trailing: BistreSegmentedControl<String>(
            selected: _backend,
            options: settingsSegmentedOptions<String>(l10n, const [
              ('disabled', L10nKey.settingsSyncBackendOff),
              ('webdav', L10nKey.settingsSyncBackendWebdav),
              ('s3', L10nKey.settingsSyncBackendS3),
            ]),
            onSelected: (next) => setState(() {
              _backend = next;
              _dirty = true;
              _confirmingPull = false;
            }),
          ),
        ),
        if (_backend != 'disabled') ...[
          _buildFields(theme, l10n, cfg),
          SettingsToggleRow(
            label: l10n.t(L10nKey.settingsSyncRememberPassphrase),
            value: _rememberPassphrase,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => setState(() {
              _rememberPassphrase = v;
              _dirty = true;
            }),
          ),
          SettingsToggleRow(
            label: l10n.t(L10nKey.settingsSyncIncludeProviders),
            description: l10n.t(L10nKey.settingsSyncIncludeProvidersHint),
            value: _includeProviders,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => setState(() {
              _includeProviders = v;
              _dirty = true;
            }),
          ),
          if (_sync.conflictManifest case final conflict?)
            _buildConflictBanner(theme, l10n, ctrl, conflict),
          _buildActionBar(theme, l10n, ctrl),
        ] else if (_dirty)
          Padding(
            padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: EngravedButton(
                key: const Key('sync.save'),
                label: l10n.t(L10nKey.settingsSyncSave),
                primary: true,
                compact: true,
                onPressed: _sync.busy ? null : () => unawaited(_saveConfig()),
              ),
            ),
          ),
      ],
    );
  }
}
