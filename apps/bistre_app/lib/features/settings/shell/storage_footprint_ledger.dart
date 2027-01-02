import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shared/settings_ledger_widgets.dart';

/// Aggregated local storage byte footprint across SQLite, attachments, cache, and other files.
class StorageFootprintBreakdown {
  const StorageFootprintBreakdown({
    required this.databaseBytes,
    required this.attachmentsBytes,
    required this.cacheBytes,
    required this.otherBytes,
  });

  factory StorageFootprintBreakdown.compute(
    EngineStorageStats? stats,
    List<EngineStorageFileEntry> files,
  ) {
    var db = stats?.dbSizeBytes ?? 0;
    var attachments = 0;
    var cache = 0;
    var other = 0;
    for (final f in files) {
      if (f.sizeBytes <= 0) continue;
      switch (f.category) {
        case EngineStorageFileCategory.database:
          if (stats == null) db += f.sizeBytes;
        case EngineStorageFileCategory.attachments ||
            EngineStorageFileCategory.media:
          attachments += f.sizeBytes;
        case EngineStorageFileCategory.updates ||
            EngineStorageFileCategory.cache:
          cache += f.sizeBytes;
        case EngineStorageFileCategory.other:
          other += f.sizeBytes;
      }
    }
    return StorageFootprintBreakdown(
      databaseBytes: db,
      attachmentsBytes: attachments,
      cacheBytes: cache,
      otherBytes: other,
    );
  }

  final int databaseBytes;
  final int attachmentsBytes;
  final int cacheBytes;
  final int otherBytes;

  int get totalBytes =>
      databaseBytes + attachmentsBytes + cacheBytes + otherBytes;
}

/// Architectural storage proportion bar and hairline-ruled footprint breakdown table.
class StorageFootprintLedger extends StatelessWidget {
  const StorageFootprintLedger({
    super.key,
    required this.stats,
    required this.files,
  });

  final EngineStorageStats? stats;
  final List<EngineStorageFileEntry> files;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final breakdown = StorageFootprintBreakdown.compute(stats, files);
    final total = breakdown.totalBytes;

    final segments = <(String, L10nKey, int, Color)>[
      (
        'database',
        L10nKey.settingsStorageFootprintDatabase,
        breakdown.databaseBytes,
        theme.storageSegmentColor('database'),
      ),
      (
        'attachments',
        L10nKey.settingsStorageFootprintAttachments,
        breakdown.attachmentsBytes,
        theme.storageSegmentColor('attachments'),
      ),
      (
        'cache',
        L10nKey.settingsStorageFootprintCache,
        breakdown.cacheBytes,
        theme.storageSegmentColor('cache'),
      ),
      (
        'other',
        L10nKey.settingsStorageFootprintOther,
        breakdown.otherBytes,
        theme.storageSegmentColor('other'),
      ),
    ];

    final activeSegments = segments
        .where((s) => s.$3 > 0)
        .toList(growable: false);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return bistreColumn([
      // Sculpted carved instrument proportion gauge with beveled jewel segments.
      FolioCarvedWell(
        key: const Key('storage_footprint_bar'),
        radius: BistreRadius.full,
        fill: theme.reducedEffects
            ? theme.bgSurface
            : theme.recessedSurfaceOn(
                theme.bgElevated,
                lightDepth: 0.07,
                darkDepth: 0.30,
              ),
        borderColor: hairline,
        depth: 0.85,
        child: SizedBox(
          height: 9,
          width: double.infinity,
          child: Padding(
            padding: const EdgeInsetsDirectional.all(1.0),
            child: ClipRRect(
              borderRadius: BistreRadius.full,
              child: activeSegments.isEmpty || total <= 0
                  ? const SizedBox.shrink()
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < activeSegments.length; i++) ...[
                          if (i > 0)
                            SizedBox(
                              width: 1.5,
                              child: ColoredBox(color: theme.bgCanvas),
                            ),
                          Expanded(
                            flex: (activeSegments[i].$3 * 1000 ~/ total).clamp(
                              1,
                              1000,
                            ),
                            child: DecoratedBox(
                              key: ValueKey(
                                'storage_bar_seg_${activeSegments[i].$1}',
                              ),
                              decoration: theme.reducedEffects
                                  ? BoxDecoration(color: activeSegments[i].$4)
                                  : BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          Color.lerp(
                                            activeSegments[i].$4,
                                            const Color(0xFFFFFFFF),
                                            0.26,
                                          )!,
                                          activeSegments[i].$4,
                                          Color.lerp(
                                            activeSegments[i].$4,
                                            const Color(0xFF1D140C),
                                            0.24,
                                          )!,
                                        ],
                                        stops: const <double>[0.0, 0.45, 1.0],
                                      ),
                                    ),
                            ),
                          ),
                        ],
                      ],
                    ),
            ),
          ),
        ),
      ),
      const SizedBox(height: 8),
      // Hairline-ruled breakdown table with crisp category swatches.
      for (var i = 0; i < segments.length; i++)
        if (segments[i].$3 > 0 || i == 0) ...[
          if (i > 0) const FolioDivider(),
          Padding(
            key: ValueKey('storage_rubric_${segments[i].$1}'),
            padding: const EdgeInsetsDirectional.fromSTEB(0, 6, 0, 6),
            child: LayoutBuilder(
              builder: (context, box) {
                final swatch = DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.reducedEffects
                        ? theme.borderControl
                        : segments[i].$4,
                    borderRadius: BistreRadius.tiny,
                  ),
                  child: const SizedBox.square(dimension: 8),
                );
                final metrics = bistreWrap(
                  [
                    SettingsLtrMetricText(
                      l10n.fileSize(segments[i].$3),
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w500,
                    ),
                    if (total > 0)
                      SettingsLtrMetricText(
                        '${((segments[i].$3 * 100) / total).round()}%',
                        color: theme.inkMuted,
                      ),
                  ],
                  spacing: 8,
                  runSpacing: 2,
                  center: true,
                );
                final label = bistreRow([
                  swatch,
                  const SizedBox(width: 8),
                  InkText.caption(
                    l10n.t(segments[i].$2),
                    color: theme.inkSecondary,
                    singleLine: true,
                    overflow: TextOverflow.ellipsis,
                  ).exp,
                ], max: true);
                if (box.maxWidth / textScaleOf(context) < 180) {
                  return bistreColumn(
                    [label, metrics],
                    spacing: 2,
                    start: true,
                  );
                }
                return bistreRow([
                  label.exp,
                  const SizedBox(width: 8),
                  metrics,
                ], max: true);
              },
            ),
          ),
        ],
      if (total > breakdown.databaseBytes) ...[
        const FolioDivider(),
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(0, 6, 0, 2),
          child: LayoutBuilder(
            builder: (context, box) {
              final label = InkText.caption(
                l10n.t(L10nKey.settingsStorageFootprintTotal),
                color: theme.inkPrimary,
                fontWeight: FontWeight.w600,
                singleLine: true,
                overflow: TextOverflow.ellipsis,
              );
              final value = SettingsLtrMetricText(
                l10n.fileSize(total),
                key: const Key('storage_footprint_total'),
                color: theme.inkPrimary,
                fontWeight: FontWeight.w600,
              );
              if (box.maxWidth / textScaleOf(context) < 180) {
                return bistreColumn([label, value], spacing: 2, start: true);
              }
              return bistreRow([
                label.exp,
                const SizedBox(width: 8),
                value,
              ], max: true);
            },
          ),
        ),
      ],
    ]);
  }
}
