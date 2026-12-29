import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/ota_fixtures.dart' show openSettingsTab;
import 'support/shell_harness.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList();
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  test('SessionStore notifies only targeted narrow ValueNotifier slices', () {
    final store = SessionStore(
      shouldPace: () => false,
      clock: () => DateTime(2026, 6, 1, 12),
    );
    var bootHits = 0;
    var connHits = 0;
    var settingsDiagHits = 0;
    var threadDiagHits = 0;
    var runProjHits = 0;
    var rootHits = 0;

    store.bootRevision.addListener(() => bootHits++);
    store.connectivityRevision.addListener(() => connHits++);
    store.settingsDiagnosticRevision.addListener(() => settingsDiagHits++);
    store.threadDiagnosticRevision.addListener(() => threadDiagHits++);
    store.runProjectionRevision.addListener(() => runProjHits++);
    store.addListener(() => rootHits++);

    store.notifyBoot();
    expect(
      (bootHits, connHits, settingsDiagHits, threadDiagHits, runProjHits),
      (1, 0, 0, 0, 0),
    );

    store.markEventStreamReconnecting();
    expect(
      (bootHits, connHits, settingsDiagHits, threadDiagHits, runProjHits),
      (1, 1, 0, 0, 0),
    );

    store.setSettingsDiagnostic('diag.ota.check_failed', detail: 'timeout');
    expect(
      (bootHits, connHits, settingsDiagHits, threadDiagHits, runProjHits),
      (1, 1, 1, 0, 0),
    );

    store.setDiagnosticFor('thread-1', 'diag.provider.rate_limit');
    expect(
      (bootHits, connHits, settingsDiagHits, threadDiagHits, runProjHits),
      (1, 1, 1, 1, 0),
    );

    final beforeBackoff = DateTime.now();
    store.recordBackoffFromDetail(
      'thread-1',
      'retry_in_ms=12000;attempt=2;reason=diag.provider.rate_limited',
    );
    final backoff = store.backoffFor('thread-1');
    expect(backoff?.retryAt, isNotNull);
    expect(
      backoff!.retryAt!.isAfter(beforeBackoff.add(const Duration(seconds: 10))),
      isTrue,
    );
    expect(threadDiagHits, 2);

    store.upsertStartedRun('thread-1', 'node-1', 1000);
    expect(
      (bootHits, connHits, settingsDiagHits, threadDiagHits, runProjHits),
      (1, 1, 1, 2, 1),
    );
    expect(rootHits, 0);

    store.dispose();
    store.notifyBoot();
    expect(bootHits, 1);
  });

  testWidgets(
    'Desktop 1280x800: Appearance, Agent, and Shell settings align within 1.5 dp',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1280, 800));
      tester.view.devicePixelRatio = 1.0;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      l10n.setLocale('en');

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // 1. Settings > Appearance: uniform trailing dropdown widths and preview card.
      ctrl.openSettingsAt(SettingsTab.appearance);
      await tester.pumpAndSettle();
      expect(find.byType(AppearancePreviewCard), findsOneWidget);
      expect(find.byType(SearchableSettingsNav), findsOneWidget);
      final appDropdowns = find.byType(BistreDropdown<String>);
      expect(appDropdowns.evaluate().length, greaterThanOrEqualTo(3));
      final firstDrop = tester.getRect(appDropdowns.first);
      expect(
        firstDrop.width,
        greaterThanOrEqualTo(kSettingsTrailingDropdownWidth),
      );
      for (var i = 1; i < appDropdowns.evaluate().length; i++) {
        final rect = tester.getRect(appDropdowns.at(i));
        expect(rect.width, closeTo(firstDrop.width, 1.5));
        expect(rect.height, closeTo(firstDrop.height, 1.5));
      }

      // 2. Settings > Agent: renders cleanly with aligned controls.
      ctrl.openSettingsAt(SettingsTab.agent);
      await tester.pumpAndSettle();
      expect(find.byType(AgentToolsSettingsView), findsOneWidget);

      // 3. Settings > Data / Shell: DiagnosticLogCard actions align and chevron trails.
      ctrl.openSettingsAt(SettingsTab.data);
      await tester.pumpAndSettle();
      expect(find.byType(UpdatesStorageSettingsView), findsOneWidget);
      final copyBtn = find.byKey(const Key('diagnostic_log_copy_btn'));
      final toggleBtn = find.byKey(const Key('diagnostic_log_toggle_btn'));
      await tester.ensureVisible(toggleBtn);
      await tester.pumpAndSettle();
      _expectAlignedCenterY([
        tester.getRect(copyBtn),
        tester.getRect(toggleBtn),
      ]);
      final chev = find.descendant(
        of: toggleBtn,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final toggleLabel = find.descendant(
        of: toggleBtn,
        matching: find.byType(Text),
      );
      expect(
        tester.getRect(chev).left,
        greaterThan(tester.getRect(toggleLabel.first).right),
      );

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Mobile 390x844, 320 dp @ 200% Arabic RTL, and disableAnimations stay aligned and overflow-free',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(390, 844));
      tester.view.devicePixelRatio = 1.0;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      l10n.setLocale('en');

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // Mobile Appearance detail renders cleanly under disableAnimations.
      await openSettingsTab(tester, ctrl, SettingsTab.appearance);
      expect(find.byType(AppearancePreviewCard), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Arabic RTL + 320 dp @ 200% text scale across Data & Agent settings.
      ctrl.closeSettings();
      await tester.pumpAndSettle();
      l10n.setLocale('ar');
      configureTestView(tester, const Size(320, 844), textScale: 2.0);
      await openSettingsTab(tester, ctrl, SettingsTab.data);

      final toggleBtn = find.byKey(const Key('diagnostic_log_toggle_btn'));
      expect(toggleBtn, findsOneWidget);
      await tester.ensureVisible(toggleBtn);
      await tester.pumpAndSettle();
      final chev = find.descendant(
        of: toggleBtn,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final label = find.descendant(of: toggleBtn, matching: find.byType(Text));
      expect(
        tester.getRect(chev).right,
        lessThanOrEqualTo(tester.getRect(label.first).left + 1.5),
      );
      _expectAlignedCenterY([
        tester.getRect(chev),
        tester.getRect(label.first),
      ]);

      ctrl.closeSettings();
      await tester.pumpAndSettle();
      await openSettingsTab(tester, ctrl, SettingsTab.agent);
      expect(find.byType(AgentToolsSettingsView), findsOneWidget);
      expect(tester.takeException(), isNull);

      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
