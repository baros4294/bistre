import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart';

/// Quiet archival specimen card for About, Version, Runtime, Local Vault,
/// Corpus/Storage metrics, and Local-Only Telemetry status.
class AboutSpecimenCard extends StatelessWidget {
  const AboutSpecimenCard({super.key, required this.controller});

  final FolioController controller;

  String _buildSpecimenSummary(BistreLocalizationController l10n) {
    final health = controller.health;
    final stats = controller.storageStats;
    final version = health?.coreVersion ?? stats?.coreVersion ?? 'unknown';
    final channel = controller.settings.otaChannel;
    final schema = stats?.schemaVersion ?? health?.schemaVersion ?? 0;
    final wal = stats?.walModeActive ?? health?.walModeActive ?? false;
    final daemon = controller.powerStatus.daemonConnected;
    final vault = health?.vaultState ?? 'unlocked';
    final threads = health?.threadCount ?? stats?.threadCount ?? 0;
    final nodes = health?.nodeCount ?? stats?.nodeCount ?? 0;
    final dbSize = stats == null ? '0 B' : l10n.fileSize(stats.dbSizeBytes);
    final telemetry = l10n.t(L10nKey.settingsAboutTelemetryLocalOnly);
    return <String>[
      'Bistre v$version ($channel)',
      'Schema: v$schema (WAL ${wal ? 'on' : 'off'})',
      'Runtime: ${Platform.operatingSystem} (daemon ${daemon ? 'on' : 'off'})',
      'Vault: $vault',
      'Corpus: $threads threads, $nodes messages ($dbSize)',
      'Telemetry: $telemetry',
    ].join('\n');
  }

  Widget _specimenRow(
    BuildContext context,
    BistreThemeData theme, {
    required String label,
    required String value,
    required bool ltrValue,
    Key? valueKey,
  }) => BistreSpacing.xy(BistreSpacing.s16, 10).pad(
    LayoutBuilder(
      builder: (ctx, box) {
        final labelWidget = InkText.caption(label, color: theme.inkMuted);
        final valueWidget = ltrValue
            ? SettingsLtrMetricText(
                value,
                key: valueKey,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w500,
              )
            : InkText.caption(
                value,
                key: valueKey,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w500,
              );
        final stack = box.maxWidth / textScaleOf(ctx) < 220;
        if (stack) {
          return bistreColumn(
            [labelWidget, valueWidget],
            spacing: 3,
            start: true,
          );
        }
        return bistreRow([
          labelWidget.exp,
          const SizedBox(width: 12),
          Flexible(child: valueWidget),
        ], max: true);
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final health = controller.health;
    final stats = controller.storageStats;
    final version = health?.coreVersion ?? stats?.coreVersion ?? '0.0.0';
    final channel = controller.settings.otaChannel;
    final schema = stats?.schemaVersion ?? health?.schemaVersion ?? 0;
    final wal = stats?.walModeActive ?? health?.walModeActive ?? false;
    final daemon = controller.powerStatus.daemonConnected;
    final vault = health?.vaultState ?? 'unlocked';
    final threads = health?.threadCount ?? stats?.threadCount ?? 0;
    final nodes = health?.nodeCount ?? stats?.nodeCount ?? 0;
    final corpusMetrics = l10n.t(L10nKey.settingsEngineMetrics, {
      'threads': threads,
      'nodes': nodes,
    });
    final corpusValue = stats == null
        ? corpusMetrics
        : '$corpusMetrics · ${l10n.fileSize(stats.dbSizeBytes)}';
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    final rows = <(String, String, bool, Key?)>[
      (
        l10n.t(L10nKey.settingsAboutVersion),
        'v$version ($channel)',
        true,
        const Key('about_specimen_version'),
      ),
      (
        l10n.t(L10nKey.settingsAboutSchema),
        'v$schema · WAL ${wal ? 'on' : 'off'}',
        true,
        const Key('about_specimen_schema'),
      ),
      (
        l10n.t(L10nKey.settingsAboutRuntime),
        '${Platform.operatingSystem} · daemon ${daemon ? 'on' : 'off'}',
        true,
        const Key('about_specimen_runtime'),
      ),
      (
        l10n.t(L10nKey.settingsAboutVault),
        vault,
        true,
        const Key('about_specimen_vault'),
      ),
      (
        l10n.t(L10nKey.settingsAboutCorpus),
        corpusValue,
        false,
        const Key('about_specimen_corpus'),
      ),
      (
        l10n.t(L10nKey.settingsAboutTelemetry),
        l10n.t(L10nKey.settingsAboutTelemetryLocalOnly),
        false,
        const Key('about_specimen_telemetry'),
      ),
    ];

    return Semantics(
      container: true,
      label: l10n.t(L10nKey.settingsAboutHeading),
      child: DecoratedBox(
        key: const Key('about_specimen_card'),
        decoration: bistreBox(
          color: theme.bgElevated,
          radius: BistreRadius.card,
          borderColor: border,
        ),
        child: bistreColumn([
          BistreSpacing.xy(BistreSpacing.s16, 10).pad(
            LayoutBuilder(
              builder: (ctx, box) {
                final heading = InkText(
                  l10n.t(L10nKey.settingsAboutHeading),
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkMuted,
                  isHeader: true,
                );
                final copyBtn = SettingsQuietActionButton(
                  key: const Key('about_specimen_copy_btn'),
                  label: l10n.t(L10nKey.settingsAboutCopyInfo),
                  confirmedLabel: l10n.t(L10nKey.chatActionCopied),
                  icon: BistreUiIcon.copy,
                  reduceMotionOverride: controller.reduceMotionOverride,
                  onPressed: () =>
                      controller.copyText(_buildSpecimenSummary(l10n)),
                );
                if (box.maxWidth / textScaleOf(ctx) < 220) {
                  return bistreColumn(
                    [heading, copyBtn],
                    spacing: 4,
                    start: true,
                  );
                }
                return bistreRow([
                  heading.exp,
                  const SizedBox(width: 8),
                  copyBtn,
                ], max: true);
              },
            ),
          ),
          for (final row in rows) ...[
            const FolioDivider(),
            _specimenRow(
              context,
              theme,
              label: row.$1,
              value: row.$2,
              ltrValue: row.$3,
              valueKey: row.$4,
            ),
          ],
        ]),
      ),
    );
  }
}
