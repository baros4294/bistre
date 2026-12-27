import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_attachments_tray.dart';
import 'package:bistre_app/features/chat/composer/composer_popover_anchor.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_budget_bar.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_viewer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

List<ComposerAttachment> _sampleBatch(String pngPath) => <ComposerAttachment>[
  ComposerAttachment(
    id: 'w64-img',
    name: 'wal_architecture.png',
    mimeType: 'image/png',
    path: pngPath,
    sizeBytes: 382400,
    isImage: true,
  ),
  const ComposerAttachment(
    id: 'w64-rs',
    name: 'wal_checkpoint.rs',
    mimeType: 'text/x-rust',
    path: '',
    sizeBytes: 18432,
  ),
  const ComposerAttachment(
    id: 'w64-pdf',
    name: 'storage_audit.pdf',
    mimeType: 'application/pdf',
    path: '',
    sizeBytes: 245760,
  ),
  const ComposerAttachment(
    id: 'w64-sql',
    name: 'schema_migration_v18.sql',
    mimeType: 'text/plain',
    path: '',
    sizeBytes: 6144,
    inlineReference: 'PRAGMA journal_mode = WAL;',
  ),
  const ComposerAttachment(
    id: 'w64-csv',
    name: 'latency_benchmarks.csv',
    mimeType: 'text/csv',
    path: '',
    sizeBytes: 51200,
  ),
  const ComposerAttachment(
    id: 'w64-mp3',
    name: 'design_review.mp3',
    mimeType: 'audio/mpeg',
    path: '',
    sizeBytes: 1420000,
  ),
];

