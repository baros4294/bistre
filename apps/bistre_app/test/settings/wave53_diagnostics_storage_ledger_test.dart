import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/providers/provider_diagnostics_ledger.dart';
import 'package:bistre_app/features/settings/shared/settings_layout_surface.dart';
import 'package:bistre_app/features/settings/shared/settings_ledger_widgets.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/storage_file_manager_row.dart';
import 'package:bistre_app/features/settings/shell/storage_footprint_ledger.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

const List<EngineStorageFileEntry> _kSampleFiles = <EngineStorageFileEntry>[
  EngineStorageFileEntry(
    relPath: 'attachments/spec-sheet.pdf',
    category: EngineStorageFileCategory.attachments,
    sizeBytes: 184320,
    modifiedMs: 1735296000000,
    deletable: true,
  ),
  EngineStorageFileEntry(
    relPath: 'cache/model-index.json',
    category: EngineStorageFileCategory.cache,
    sizeBytes: 65536,
    modifiedMs: 1735299600000,
    deletable: true,
  ),
  EngineStorageFileEntry(
    relPath: 'notes/export-manifest.txt',
    category: EngineStorageFileCategory.other,
    sizeBytes: 12288,
    modifiedMs: 1735303200000,
    deletable: true,
  ),
];

void main() {
  testWidgets(
    'Wave 53: ProviderDiagnosticsLedger renders rubric rail, live probing, and expandable details',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        await openSettingsTab(tester, ctrl, SettingsTab.providers);

        final p = ctrl.providers.first;
        await tester.tap(find.text(p.name).first);
        await tester.pumpAndSettle();
        expect(find.byType(ProviderDiagnosticsLedger), findsOneWidget);
        final rubric = find.byKey(const Key('provider_diagnostics_rubric'));
        expect(rubric, findsOneWidget);
        expect(tester.getSize(rubric).width, greaterThan(100));

        // Simulate active probing state -> StreamingPulseDot + LiveHairlineActivityRule.
        ctrl.catalog.providerProbes[p.id] = const ProviderConnectionProbe(
          probing: true,
        );
        ctrl.notify(StoreMask.providerSettings);
        await tester.pump();
        expect(
          find.byKey(const Key('provider_diagnostics_pulse')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('provider_diagnostics_activity_rule')),
          findsOneWidget,
        );

        // Settle into healthy probe -> latency + models + expandable flush details + copy confirmation.
        ctrl.catalog.providerProbes[p.id] = const ProviderConnectionProbe(
          ok: true,
          latencyMs: 42,
          modelCount: 8,
          probedAtMs: 1735296000000,
        );
        ctrl.notify(StoreMask.providerSettings);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('provider_diagnostics_latency')),
          findsOneWidget,
        );
        expect(find.textContaining('42'), findsWidgets);

        await tester.tap(find.byKey(const Key('provider_diagnostics_toggle')));
        await tester.pumpAndSettle();
        expect(find.byType(DisclosureReveal), findsWidgets);
        expect(find.byType(VSyncDisclosureChevron), findsWidgets);

        await tester.tap(find.byKey(const Key('provider_diagnostics_copy')));
        await tester.pump();
        expect(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          ),
          findsWidgets,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 53: StorageFootprintLedger, Data/Backup ledger, File Manager, and DiagnosticLogCard',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        ctrl.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
        await tester.pumpAndSettle();
        ctrl.catalog.storageFiles = _kSampleFiles;
        ctrl.notify(StoreMask.catalog);
        await tester.pumpAndSettle();

        expect(find.byType(StorageFootprintLedger), findsOneWidget);
        expect(find.byKey(const Key('storage_footprint_bar')), findsOneWidget);
        expect(
          find.byKey(const Key('storage_bar_seg_database')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('storage_bar_seg_attachments')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('storage_bar_seg_cache')), findsOneWidget);
        expect(
          find.byKey(const Key('storage_footprint_total')),
          findsOneWidget,
        );

        // Editorial Data/Backup ledger rows and ISO snapshot timestamp.
        final chatsRubric = find.byKey(const Key('data_ledger_chats_rubric'));
        expect(chatsRubric, findsOneWidget);
        expect(tester.getSize(chatsRubric).width, greaterThan(100));
        expect(
          find.byKey(const Key('data_ledger_snapshot_ts')),
          findsOneWidget,
        );

        // File Manager displays LTR paths and ISO timestamps.
        expect(find.byType(StorageFileManagerRow), findsOneWidget);
        expect(find.text('attachments/spec-sheet.pdf'), findsOneWidget);

        // DiagnosticLogCard uses flush hairline rubric (zero SettingsEditorialPanel box).
        final logCard = find.byType(DiagnosticLogCard);
        expect(logCard, findsOneWidget);
        expect(
          find.descendant(
            of: logCard,
            matching: find.byType(SettingsEditorialPanel),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 53: RTL Arabic, 320 dp phone, 200% text scale, and High Contrast reduced motion snap',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(960, 2100);
        tester.view.devicePixelRatio = 3.0; // 320 dp wide phone
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );

        final ctrl = s.controller;
        ctrl.catalog.storageFiles = _kSampleFiles;
        await ctrl.applySettingMutation(
          const EngineSettingMutation.textValue('theme', 'night'),
          quiet: true,
        );
        await ctrl.applySettingMutation(
          const EngineSettingMutation.boolValue('high_contrast', true),
          quiet: true,
        );
        s.l10n.setLocale('ar');
        ctrl.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
        await tester.pump();
        await tester.pump();

        expect(find.byType(StorageFootprintLedger), findsOneWidget);
        expect(find.byType(StorageExportImportSection), findsOneWidget);
        expect(find.byType(SettingsLtrMetricText), findsWidgets);
        expect(tester.takeException(), isNull);
      }, layout: ShellLayout.phone);
    },
  );

  testWidgets(
    'Wave 53: formatSystemIsoTimestamp respects 24-hour and 12-hour MediaQuery clock preferences',
    (tester) async {
      final l10n = BistreLocalizationController();
      l10n.setLocale('en');
      addTearDown(l10n.dispose);
      final sampleMs = DateTime(2026, 5, 14, 15, 30).millisecondsSinceEpoch;
      late String t24;
      late String t12;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (ctx) {
              l10n.setClockFormat('24h');
              t24 = formatSystemIsoTimestamp(ctx, l10n, sampleMs);
              l10n.setClockFormat('12h');
              t12 = formatSystemIsoTimestamp(ctx, l10n, sampleMs);
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(t24, contains('2026-05-14'));
      expect(t24, contains('15:30'));
      expect(t12, contains('2026-05-14'));
      expect(t12, contains('3:30'));
      expect(t24.contains('\u2014'), isFalse);
      expect(t12.contains('\u2014'), isFalse);
    },
  );

  test(
    'StorageFootprintBreakdown.compute classifies all storage categories',
    () {
      const files = <EngineStorageFileEntry>[
        EngineStorageFileEntry(
          relPath: 'bistre.sqlite',
          category: EngineStorageFileCategory.database,
          sizeBytes: 1000,
          modifiedMs: 1,
          deletable: false,
        ),
        EngineStorageFileEntry(
          relPath: 'attachments/doc.pdf',
          category: EngineStorageFileCategory.attachments,
          sizeBytes: 200,
          modifiedMs: 1,
          deletable: true,
        ),
        EngineStorageFileEntry(
          relPath: 'media/img.png',
          category: EngineStorageFileCategory.media,
          sizeBytes: 300,
          modifiedMs: 1,
          deletable: true,
        ),
        EngineStorageFileEntry(
          relPath: 'updates/bistre.pkg',
          category: EngineStorageFileCategory.updates,
          sizeBytes: 400,
          modifiedMs: 1,
          deletable: true,
        ),
        EngineStorageFileEntry(
          relPath: 'cache/index.json',
          category: EngineStorageFileCategory.cache,
          sizeBytes: 500,
          modifiedMs: 1,
          deletable: true,
        ),
        EngineStorageFileEntry(
          relPath: 'notes/readme.txt',
          category: EngineStorageFileCategory.other,
          sizeBytes: 600,
          modifiedMs: 1,
          deletable: true,
        ),
      ];

      final withoutStats = StorageFootprintBreakdown.compute(null, files);
      expect(
        (
          withoutStats.databaseBytes,
          withoutStats.attachmentsBytes,
          withoutStats.cacheBytes,
          withoutStats.otherBytes,
          withoutStats.totalBytes,
        ),
        (1000, 500, 900, 600, 3000),
      );

      const stats = EngineStorageStats(
        dataDir: '/tmp/bistre',
        dbSizeBytes: 4096,
        coreVersion: '3.0.0',
        schemaVersion: 1,
        walModeActive: true,
        threadCount: 1,
        nodeCount: 2,
        activeRuns: 0,
      );
      final withStats = StorageFootprintBreakdown.compute(stats, files);
      expect(
        (
          withStats.databaseBytes,
          withStats.attachmentsBytes,
          withStats.cacheBytes,
          withStats.otherBytes,
        ),
        (4096, 500, 900, 600),
      );
    },
  );

  test('StorageFileManagerRow.categoryRubric maps all storage categories', () {
    const theme = BistreThemeData.warmSepia;
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.database,
      ),
      theme.accentWax,
    );
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.attachments,
      ),
      theme.accentBrass,
    );
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.media,
      ),
      theme.accentBrass,
    );
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.updates,
      ),
      theme.statusWarn,
    );
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.cache,
      ),
      theme.statusWarn,
    );
    expect(
      StorageFileManagerRow.categoryRubric(
        theme,
        EngineStorageFileCategory.other,
      ),
      theme.borderHairline,
    );
  });

  test('StorageFootprintLedger assigns distinct high-contrast segment colors across built-in themes', () {
    final themes = <BistreThemeData>[
      for (final preset in BistreThemePreset.presets) preset.theme,
    ];
    const kinds = <String>['database', 'attachments', 'cache', 'other'];
    for (final theme in themes) {
      final colors = [for (final k in kinds) theme.storageSegmentColor(k)];
      expect(colors.toSet().length, kinds.length);
      for (final color in colors) {
        expect(
          BistreContrast.contrastRatio(
            color.toARGB32(),
            theme.bgSurface.toARGB32(),
          ),
          greaterThanOrEqualTo(3.0),
        );
      }
      // Adjacent segments must have distinct hues/RGB separation.
      for (var i = 0; i < colors.length; i++) {
        for (var j = i + 1; j < colors.length; j++) {
          final a = colors[i].toARGB32();
          final b = colors[j].toARGB32();
          final dr = ((a >> 16) & 0xFF) - ((b >> 16) & 0xFF);
          final dg = ((a >> 8) & 0xFF) - ((b >> 8) & 0xFF);
          final db = (a & 0xFF) - (b & 0xFF);
          expect(dr * dr + dg * dg + db * db, greaterThanOrEqualTo(4000));
        }
      }
    }
  });
}
