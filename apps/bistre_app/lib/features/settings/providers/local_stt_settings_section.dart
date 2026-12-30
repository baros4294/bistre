import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/folio_controller_base.dart';

/// Formats a byte count into a compact human-readable label (e.g. `57 MB`).
String formatLocalSttBytes(int bytes) {
  if (bytes <= 0) return '0 MB';
  const kb = 1024.0, mb = kb * 1024.0, gb = mb * 1024.0;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  if (bytes >= mb) return '${(bytes / mb).round()} MB';
  return '${(bytes / kb).round()} KB';
}

/// Desktop-only offline speech-to-text model manager rendered inside
/// Settings > Default models > Speech to text. Hidden on Android.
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
  static const Duration _kPollInterval = Duration(milliseconds: 350);

  EngineLocalSttStatus? _status;
  Timer? _pollTimer;
  bool _polling = false;
  bool _busy = false;
  String? _actionError;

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
    _stopPolling();
    super.dispose();
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _syncPolling(EngineLocalSttStatus status) {
    if (status.hasActiveDownload) {
      _pollTimer ??= Timer.periodic(
        _kPollInterval,
        (_) => unawaited(_refreshStatus()),
      );
    } else {
      _stopPolling();
    }
  }

  Future<void> _refreshStatus() async {
    if (_polling || !mounted || !_isDesktop) return;
    _polling = true;
    try {
      final next = await widget.controller.gateway.localSttStatus();
      if (!mounted) return;
      setState(() {
        _status = next;
        _actionError = null;
      });
      _syncPolling(next);
    } catch (e) {
      if (!mounted) return;
      widget.controller.noteNonFatal('local_stt_status', e);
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
      setState(() => _status = next);
      _syncPolling(next);
      if (refreshSettings) {
        await widget.controller.settingsController.refreshSettingsProjection();
      }
    } catch (e) {
      if (!mounted) return;
      final detail = FolioControllerBase.extractDiagDetail(e);
      setState(
        () => _actionError = (detail != null && detail.isNotEmpty)
            ? detail
            : FolioControllerBase.extractDiagKey(e),
      );
      widget.controller.noteNonFatal('local_stt_action', e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _tierLabel(BistreLocalizationController l10n, EngineLocalSttTier t) =>
      switch (t) {
        EngineLocalSttTier.fast => l10n.t(
          L10nKey.settingsDefaultModelsSttLocalTierFast,
        ),
        EngineLocalSttTier.balanced => l10n.t(
          L10nKey.settingsDefaultModelsSttLocalTierBalanced,
        ),
        EngineLocalSttTier.highAccuracy => l10n.t(
          L10nKey.settingsDefaultModelsSttLocalTierHighAccuracy,
        ),
      };

  Widget _sttStatusLine(
    BistreStatusShape shape,
    Color color,
    String text, {
    FontWeight? weight,
    int? maxLines,
  }) => bistreRow([
    BistreStatusMark(shape: shape, color: color, size: 10),
    InkText.caption(
      text,
      color: color,
      fontWeight: weight,
      maxLines: maxLines,
      overflow: maxLines == null ? null : TextOverflow.ellipsis,
    ).flexible,
  ], spacing: 5);

  Widget _sttActionBtn(
    Key key,
    String label,
    Future<EngineLocalSttStatus> Function() action, {
    bool primary = false,
    bool quiet = false,
    bool destructive = false,
    bool refreshSettings = false,
  }) => AdaptiveTapTarget(
    compact: true,
    child: EngravedButton(
      key: key,
      label: label,
      compact: true,
      primary: primary,
      quiet: quiet,
      destructive: destructive,
      onPressed: _busy
          ? null
          : () =>
                unawaited(_runAction(action, refreshSettings: refreshSettings)),
    ),
  );

  Widget _buildModelStatus(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineLocalSttModel model,
    bool selected,
  ) {
    final t = l10n.t;
    return switch (model.state) {
      EngineLocalSttInstallState.downloading => _ProgressStatus(
        label: t(L10nKey.settingsDefaultModelsSttLocalStateDownloading, {
          'percent': '${model.progress?.percent ?? 0}',
        }),
        fraction: ((model.progress?.percent ?? 0).clamp(0, 100)) / 100.0,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      ),
      EngineLocalSttInstallState.verifying => _sttStatusLine(
        BistreStatusShape.ring,
        theme.accentBrass,
        t(L10nKey.settingsDefaultModelsSttLocalStateVerifying),
      ),
      EngineLocalSttInstallState.installed =>
        selected
            ? _sttStatusLine(
                BistreStatusShape.filledCheck,
                theme.statusOk,
                t(L10nKey.settingsDefaultModelsSttLocalActionActive),
                weight: FontWeight.w500,
              )
            : InkText.caption(
                t(L10nKey.settingsDefaultModelsSttLocalStateInstalled),
                color: theme.inkMuted,
              ),
      EngineLocalSttInstallState.error => _sttStatusLine(
        BistreStatusShape.cross,
        theme.statusErr,
        model.lastError != null && model.lastError!.isNotEmpty
            ? '${t(L10nKey.settingsDefaultModelsSttLocalStateError)}: ${model.lastError}'
            : t(L10nKey.settingsDefaultModelsSttLocalStateError),
        maxLines: 2,
      ),
      EngineLocalSttInstallState.notInstalled => InkText.caption(
        t(L10nKey.settingsDefaultModelsSttLocalStateNotInstalled),
        color: theme.inkMuted,
      ),
    };
  }

  List<Widget> _buildModelActions(
    BistreLocalizationController l10n,
    EngineLocalSttModel model,
    bool selected,
  ) {
    final t = l10n.t;
    final gw = widget.controller.gateway;
    return switch (model.state) {
      EngineLocalSttInstallState.downloading ||
      EngineLocalSttInstallState.verifying => <Widget>[
        _sttActionBtn(
          ValueKey('local_stt_cancel_${model.id}'),
          t(L10nKey.settingsDefaultModelsSttLocalActionCancel),
          () => gw.localSttCancelDownload(model.id),
          quiet: true,
        ),
      ],
      EngineLocalSttInstallState.installed => <Widget>[
        if (!selected)
          _sttActionBtn(
            ValueKey('local_stt_use_${model.id}'),
            t(L10nKey.settingsDefaultModelsSttLocalActionUse),
            () => gw.localSttSelectModel(model.id),
            primary: true,
            refreshSettings: true,
          ),
        _sttActionBtn(
          ValueKey('local_stt_remove_${model.id}'),
          t(L10nKey.settingsDefaultModelsSttLocalActionRemove),
          () => gw.localSttRemoveModel(model.id),
          quiet: true,
          destructive: true,
        ),
      ],
      EngineLocalSttInstallState.notInstalled ||
      EngineLocalSttInstallState.error => <Widget>[
        _sttActionBtn(
          ValueKey('local_stt_download_${model.id}'),
          t(L10nKey.settingsDefaultModelsSttLocalActionDownload),
          () => gw.localSttDownloadModel(model.id),
          primary: selected,
        ),
      ],
    };
  }

  Widget _buildModelRow(
    BuildContext context,
    EngineLocalSttStatus status,
    EngineLocalSttModel model,
  ) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final selected = status.selectedModelId == model.id;
    final sizeText = formatLocalSttBytes(
      model.installedBytes > 0 ? model.installedBytes : model.sizeBytes,
    );
    final actions = _buildModelActions(l10n, model, selected);

    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            InkText.compact(model.displayLabel, color: theme.inkPrimary),
            InkText.caption(
              _tierLabel(l10n, model.tier),
              color: theme.inkSecondary,
            ),
            InkText.caption(
              sizeText,
              color: theme.inkMuted,
              tabularFigures: true,
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s4),
        _buildModelStatus(theme, l10n, model, selected),
      ],
    );

    return Padding(
      key: ValueKey('local_stt_row_${model.id}'),
      padding: const EdgeInsetsDirectional.symmetric(
        vertical: BistreSpacing.s12,
      ),
      child: LabelControlLayout(
        gap: BistreSpacing.s12,
        label: label,
        control: Wrap(
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: actions,
        ),
      ),
    );
  }

  Widget _buildFooterRow(BuildContext context, EngineLocalSttStatus status) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final t = l10n.t;
    final loadedId = status.activeLoadedModelId;
    final loadedModel = loadedId == null
        ? null
        : status.models.where((m) => m.id == loadedId).firstOrNull;
    final loadedLabel = loadedModel?.displayLabel ?? loadedId;
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        InkText.caption(
          t(L10nKey.settingsDefaultModelsSttLocalDiskUsage, {
            'size': formatLocalSttBytes(status.totalDiskBytes),
          }),
          color: theme.inkMuted,
          tabularFigures: true,
        ),
        if (loadedLabel != null && loadedLabel.isNotEmpty) ...[
          const SizedBox(height: BistreSpacing.s4),
          InkText.caption(
            t(L10nKey.settingsDefaultModelsSttLocalLoadedStatus, {
              'model': loadedLabel,
            }),
            color: theme.inkSecondary,
          ),
        ],
        if (_actionError != null) ...[
          const SizedBox(height: BistreSpacing.s4),
          InkText.caption(
            _actionError!,
            color: theme.statusErr,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );

    return Padding(
      key: const ValueKey('local_stt_footer_row'),
      padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s12),
      child: loadedId == null
          ? summary
          : LabelControlLayout(
              gap: BistreSpacing.s12,
              label: summary,
              control: _sttActionBtn(
                const ValueKey('local_stt_unload_button'),
                t(L10nKey.settingsDefaultModelsSttLocalActionUnload),
                widget.controller.gateway.localSttUnload,
                quiet: true,
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isDesktop) return const SizedBox.shrink();
    final l10n = BistreLocalizations.of(context);
    final t = l10n.t;
    final status = _status;
    final models = status?.models ?? const <EngineLocalSttModel>[];

    return BistreSettingsSection(
      anchorKey: 'providers.local_stt',
      title: t(L10nKey.settingsDefaultModelsSttLocalHeading),
      subtitle: t(L10nKey.settingsDefaultModelsSttLocalHint),
      children: [
        if (status != null) ...[
          for (var i = 0; i < models.length; i++) ...[
            if (i > 0) const FolioDivider(),
            _buildModelRow(context, status, models[i]),
          ],
          if (models.isNotEmpty) const FolioDivider(),
          _buildFooterRow(context, status),
        ],
      ],
    );
  }
}

class _ProgressStatus extends StatelessWidget {
  const _ProgressStatus({
    required this.label,
    required this.fraction,
    this.reduceMotionOverride = false,
  });

  final String label;
  final double fraction;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        InkText.caption(label, color: theme.inkSecondary, tabularFigures: true),
        const SizedBox(height: BistreSpacing.s4),
        RepaintBoundary(
          child: FolioProgressBar(
            progress: fraction.clamp(0.0, 1.0),
            height: 3.0,
            reduceMotionOverride: reduceMotionOverride,
            semanticsLabel: label,
          ),
        ),
      ],
    );
  }
}