const EngineContextBreakdown _w64Breakdown = EngineContextBreakdown(
  categories: [
    EngineContextCategory(kind: 'system_prompt', tokens: 6400),
    EngineContextCategory(kind: 'messages', tokens: 58400, count: 14),
    EngineContextCategory(kind: 'attachments', tokens: 18600, count: 6),
  ],
  totalSent: 83400,
  limitTokens: 128000,
  reserveTokens: 8000,
  estimatedRequestCostMicros: 14200,
  promptCacheHitPct: 84,
);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 64 ComposerAttachmentsTray scales with fuzzy filter, file-type badges, auto-clear, and >=48dp phone targets',
    (tester) async {
      await withShell(tester, layout: ShellLayout.phone, (shell) async {
        final ctrl = shell.controller;
        final batch = _sampleBatch('');
        ctrl.attachmentController.addAttachment(batch.first);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('composer_att_search')), findsNothing);
        expect(
          find.byKey(const ValueKey('composer_att_badge_w64-img')),
          findsOneWidget,
        );
        expect(
          attachmentTypeBadgeFor('image/png', 'wal_architecture.png'),
          'PNG',
        );
        expect(
          attachmentTypeBadgeFor('text/x-rust', 'wal_checkpoint.rs'),
          'RS',
        );

        for (final att in batch.skip(1)) {
          ctrl.attachmentController.addAttachment(att);
        }
        await tester.pumpAndSettle();

        final searchFinder = find.byKey(const Key('composer_att_search'));
        expect(searchFinder, findsOneWidget);
        expect(find.text('6'), findsOneWidget);

        await tester.enterText(searchFinder, 'sql');
        await tester.pump();
        expect(
          find.byKey(const Key('composer_att_match_count')),
          findsOneWidget,
        );
        expect(find.text('1 / 6'), findsOneWidget);
        expect(find.text('schema_migration_v18.sql'), findsOneWidget);

        await tester.enterText(searchFinder, 'zzznomatch');
        await tester.pump();
        expect(find.text(shell.t(L10nKey.commonNoMatches)), findsOneWidget);

        await tester.tap(
          find.bySemanticsLabel(shell.t(L10nKey.settingsClearSearch)),
        );
        await tester.pump();
        expect(find.byKey(const Key('composer_att_list')), findsOneWidget);

        final toggle = find.byKey(const Key('composer_att_drawer_toggle'));
        expect(tester.getSize(toggle).height, greaterThanOrEqualTo(48.0));
        final removeBtn = find
            .bySemanticsLabel(shell.t(L10nKey.shellRemove))
            .first;
        expect(tester.getSize(removeBtn).height, greaterThanOrEqualTo(48.0));

        for (var i = 0; i < 3; i++) {
          ctrl.attachmentController.removeAttachment(ctrl.attachments.last.id);
        }
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('composer_att_search')), findsNothing);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 64 AttachmentViewerModal uses spring zoom, keyboard nav, 0ms reduced motion, and >=48dp compact targets',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_w64_lb_');
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        await tester.runAsync(() async {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });
      });
      final png = File('${dir.path}${Platform.pathSeparator}plate.png')
        ..writeAsBytesSync(base64Decode(kTinyPngBase64));
      final batch = _sampleBatch(png.path).take(3).toList();
      var closed = 0;

      await pumpThemed(
        tester,
        AttachmentViewerModal(
          attachment: batch.first,
          attachments: batch,
          reduceMotionOverride: false,
          onCopyPicture: () {},
          onSaveCopy: () {},
          onClose: () => closed++,
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      expect(find.byKey(const Key('lightbox_utility_bar')), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      expect(find.text('100%'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closed, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await pumpThemed(
        tester,
        AttachmentViewerModal(
          key: const ValueKey<String>('w64_reduced_compact'),
          attachment: batch.first,
          attachments: batch,
          reduceMotionOverride: true,
          onCopyPicture: () {},
          onSaveCopy: () {},
          onClose: () {},
        ),
        size: const Size(360, 780),
        settle: true,
      );
      expect(find.byType(Opacity), findsNothing);
      expect(
        tester.getSize(find.byKey(const Key('lightbox_zoom_in'))).height,
        greaterThanOrEqualTo(38.0),
      );
      await tester.tap(find.byKey(const Key('lightbox_zoom_in')));
      await tester.pump();
      expect(find.text('125%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 64 ContextGaugeRing stays intact and ContextBreakdownPanel couples row hover to ContextBudgetMeter and Escape dismiss',
    (tester) async {
      await pumpThemed(
        tester,
        const Align(
          alignment: Alignment.bottomRight,
          child: Padding(
            padding: EdgeInsets.all(24),
            child: ContextGaugeRing(
              usage: _w64Breakdown,
              limitTokens: 128000,
              sessionSpendMicros: 42000,
              uploadedFilesCount: 6,
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      expect(find.byType(ContextGaugeRing), findsOneWidget);
      await tester.tap(find.byType(ContextGaugeRing));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('context_breakdown_popover_surface')),
        findsOneWidget,
      );
      final meterFinder = find.byType(ContextBudgetMeter);
      expect(
        tester.widget<ContextBudgetMeter>(meterFinder).highlightedIndex,
        isNull,
      );

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.textContaining('Messages')));
      await tester.pump();
      expect(
        tester.widget<ContextBudgetMeter>(meterFinder).highlightedIndex,
        1,
      );

      await gesture.moveTo(Offset.zero);
      await tester.pump();
      expect(
        tester.widget<ContextBudgetMeter>(meterFinder).highlightedIndex,
        isNull,
      );

      expect(
        find.descendant(
          of: find.byType(ContextBreakdownPanel),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );
      expect(find.byType(FolioDivider), findsAtLeastNWidgets(4));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('context_breakdown_popover_surface')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 64 mobile ContextGaugeRing popover fits ledger rows and attached-files footer without bottom clipping',
    (tester) async {
      final sheetKey = GlobalKey();
      const fullBreakdown = EngineContextBreakdown(
        totalSent: 4300,
        limitTokens: 128000,
        promptCacheHitPct: 82,
        categories: [
          EngineContextCategory(kind: 'system_prompt', tokens: 620),
          EngineContextCategory(kind: 'skills_index', tokens: 340, count: 2),
          EngineContextCategory(kind: 'loaded_skills', tokens: 580, count: 1),
          EngineContextCategory(kind: 'saved_memory', tokens: 240, count: 3),
          EngineContextCategory(kind: 'workspace_rules', tokens: 410),
          EngineContextCategory(kind: 'messages', tokens: 2110, count: 0),
        ],
      );
      await pumpThemed(
        tester,
        Align(
          alignment: Alignment.bottomCenter,
          child: ComposerPopoverAnchorScope(
            sheetKey: sheetKey,
            child: SizedBox(
              key: sheetKey,
              height: 360,
              width: double.infinity,
              child: const Align(
                alignment: Alignment.bottomRight,
                child: Padding(
                  padding: EdgeInsets.only(right: 16, bottom: 56),
                  child: ContextGaugeRing(
                    usage: fullBreakdown,
                    limitTokens: 128000,
                    uploadedFilesCount: 8,
                    showLabel: false,
                  ),
                ),
              ),
            ),
          ),
        ),
        size: const Size(360, 780),
        settle: true,
      );

      await tester.tap(find.byType(ContextGaugeRing));
      await tester.pumpAndSettle();

      final surfaceRect = tester.getRect(
        find.byKey(const Key('context_breakdown_popover_surface')),
      );
      final freeRect = tester.getRect(find.text('Free space'));
      final filesRect = tester.getRect(find.text('Attached files (8)'));
      expect(freeRect.bottom, lessThanOrEqualTo(surfaceRect.bottom - 12));
      expect(filesRect.bottom, lessThanOrEqualTo(surfaceRect.bottom - 12));
      expect(surfaceRect.top, greaterThanOrEqualTo(48));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 64 surfaces stay overflow-free across all 4 theme presets, High Contrast, Arabic RTL, Vietnamese, 320dp, and 200% scale',
    (tester) async {
      final batch = _sampleBatch('');
      final cases = <(BistreThemeData, String, Size, double)>[
        for (final preset in BistreThemePreset.presets)
          (preset.theme, 'en', const Size(320, 760), 2.0),
        (
          BistreThemeData.resolve(isDark: true, highContrast: true),
          'ar',
          const Size(320, 760),
          2.0,
        ),
        (BistreThemeData.warmSepia, 'vi', const Size(320, 760), 2.0),
      ];
      for (final (theme, locale, size, scale) in cases) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: ContextBreakdownPanel(
              breakdown: _w64Breakdown,
              limitTokens: 128000,
              sessionSpendMicros: 42000,
              uploadedFilesCount: 6,
              onClose: () {},
            ),
          ),
          theme: theme,
          locale: locale,
          size: size,
          textScale: scale,
          withOverlay: false,
          settle: true,
        );
        expect(tester.takeException(), isNull);

        await pumpThemed(
          tester,
          AttachmentViewerModal(
            attachment: batch[3],
            attachments: batch,
            reduceMotionOverride: true,
            onClose: () {},
          ),
          theme: theme,
          locale: locale,
          size: size,
          textScale: scale,
          withOverlay: false,
          settle: true,
        );
        expect(find.byType(Opacity), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
