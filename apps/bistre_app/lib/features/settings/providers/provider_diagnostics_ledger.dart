import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart';
import 'provider_verify_helper.dart' show displayServerHost;

/// Health probe and connection diagnostics ledger for a provider.
///
/// Displays a directional 2.5 px semantic rubric rail, GPU-composited probe
/// activity indicators (`StreamingPulseDot` + `LiveHairlineActivityRule`),
/// LTR-pinned tabular latency/model metrics, and expandable flush hairline
/// diagnostic details with one-tap borderless copy confirmation.
class ProviderDiagnosticsLedger extends StatefulWidget {
  const ProviderDiagnosticsLedger({
    super.key,
    required this.controller,
    required this.provider,
    required this.modelCount,
    required this.resolvedEndpointUrl,
  });

  final FolioController controller;
  final EngineProvider provider;
  final int modelCount;
  final String resolvedEndpointUrl;

  @override
  State<ProviderDiagnosticsLedger> createState() =>
      _ProviderDiagnosticsLedgerState();
}

class _ProviderDiagnosticsLedgerState extends State<ProviderDiagnosticsLedger> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant ProviderDiagnosticsLedger oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.id != widget.provider.id) {
      _expanded = false;
    }
  }

  bool get _isHttps {
    final uri = Uri.tryParse(widget.provider.baseUrl.trim());
    return uri?.scheme.toLowerCase() == 'https';
  }

  Color _rubricColor(BistreThemeData theme, ProviderConnectionProbe? probe) {
    if (theme.reducedEffects) return theme.borderControl;
    if (probe?.probing == true) return theme.accentBrass;
    if (probe?.ok == true) return theme.statusOk;
    if (probe?.ok == false) return theme.statusErr;
    return widget.provider.isReady ? theme.statusOk : theme.statusWarn;
  }

  String _statusLabel(
    BistreLocalizationController l10n,
    ProviderConnectionProbe? probe,
  ) {
    if (probe?.probing == true)
      return l10n.t(L10nKey.settingsProviderDiagProbing);
    if (probe?.ok == true) return l10n.t(L10nKey.settingsProviderDiagHealthy);
    if (probe?.ok == false) return l10n.t(L10nKey.settingsProviderDiagFailed);
    return l10n.t(L10nKey.settingsProviderDiagIdle);
  }

  String _buildDiagnosticReport(
    BuildContext context,
    BistreLocalizationController l10n,
    ProviderConnectionProbe? probe,
  ) {
    final lines = <String>[
      'Provider: ${widget.provider.name} (${widget.provider.dialect})',
      'Endpoint: ${widget.resolvedEndpointUrl}',
      'Transport: ${_isHttps ? 'HTTPS (TLS)' : 'HTTP'}',
      'Status: ${_statusLabel(l10n, probe)}',
      if (probe?.latencyMs case final ms?) 'Latency: $ms ms',
      'Models: ${probe?.modelCount ?? widget.modelCount}',
      if (probe?.probedAtMs case final ts?)
        'Checked: ${formatSystemIsoTimestamp(context, l10n, ts)}',
      if (probe?.diagnosticKey case final k?) 'Diagnostic: $k',
      if (probe?.diagnosticDetail case final d? when d.isNotEmpty) 'Detail: $d',
    ];
    return lines.join('\n');
  }

  Widget _detailRow(
    BistreThemeData theme,
    String label,
    String value, {
    bool ltr = false,
    Color? valueColor,
  }) => BistreSpacing.xy(0, 6).pad(
    bistreRow([
      InkText.caption(label, color: theme.inkMuted, singleLine: true).exp,
      const SizedBox(width: 12),
      if (ltr)
        SettingsLtrMetricText(value, color: valueColor ?? theme.inkPrimary)
      else
        InkText.caption(
          value,
          color: valueColor ?? theme.inkPrimary,
          singleLine: true,
          overflow: TextOverflow.ellipsis,
        ),
    ], max: true),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final probe = ctrl.providerCatalogController.probeForProvider(
      widget.provider.id,
    );
    final probing = probe?.probing == true;
    final rubricColor = _rubricColor(theme, probe);
    final statusText = _statusLabel(l10n, probe);
    final host = displayServerHost(widget.provider.baseUrl);
    final models = probe?.modelCount ?? widget.modelCount;
    final transportLabel = l10n.t(
      _isHttps
          ? L10nKey.settingsProviderDiagTransportTls
          : L10nKey.settingsProviderDiagTransportHttp,
    );
    final checkedText = probe?.probedAtMs != null
        ? formatSystemIsoTimestamp(context, l10n, probe!.probedAtMs!)
        : null;

    return Semantics(
      container: true,
      label: l10n.t(L10nKey.settingsProviderDiagTitle),
      child: bistreColumn([
        KeyedSubtree(
          key: const Key('provider_diagnostics_ledger'),
          child: Padding(
            key: const Key('provider_diagnostics_rubric'),
            padding: const EdgeInsetsDirectional.fromSTEB(4, 8, 4, 8),
            child: bistreColumn([
              LabelControlLayout(
                minLabelWidth: 140,
                gap: 8,
                stackGap: 6,
                label: bistreWrap(
                  [
                    if (probing)
                      StreamingPulseDot(
                        key: const Key('provider_diagnostics_pulse'),
                        color: theme.accentBrass,
                        size: 7,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                      )
                    else
                      bistreDot(rubricColor, 6),
                    InkText.caption(
                      statusText,
                      color: rubricColor,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                    ),
                    InkText.caption(
                      transportLabel,
                      color: _isHttps ? theme.statusOk : theme.statusWarn,
                      singleLine: true,
                    ),
                    if (host.isNotEmpty)
                      SettingsLtrMetricText(host, color: theme.inkMuted),
                    if (probe?.latencyMs case final ms?)
                      SettingsLtrMetricText(
                        l10n.t(L10nKey.settingsProviderDiagLatency, {'ms': ms}),
                        key: const Key('provider_diagnostics_latency'),
                        color: theme.inkPrimary,
                        fontWeight: FontWeight.w500,
                      ),
                    SettingsLtrMetricText(
                      l10n.t(L10nKey.settingsProviderDiagModelsCount, {
                        'count': models,
                      }),
                      key: const Key('provider_diagnostics_models'),
                      color: theme.inkSecondary,
                    ),
                  ],
                  spacing: 8,
                  runSpacing: 4,
                  center: true,
                ),
                control: bistreWrap(
                  [
                    SettingsQuietActionButton(
                      key: const Key('provider_diagnostics_copy'),
                      label: l10n.t(L10nKey.settingsProviderDiagCopy),
                      confirmedLabel: l10n.t(L10nKey.chatActionCopied),
                      icon: BistreUiIcon.copy,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onPressed: () => ctrl.copyText(
                        _buildDiagnosticReport(context, l10n, probe),
                      ),
                    ),
                    AdaptiveTapTarget(
                      child: PressableArea(
                        key: const Key('provider_diagnostics_toggle'),
                        label: l10n.t(L10nKey.settingsProviderDiagTitle),
                        expanded: _expanded,
                        onPressed: () => setState(() => _expanded = !_expanded),
                        child: Padding(
                          padding: const EdgeInsetsDirectional.all(6),
                          child: VSyncDisclosureChevron(
                            open: _expanded,
                            vertical: true,
                            color: theme.inkMuted,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                          ),
                        ),
                      ),
                    ),
                  ],
                  spacing: 2,
                  runSpacing: 4,
                  center: true,
                ),
              ),
              if (probing) ...[
                const SizedBox(height: 6),
                FolioProgressBar(
                  key: const Key('provider_diagnostics_activity_rule'),
                  progress: -1,
                  height: 2.0,
                  borderless: true,
                  color: theme.accentBrass,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  semanticsLabel: statusText,
                ),
              ],
              DisclosureReveal(
                open: _expanded,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                childBuilder: (_) => Padding(
                  key: const Key('provider_diagnostics_details'),
                  padding: const EdgeInsetsDirectional.only(top: 8),
                  child: bistreColumn([
                    const FolioDivider(),
                    _detailRow(
                      theme,
                      l10n.t(L10nKey.providerFieldBaseUrl),
                      widget.resolvedEndpointUrl,
                      ltr: true,
                    ),
                    const FolioDivider(),
                    _detailRow(
                      theme,
                      l10n.t(L10nKey.settingsProviderApiFormat),
                      widget.provider.dialect,
                      ltr: true,
                    ),
                    if (checkedText != null) ...[
                      const FolioDivider(),
                      _detailRow(
                        theme,
                        l10n.t(L10nKey.settingsProviderDiagCheckedAt),
                        checkedText,
                        ltr: true,
                      ),
                    ],
                    if (probe?.ok == false && probe?.diagnosticKey != null) ...[
                      const FolioDivider(),
                      _detailRow(
                        theme,
                        l10n.t(L10nKey.settingsOtaTechnicalDetails),
                        probe!.diagnosticKey!,
                        ltr: true,
                        valueColor: theme.statusErr,
                      ),
                    ],
                  ]),
                ),
              ),
            ]),
          ),
        ),
        const FolioDivider(),
      ]),
    );
  }
}
