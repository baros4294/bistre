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

@immutable
class _AboutSpecimenData {
  const _AboutSpecimenData({
    required this.version,
    required this.channel,
    required this.schema,
    required this.wal,
    required this.daemon,
    required this.vault,
    required this.threads,
    required this.nodes,
    required this.dbSizeBytes,
  });

  factory _AboutSpecimenData.from(FolioController controller) {
    final health = controller.health;
    final stats = controller.storageStats;
    return _AboutSpecimenData(
      version: health?.coreVersion ?? stats?.coreVersion ?? '0.0.0',
      channel: controller.settings.otaChannel,
      schema: stats?.schemaVersion ?? health?.schemaVersion ?? 0,
      wal: stats?.walModeActive ?? health?.walModeActive ?? false,
      daemon: controller.powerStatus.daemonConnected,
      vault: health?.vaultState ?? 'unlocked',
      threads: health?.threadCount ?? stats?.threadCount ?? 0,
      nodes: health?.nodeCount ?? stats?.nodeCount ?? 0,
      dbSizeBytes: stats?.dbSizeBytes,
    );
  }

  final String version;
  final String channel;
  final int schema;
  final bool wal;
  final bool daemon;
  final String vault;
  final int threads;
  final int nodes;
  final int? dbSizeBytes;

  String toClipboardSummary(BistreLocalizationController l10n) {
    final dbSize = dbSizeBytes == null ? '0 B' : l10n.fileSize(dbSizeBytes!);
    final telemetry = l10n.t(L10nKey.settingsAboutTelemetryLocalOnly);
    final on = l10n.t(L10nKey.settingsAboutStateOn);
    final off = l10n.t(L10nKey.settingsAboutStateOff);
    return <String>[
      'Bistre v$version ($channel)',
      'Schema: v$schema (WAL ${wal ? on : off})',
      'Runtime: ${Platform.operatingSystem} (daemon ${daemon ? on : off})',
      'Vault: $vault',
      'Corpus: $threads threads, $nodes messages ($dbSize)',
      'Telemetry: $telemetry',
    ].join('\n');
  }
}

/// Displays app version, SQLite schema, runtime, local vault, local corpus
/// storage size, and local-only telemetry status.
class AboutSpecimenCard extends StatelessWidget {
  const AboutSpecimenCard({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final data = _AboutSpecimenData.from(controller);
    final corpusMetrics = l10n.t(L10nKey.settingsEngineMetrics, {
      'threads': data.threads,
      'nodes': data.nodes,
    });
    final corpusValue = data.dbSizeBytes == null
        ? corpusMetrics
        : '$corpusMetrics (${l10n.fileSize(data.dbSizeBytes!)})';
    final stateOn = l10n.t(L10nKey.settingsAboutStateOn);
    final stateOff = l10n.t(L10nKey.settingsAboutStateOff);
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    final rows = <(String, String, bool, Key)>[
      (
        l10n.t(L10nKey.settingsAboutVersion),
        'v${data.version} (${data.channel})',
        true,
        const Key('about_specimen_version'),
      ),
      (
        l10n.t(L10nKey.settingsAboutSchema),
        'v${data.schema} (WAL ${data.wal ? stateOn : stateOff})',
        true,
        const Key('about_specimen_schema'),
      ),
      (
        l10n.t(L10nKey.settingsAboutRuntime),
        '${Platform.operatingSystem} (daemon ${data.daemon ? stateOn : stateOff})',
        true,
        const Key('about_specimen_runtime'),
      ),
      (
        l10n.t(L10nKey.settingsAboutVault),
        data.vault,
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
                      controller.copyText(data.toClipboardSummary(l10n)),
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
            _AboutSpecimenRow(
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

class _AboutSpecimenRow extends StatelessWidget {
  const _AboutSpecimenRow({
    required this.label,
    required this.value,
    required this.ltrValue,
    required this.valueKey,
  });

  final String label;
  final String value;
  final bool ltrValue;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreSpacing.xy(BistreSpacing.s16, 10).pad(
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
          if (box.maxWidth / textScaleOf(ctx) < 220) {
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
  }
}
