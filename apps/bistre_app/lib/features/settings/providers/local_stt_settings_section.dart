import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/folio_controller_base.dart';

/// Desktop-only offline speech-to-text model manager rendered inside
/// Settings > Default models > Offline speech to text. Hidden on Android.
class LocalSttSettingsSection extends StatefulWidget {
  const LocalSttSettingsSection({
    super.key,
    required this.controller,
    @visibleForTesting this.isDesktopOverride,
  });

  final FolioController controller;
  final bool? isDesktopOverride;

  @override
  State<LocalSttSettingsSection> createState() =>
      _LocalSttSettingsSectionState();
}

class _LocalSttSettingsSectionState extends State<LocalSttSettingsSection> {
  EngineLocalSttStatus? _status;
  Timer? _pollTimer;
  bool _polling = false, _loading = false, _busy = false;
  String? _loadError, _actionError;

  bool get _isDesktop =>
      widget.isDesktopOverride ?? !BistrePowerGuardHost.isAndroid;

  @override
  void initState() {
    super.initState();
    if (_isDesktop) unawaited(_refreshStatus());
  }

  @override
  void didUpdateWidget(covariant LocalSttSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller && _isDesktop) {
      unawaited(_refreshStatus());
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _syncPolling(EngineLocalSttStatus status) {
    if (!status.hasActiveDownload) {
      _stopPolling();
      return;
    }
    _pollTimer ??= Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => unawaited(_refreshStatus(silent: true)),
    );
  }

  String _errText(Object e) =>
      switch (FolioControllerBase.extractDiagDetail(e)) {
        final String d when d.isNotEmpty => d,
        _ => FolioControllerBase.extractDiagKey(e),
      };

  void _applyStatus(EngineLocalSttStatus next) {
    setState(() {
      _status = next;
      _loading = false;
      _loadError = _actionError = null;
    });
    _syncPolling(next);
  }

