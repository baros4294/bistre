import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/branch_compare_wire.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/wallet_cap_bump_bar.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_controls.dart';
import 'package:bistre_app/features/shell/chrome/global_search_preview_pane.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/studio/studio_telemetry_widgets.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart';
import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';

EngineAgentRun _fakeRun({
  required int createdAtMs,
  required int updatedAtMs,
  EngineRunStatus status = EngineRunStatus.completed,
}) => EngineAgentRun(
  id: 'run-1',
  threadId: 'thread-1',
  mode: 'agent',
  status: status,
  stepIndex: 1,
  maxSteps: 4,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: updatedAtMs,
  costMicros: 1200,
  createdAtMs: createdAtMs,
  updatedAtMs: updatedAtMs,
);

Widget _wrapRtl({
  required BistreLocalizationController l10n,
  required Widget child,
  double textScale = 1.0,
}) => MediaQuery(
  data: MediaQueryData(
    size: const Size(900, 700),
    textScaler: TextScaler.linear(textScale),
  ),
  child: Directionality(
    textDirection: l10n.textDirection,
    child: BistreLocalizations(
      controller: l10n,
      child: BistreTheme(
        data: BistreThemeData.resolve(isDark: false, themeId: 'day'),
        child: child,
      ),
    ),
  ),
);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  test('formatContextGaugeShort assembles direct LRI ratio in EN and AR', () {
    final l10n = loadShellCatalogs();
    l10n.setLocale('en');
    expect(
      formatContextGaugeShort(l10n, used: 143, limit: 128000),
      '143/128k (<1%)',
    );
    expect(
      formatContextGaugeShort(l10n, used: 4300, limit: 128000),
      '4.3k/128k (3%)',
    );
    l10n.setLocale('ar');
    final small = formatContextGaugeShort(l10n, used: 143, limit: 128000)!;
    expect(
      small,
      '\u2066\u2066143\u2069 / \u2066128 ألف\u2069\u2069 (\u2066<1%\u2069)',
    );
    expect(small.contains('\u2068'), isFalse);
    final mid = formatContextGaugeShort(l10n, used: 4300, limit: 128000)!;
    expect(
      mid,
      '\u2066\u20664.3 ألف\u2069 / \u2066128 ألف\u2069\u2069 (\u20663%\u2069)',
    );
    expect(mid.indexOf('4.3'), lessThan(mid.indexOf('128')));
  });

  test('fileSize and updateProgressLabel localize units and isolate RTL', () {
    final l10n = loadShellCatalogs();
    l10n.setLocale('en');
    expect(l10n.fileSize(512), '512 B');
    expect(l10n.fileSize(1536), '1.5 KB');
    expect(l10n.fileSize(2 * 1024 * 1024), '2.00 MB');
    const prog = UpdateDownloadProgress(
      version: '2.8.0',
      downloadedBytes: 18 * 1024 * 1024,
      totalBytes: 40 * 1024 * 1024,
      phase: 'downloading',
    );
    expect(updateProgressLabel(l10n, prog), contains('18.00 MB'));
    l10n.setLocale('ar');
    expect(l10n.fileSize(512), '\u2066512\u2069 بايت');
    expect(l10n.fileSize(1536), '\u20661.5\u2069 ك.ب');
    expect(l10n.fileSize(2 * 1024 * 1024), '\u20662.00\u2069 م.ب');
    final arLabel = updateProgressLabel(l10n, prog);
    expect(arLabel, contains('م.ب'));
    expect(arLabel, isNot(contains('MB')));
    expect(arLabel, contains('\u206645%\u2069'));
  });

  test(
    'formatDuration, subagent, and Studio formatters localize EN and AR',
    () {
      final l10n = loadShellCatalogs();
      final now = DateTime.fromMillisecondsSinceEpoch(100000);
      final shortRun = _fakeRun(createdAtMs: 99600, updatedAtMs: 100000);
      final longRun = _fakeRun(createdAtMs: 10000, updatedAtMs: 135000);

      l10n.setLocale('en');
      expect(l10n.formatDuration(400, showSubSecond: true), '<1s');
      expect(l10n.formatDuration(340, showMilliseconds: true), '340 ms');
      expect(formatSubagentElapsed(l10n, shortRun, now), '<1s');
      expect(formatSubagentElapsed(l10n, longRun, now), '2m 5s');
      expect(formatStudioDurationMs(l10n, 340), '340 ms');
      expect(formatStudioDurationMs(l10n, 1200), '1.2s');
      expect(formatStudioDeltaMs(l10n, 0), '0 ms');
      expect(formatStudioDeltaMs(l10n, 1200), '+1.2s');
      expect(formatStudioDeltaMs(l10n, -340), '-340 ms');

      l10n.setLocale('ar');
      expect(l10n.formatDuration(400, showSubSecond: true), '\u2066<1\u2069 ث');
      expect(
        l10n.formatDuration(340, showMilliseconds: true),
        '\u2066340\u2069 م.ث',
      );
      expect(formatSubagentElapsed(l10n, shortRun, now), '\u2066<1\u2069 ث');
      expect(formatStudioDurationMs(l10n, 340), '\u2066340\u2069 م.ث');
      expect(formatStudioDeltaMs(l10n, 0), '\u20660\u2069 م.ث');
      expect(formatStudioDeltaMs(l10n, 1200), '\u2066+\u20661.2\u2069 ث\u2069');
      expect(
        formatStudioDeltaMs(l10n, -340),
        '\u2066-\u2066340\u2069 م.ث\u2069',
      );
    },
  );

  testWidgets(
    'EngravedButton pill and FolioTopBanner scale vertical padding at 200% without clipping',
    (tester) async {
      final l10n = loadShellCatalogs()..setLocale('ar');
      Future<void> pumpBanner(double scale) => tester.pumpWidget(
        _wrapRtl(
          l10n: l10n,
          textScale: scale,
          child: Center(
            child: FolioTopBanner(
              visible: true,
              icon: BistreUiIcon.download,
              message: 'يتوفر التحديث v2.8.0',
              actionLabel: 'تحديث',
              onAction: () {},
              dismissLabel: 'إغلاق',
              onDismiss: () {},
              reduceMotionOverride: true,
            ),
          ),
        ),
      );

      await pumpBanner(1.0);
      await tester.pumpAndSettle();
      final pill1x = tester.getRect(find.byType(EngravedButton));
      expect(pill1x.height, lessThanOrEqualTo(30.0));

      await pumpBanner(2.0);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final pill2x = tester.getRect(find.byType(EngravedButton));
      final label2x = tester.getRect(find.text('تحديث'));
      final msg2x = tester.getRect(find.text('يتوفر التحديث v2.8.0'));
      expect(pill2x.height, greaterThan(pill1x.height));
      expect(label2x.top - pill2x.top, greaterThanOrEqualTo(7.0));
      expect(pill2x.bottom - label2x.bottom, greaterThanOrEqualTo(7.0));
      expect(
        (pill2x.center.dy - msg2x.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
    },
  );

  testWidgets(
    'BranchDiffHighlightView aligns short, wrapped, and code LTR lines on one edge in AR RTL',
    (tester) async {
      final l10n = loadShellCatalogs()..setLocale('ar');
      const rows = <BranchDiffRow>[
        BranchDiffRow(
          kind: BranchDiffRowKind.removed,
          text: '## Clean Single-Writer WAL Pattern',
        ),
        BranchDiffRow(
          kind: BranchDiffRowKind.removed,
          text: 'Isolating writes on one actor thread eliminates write-write SQLITE_BUSY while readers run concurrently across every worker.',
        ),
        BranchDiffRow(kind: BranchDiffRowKind.removed, text: '```rust'),
        BranchDiffRow(
          kind: BranchDiffRowKind.removed,
          text:
              'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {',
        ),
        BranchDiffRow(kind: BranchDiffRowKind.removed, text: '```'),
      ];
      await tester.pumpWidget(
        _wrapRtl(
          l10n: l10n,
          child: const Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 520,
              child: BranchDiffHighlightView(
                rows: rows,
                fallbackContent: '',
                reduceMotionOverride: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final headingRect = tester.getRect(
        find.text('## Clean Single-Writer WAL Pattern'),
      );
      final wrappedRect = tester.getRect(
        find.textContaining('Isolating writes on one actor thread'),
      );
      final codeRect = tester.getRect(
        find.textContaining('pub fn checkpoint_truncate'),
      );
      expect(
        (headingRect.left - wrappedRect.left).abs(),
        lessThanOrEqualTo(1.0),
      );
      expect((headingRect.left - codeRect.left).abs(), lessThanOrEqualTo(1.0));
    },
  );

  testWidgets(
    'GlobalSearchPreviewPane keeps 2.5px accent rail 14px from snippet start edge',
    (tester) async {
      final ctrl = FolioController(
        gateway: GalleryGateway(connected: true),
        defaultThreadTitle: 'New chat',
        clock: () => DateTime.fromMillisecondsSinceEpoch(1735742100000),
      );
      addTearDown(ctrl.dispose);

      final ar = loadShellCatalogs()..setLocale('ar');
      const enSnippet = 'How should we keep SQLite WAL checkpoints fast?';
      await tester.pumpWidget(
        _wrapRtl(
          l10n: ar,
          child: SizedBox(
            width: 460,
            height: 360,
            child: GlobalSearchPreviewPane(
              controller: ctrl,
              hit: const EngineSearchHit(
                nodeId: 'n1',
                threadId: 't1',
                threadTitle: 'SQLite WAL',
                role: 'user',
                snippet: enSnippet,
                createdAtMs: 1735742100000,
              ),
              query: 'WAL',
              use24Hour: true,
              reduceMotionOverride: true,
              onActivate: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final railRect = tester.getRect(
        find.byKey(const ValueKey<String>('global_search_preview_rail')),
      );
      final textRect = tester.getRect(find.textContaining('checkpoints fast?'));
      expect(railRect.width, closeTo(2.5, 0.1));
      expect(textRect.left - railRect.left, closeTo(14.0, 0.5));
    },
  );

  testWidgets(
    'WalletCapBumpBar, SentAttachmentStrip, and SchemaSliderRow preserve RTL directionality',
    (tester) async {
      final ctrl = FolioController(
        gateway: GalleryGateway(connected: true),
        defaultThreadTitle: 'New chat',
        clock: () => DateTime.fromMillisecondsSinceEpoch(1735742100000),
      );
      addTearDown(ctrl.dispose);
      final ar = loadShellCatalogs()..setLocale('ar');
      final attachments = List<EngineNodeAttachment>.generate(
        kMaxInlineMessageAttachments + 3,
        (i) => EngineNodeAttachment(
          name: 'doc_$i.txt',
          mimeType: 'text/plain',
          sizeBytes: 2048,
          blobRelPath: 'blob_$i',
        ),
      );
      const sliderSpec = EngineSliderControlSpec(
        value: 85,
        min: 50,
        max: 95,
        step: 5,
        defaultValue: 85,
        unitKey: 'settings.default_models.auto_compact_unit',
        scaleDivisor: 0,
      );
      const sliderRow = EngineSettingRowSpec(
        id: 'auto_compact_pct',
        anchorKey: 'auto_compact_pct',
        tab: 'models',
        sectionId: 'defaults',
        labelKey: 'settings.default_models.auto_compact_label',
        platform: EngineSettingPlatform.all,
        control: sliderSpec,
      );

      await tester.pumpWidget(
        _wrapRtl(
          l10n: ar,
          child: SingleChildScrollView(
            child: Column(
              children: [
                WalletCapBumpBar(controller: ctrl, isChatCap: false),
                SentAttachmentStrip(
                  attachments: attachments,
                  onOpenAttachment: (_) {},
                  reduceMotionOverride: true,
                ),
                SchemaSliderRow(
                  controller: ctrl,
                  row: sliderRow,
                  control: sliderSpec,
                  label: 'الضغط التلقائي',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final bumpBtn = tester.widget<EngravedButton>(
        find.byKey(const ValueKey<String>('wallet_bump_preset_1')),
      );
      expect(bumpBtn.label, '\u2066+\$1.00\u2069');

      final moreFinder = find.text('\u2066+3\u2069 أخرى');
      expect(moreFinder, findsOneWidget);
      expect(Directionality.of(tester.element(moreFinder)), TextDirection.rtl);

      final sliderFinder = find.text('ممتلئ بنسبة \u206685%\u2069');
      expect(sliderFinder, findsOneWidget);
      expect(
        Directionality.of(tester.element(sliderFinder)),
        TextDirection.rtl,
      );
    },
  );
}
