import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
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
      ),
      EngineLocalSttInstallState.verifying => InkText.caption(
        t(L10nKey.settingsDefaultModelsSttLocalStateVerifying),
        color: theme.accentWax,
      ),
      EngineLocalSttInstallState.installed => InkText.caption(
        selected
            ? t(L10nKey.settingsDefaultModelsSttLocalActionActive)
            : t(L10nKey.settingsDefaultModelsSttLocalStateInstalled),
        color: selected ? theme.accentWax : theme.inkMuted,
      ),
      EngineLocalSttInstallState.error => InkText.caption(
        model.lastError != null && model.lastError!.isNotEmpty
            ? '${t(L10nKey.settingsDefaultModelsSttLocalStateError)}: ${model.lastError}'
            : t(L10nKey.settingsDefaultModelsSttLocalStateError),
        color: theme.statusErr,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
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
        EngravedButton(
          key: ValueKey('local_stt_cancel_${model.id}'),
          label: t(L10nKey.settingsDefaultModelsSttLocalActionCancel),
          compact: true,
          quiet: true,
          onPressed: _busy
              ? null
              : () => unawaited(
                  _runAction(() => gw.localSttCancelDownload(model.id)),
                ),
        ),
      ],
      EngineLocalSttInstallState.installed => <Widget>[
        if (!selected)
          EngravedButton(
            key: ValueKey('local_stt_use_${model.id}'),
            label: t(L10nKey.settingsDefaultModelsSttLocalActionUse),
            compact: true,
            primary: true,
            onPressed: _busy
                ? null
                : () => unawaited(
                    _runAction(
                      () => gw.localSttSelectModel(model.id),
                      refreshSettings: true,
                    ),
                  ),
          ),
        EngravedButton(
          key: ValueKey('local_stt_remove_${model.id}'),
          label: t(L10nKey.settingsDefaultModelsSttLocalActionRemove),
          compact: true,
          quiet: true,
          destructive: true,
          onPressed: _busy
              ? null
              : () => unawaited(
                  _runAction(() => gw.localSttRemoveModel(model.id)),
                ),
        ),
      ],
      EngineLocalSttInstallState.notInstalled ||
      EngineLocalSttInstallState.error => <Widget>[
        EngravedButton(
          key: ValueKey('local_stt_download_${model.id}'),
          label: t(L10nKey.settingsDefaultModelsSttLocalActionDownload),
          compact: true,
          primary: selected,
          onPressed: _busy
              ? null
              : () => unawaited(
                  _runAction(() => gw.localSttDownloadModel(model.id)),
                ),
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

    return Padding(
      key: ValueKey('local_stt_row_${model.id}'),
      padding: const EdgeInsetsDirectional.symmetric(
        vertical: BistreSpacing.s12,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Flexible(
                      child: InkText.compact(
                        model.displayLabel,
                        color: theme.inkPrimary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: BistreSpacing.s8),
                    InkText.caption(
                      _tierLabel(l10n, model.tier),
                      color: theme.inkSecondary,
                    ),
                    const SizedBox(width: BistreSpacing.s8),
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
            ),
          ),
          const SizedBox(width: BistreSpacing.s12),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < actions.length; i++) ...[
                if (i > 0) const SizedBox(width: BistreSpacing.s8),
                actions[i],
              ],
            ],
          ),
        ],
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

    return Padding(
      key: const ValueKey('local_stt_footer_row'),
      padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s12),
      child: Row(
        children: [
          Expanded(
            child: Column(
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
            ),
          ),
          if (loadedId != null) ...[
            const SizedBox(width: BistreSpacing.s12),
            EngravedButton(
              key: const ValueKey('local_stt_unload_button'),
              label: t(L10nKey.settingsDefaultModelsSttLocalActionUnload),
              compact: true,
              quiet: true,
              onPressed: _busy
                  ? null
                  : () => unawaited(
                      _runAction(widget.controller.gateway.localSttUnload),
                    ),
            ),
          ],
        ],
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
  const _ProgressStatus({required this.label, required this.fraction});

  final String label;
  final double fraction;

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
          child: Container(
            height: 3,
            width: double.infinity,
            clipBehavior: Clip.hardEdge,
            decoration: BoxDecoration(
              color: theme.borderHairline,
              borderRadius: BorderRadiusDirectional.circular(2),
            ),
            alignment: AlignmentDirectional.centerStart,
            child: FractionallySizedBox(
              widthFactor: fraction.clamp(0.0, 1.0),
              heightFactor: 1.0,
              child: ColoredBox(color: theme.accentWax),
            ),
          ),
        ),
      ],
    );
  }
}