  Future<void> _refreshStatus({bool silent = false}) async {
    if (_polling || !mounted || !_isDesktop) return;
    _polling = true;
    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final next = await widget.controller.gateway.localSttStatus();
      if (mounted) _applyStatus(next);
    } catch (e) {
      if (!mounted) return;
      widget.controller.noteNonFatal('local_stt_status', e);
      _stopPolling();
      setState(() {
        _loading = false;
        final err = _errText(e);
        if (_status == null) {
          _loadError = err;
        } else {
          _actionError = err;
        }
      });
    } finally {
      _polling = false;
    }
  }

  Future<void> _runAction(
    Future<EngineLocalSttStatus> Function() action, {
    bool refreshSettings = false,
  }) async {
    if (_busy || !mounted) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final next = await action();
      if (!mounted) return;
      _applyStatus(next);
      if (refreshSettings) {
        await widget.controller.settingsController.refreshSettingsProjection();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _actionError = _errText(e));
      widget.controller.noteNonFatal('local_stt_action', e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _padRow(Widget label, {Key? key, Widget? control}) => Padding(
    key: key,
    padding: BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12),
    child: control == null
        ? label
        : LabelControlLayout(
            gap: BistreSpacing.s12,
            label: label,
            control: control,
          ),
  );

  Widget _statusLine(
    BistreStatusShape shape,
    Color color,
    String text, {
    FontWeight? weight,
  }) => bistreRow([
    BistreStatusMark(shape: shape, color: color, size: 10),
    InkText.caption(text, color: color, fontWeight: weight).flexible,
  ], spacing: 5);

  Widget _actionBtn(
    BistreLocalizationController l10n,
    String keyId,
    L10nKey labelKey,
    Future<EngineLocalSttStatus> Function() action, {
    bool primary = false,
    bool quiet = false,
    bool destructive = false,
    bool refreshSettings = false,
  }) => EngravedButton(
    key: ValueKey('local_stt_$keyId'),
    label: l10n.t(labelKey),
    compact: true,
    primary: primary,
    quiet: quiet,
    destructive: destructive,
    onPressed: _busy
        ? null
        : () => unawaited(_runAction(action, refreshSettings: refreshSettings)),
  );

  Widget _modelStatus(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineLocalSttModel m,
    bool selected,
  ) {
    final t = l10n.t;
    final (msg, badge) = switch (m.state) {
      EngineLocalSttInstallState.downloading => (
        t(L10nKey.settingsDefaultModelsSttLocalStateDownloading, {
          'percent': '${m.progress?.percent ?? 0}',
        }),
        null,
      ),
      EngineLocalSttInstallState.verifying => (
        t(L10nKey.settingsDefaultModelsSttLocalStateVerifying),
        (BistreStatusShape.ring, theme.accentBrass, null),
      ),
      EngineLocalSttInstallState.installed => (
        t(
          selected
              ? L10nKey.settingsDefaultModelsSttLocalActionActive
              : L10nKey.settingsDefaultModelsSttLocalStateInstalled,
        ),
        selected
            ? (BistreStatusShape.filledCheck, theme.statusOk, FontWeight.w500)
            : null,
      ),
      EngineLocalSttInstallState.error => (
        '${t(L10nKey.settingsDefaultModelsSttLocalStateError)}${(m.lastError?.isNotEmpty ?? false) ? ': ${m.lastError}' : ''}',
        (BistreStatusShape.cross, theme.statusErr, null),
      ),
      EngineLocalSttInstallState.notInstalled => (
        t(L10nKey.settingsDefaultModelsSttLocalStateNotInstalled),
        null,
      ),
    };
    final child = m.state == EngineLocalSttInstallState.downloading
        ? bistreColumn(
            [
              InkText.caption(
                msg,
                color: theme.inkSecondary,
                tabularFigures: true,
              ),
              RepaintBoundary(
                child: FolioProgressBar(
                  progress: (m.progress?.percent ?? 0).clamp(0, 100) / 100.0,
                  height: 3.0,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                  semanticsLabel: msg,
                ),
              ),
            ],
            spacing: BistreSpacing.s4,
            start: true,
          )
        : badge != null
        ? _statusLine(badge.$1, badge.$2, msg, weight: badge.$3)
        : InkText.caption(msg, color: theme.inkMuted);
    return BistreLiveStatus(
      announcement: msg,
      debounce: m.state == EngineLocalSttInstallState.error
          ? Duration.zero
          : BistreLiveStatus.defaultDebounce,
      child: child,
    );
  }

  List<Widget> _modelActions(
    BistreLocalizationController l10n,
    EngineLocalSttModel m,
    bool selected,
  ) {
    final gw = widget.controller.gateway;
    return switch (m.state) {
      EngineLocalSttInstallState.downloading ||
      EngineLocalSttInstallState.verifying => [
        _actionBtn(
          l10n,
          'cancel_${m.id}',
          L10nKey.settingsDefaultModelsSttLocalActionCancel,
          () => gw.localSttCancelDownload(m.id),
          quiet: true,
        ),
      ],
      EngineLocalSttInstallState.installed => [
        if (!selected)
          _actionBtn(
            l10n,
            'use_${m.id}',
            L10nKey.settingsDefaultModelsSttLocalActionUse,
            () => gw.localSttSelectModel(m.id),
            primary: true,
            refreshSettings: true,
          ),
        _actionBtn(
          l10n,
          'remove_${m.id}',
          L10nKey.settingsDefaultModelsSttLocalActionRemove,
          () => gw.localSttRemoveModel(m.id),
          quiet: true,
          destructive: true,
        ),
      ],
      EngineLocalSttInstallState.notInstalled ||
      EngineLocalSttInstallState.error => [
        _actionBtn(
          l10n,
          'download_${m.id}',
          L10nKey.settingsDefaultModelsSttLocalActionDownload,
          () => gw.localSttDownloadModel(m.id),
          primary: selected,
        ),
      ],
    };
  }

  Widget _modelRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineLocalSttStatus status,
    EngineLocalSttModel m,
  ) {
    final selected = status.selectedModelId == m.id;
    final tierKey = switch (m.tier) {
      EngineLocalSttTier.fast => L10nKey.settingsDefaultModelsSttLocalTierFast,
      EngineLocalSttTier.balanced =>
        L10nKey.settingsDefaultModelsSttLocalTierBalanced,
      EngineLocalSttTier.highAccuracy =>
        L10nKey.settingsDefaultModelsSttLocalTierHighAccuracy,
    };
    return _padRow(
      key: ValueKey('local_stt_row_${m.id}'),
      bistreColumn(
        [
          bistreWrap(
            [
              InkText.compact(m.displayLabel, color: theme.inkPrimary),
              InkText.caption(l10n.t(tierKey), color: theme.inkSecondary),
              InkText.caption(
                l10n.fileSize(
                  m.installedBytes > 0 ? m.installedBytes : m.sizeBytes,
                ),
                color: theme.inkMuted,
                tabularFigures: true,
              ),
            ],
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s4,
            center: true,
          ),
          _modelStatus(theme, l10n, m, selected),
        ],
        spacing: BistreSpacing.s4,
        start: true,
      ),
      control: bistreWrap(
        _modelActions(l10n, m, selected),
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        center: true,
      ),
    );
  }

  Widget _footerRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineLocalSttStatus status,
  ) {
    final t = l10n.t, loadedId = status.activeLoadedModelId;
    final loadedName = loadedId == null
        ? ''
        : (status.models
                  .where((m) => m.id == loadedId)
                  .firstOrNull
                  ?.displayLabel ??
              loadedId);
    final actionErrorText = _actionError == null
        ? null
        : l10n.resolveDiagnosticText(_actionError!);
    final summary = bistreColumn(
      [
        InkText.caption(
          t(L10nKey.settingsDefaultModelsSttLocalDiskUsage, {
            'size': l10n.fileSize(status.totalDiskBytes),
          }),
          color: theme.inkMuted,
          tabularFigures: true,
        ),
        if (loadedName.isNotEmpty)
          InkText.caption(
            t(L10nKey.settingsDefaultModelsSttLocalLoadedStatus, {
              'model': loadedName,
            }),
            color: theme.inkSecondary,
          ),
        if (actionErrorText case final msg?)
          BistreLiveStatus(
            announcement: msg,
            child: InkText.caption(msg, color: theme.statusErr),
          ),
      ],
      spacing: BistreSpacing.s4,
      start: true,
    );
    return _padRow(
      summary,
      key: const ValueKey('local_stt_footer_row'),
      control: loadedId == null
          ? null
          : _actionBtn(
              l10n,
              'unload_button',
              L10nKey.settingsDefaultModelsSttLocalActionUnload,
              widget.controller.gateway.localSttUnload,
              quiet: true,
            ),
    );
  }

  Widget _buildStateRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final t = l10n.t;
    if (_loading) {
      final msg = t(L10nKey.settingsLocalSttLoading);
      return _padRow(
        key: const ValueKey('local_stt_loading_row'),
        BistreLiveStatus(
          announcement: msg,
          child: bistreRow([
            StreamingPulseDot(
              reduceMotionOverride: widget.controller.reduceMotionOverride,
            ),
            InkText.caption(msg, color: theme.inkMuted).flexible,
          ], spacing: BistreSpacing.s8),
        ),
      );
    }
    if (_loadError case final err?) {
      final detail = l10n.resolveDiagnosticText(err);
      final msg =
          '${t(L10nKey.settingsLocalSttLoadError)}${detail.isEmpty ? '' : ' ($detail)'}';
      return _padRow(
        BistreLiveStatus(
          announcement: msg,
          child: _statusLine(BistreStatusShape.cross, theme.statusErr, msg),
        ),
        key: const ValueKey('local_stt_error_row'),
        control: EngravedButton(
          key: const ValueKey('local_stt_retry_button'),
          label: t(L10nKey.commonRetry),
          compact: true,
          onPressed: () => unawaited(_refreshStatus()),
        ),
      );
    }
    return FolioEmptyState.compact(
      key: const ValueKey('local_stt_unavailable_empty'),
      icon: BistreUiIcon.mic,
      title: t(L10nKey.settingsLocalSttUnavailable),
      announce: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isDesktop) return const SizedBox.shrink();
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      anchorKey: 'providers.local_stt',
      title: l10n.t(L10nKey.settingsDefaultModelsSttLocalHeading),
      subtitle: l10n.t(L10nKey.settingsDefaultModelsSttLocalHint),
      children: _status == null || _status!.models.isEmpty
          ? [_buildStateRow(theme, l10n)]
          : [
              for (final m in _status!.models)
                _modelRow(theme, l10n, _status!, m),
              _footerRow(theme, l10n, _status!),
            ],
    );
  }
}
