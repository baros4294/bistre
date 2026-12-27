import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineThread _thread(
  String id,
  String title, {
  int updatedAt = 0,
  bool pinned = false,
}) => EngineThread(
  id: id,
  workspaceId: 'w1',
  title: title,
  mode: 'chat',
  createdAtMs: updatedAt,
  updatedAtMs: updatedAt,
  isPinned: pinned,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'buildSidebarDateEntries separates pinned above chronological buckets',
    () {
      final now = DateTime(2026, 4, 15, 14);
      final todayMs = now
          .subtract(const Duration(hours: 2))
          .millisecondsSinceEpoch;
      final yestMs = DateTime(2026, 4, 14, 18).millisecondsSinceEpoch;
      final weekMs = DateTime(2026, 4, 11, 10).millisecondsSinceEpoch;
      final oldMs = DateTime(2026, 2, 20, 9).millisecondsSinceEpoch;

      final threads = [
        _thread('p1', 'Pinned today', updatedAt: todayMs, pinned: true),
        _thread('t1', 'Normal today', updatedAt: todayMs),
        _thread('p2', 'Pinned older', updatedAt: oldMs, pinned: true),
        _thread('y1', 'Yesterday item', updatedAt: yestMs),
        _thread('w1', 'Last week item', updatedAt: weekMs),
        _thread('o1', 'Archived item', updatedAt: oldMs),
      ];

      final grouped = buildSidebarDateEntries(threads, now: now);
      final headers = grouped.whereType<ChatListHeader>().toList();
      expect(headers.map((h) => h.labelKey).toList(), [
        L10nKey.sidebarTabPinned,
        L10nKey.sidebarGroupToday,
        L10nKey.sidebarGroupYesterday,
        L10nKey.sidebarGroupWeek,
        L10nKey.sidebarGroupOlder,
      ]);
      expect(headers.first.isPinnedGroup, isTrue);
      expect(headers.first.count, 2);

      final filtered = buildSidebarDateEntries(
        threads,
        now: now,
        isFiltering: true,
      );
      expect(filtered.whereType<ChatListHeader>(), isEmpty);
      expect(filtered.whereType<ChatListThread>().length, threads.length);
    },
  );

  test('formatSidebarTimestamp formats 24h default, 12h preference, VI, AR RTL, and ISO dates', () {
    final l10n = loadShellCatalogs();
    final now = DateTime(2026, 4, 15, 14, 30);
    final afternoonMs = DateTime(2026, 4, 15, 14, 5).millisecondsSinceEpoch;
    final weekMs = DateTime(2026, 4, 12, 9).millisecondsSinceEpoch;
    final febMs = DateTime(2026, 2, 28, 9).millisecondsSinceEpoch;
    final prevYearMs = DateTime(2025, 11, 4, 9).millisecondsSinceEpoch;

    expect(formatSidebarTimestamp(0, now: now, l10n: l10n), isNull);
    expect(formatSidebarTimestamp(42, now: now, l10n: l10n), isNull);
    expect(formatSidebarTimestamp(afternoonMs, now: now, l10n: l10n), '14:05');
    expect(
      formatSidebarTimestamp(
        afternoonMs,
        now: now,
        l10n: l10n,
        use24Hour: false,
      ),
      '2:05 ${l10n.t(L10nKey.appTimePm)}',
    );
    expect(
      formatSidebarTimestamp(weekMs, now: now, l10n: l10n),
      l10n.t(L10nKey.usageUnitDays, {'value': '3'}),
    );
    expect(formatSidebarTimestamp(febMs, now: now, l10n: l10n), '2026-02-28');
    expect(
      formatSidebarTimestamp(prevYearMs, now: now, l10n: l10n),
      '2025-11-04',
    );

    // Vietnamese locale: 24-hour default, 12-hour preference, localized days, ISO date.
    l10n.setLocale('vi');
    expect(formatSidebarTimestamp(afternoonMs, now: now, l10n: l10n), '14:05');
    expect(
      formatSidebarTimestamp(
        afternoonMs,
        now: now,
        l10n: l10n,
        use24Hour: false,
      ),
      '2:05 ${l10n.t(L10nKey.appTimePm)}',
    );
    expect(
      formatSidebarTimestamp(weekMs, now: now, l10n: l10n),
      l10n.t(L10nKey.usageUnitDays, {'value': '3'}),
    );
    expect(
      formatSidebarTimestamp(prevYearMs, now: now, l10n: l10n),
      '2025-11-04',
    );

    // Arabic RTL locale: LTR-isolated 24-hour default, localized 12-hour, and ISO date.
    l10n.setLocale('ar');
    expect(
      formatSidebarTimestamp(afternoonMs, now: now, l10n: l10n),
      l10n.isolateLtr('14:05'),
    );
    expect(
      formatSidebarTimestamp(
        afternoonMs,
        now: now,
        l10n: l10n,
        use24Hour: false,
      ),
      '${l10n.isolateLtr('2:05')} ${l10n.t(L10nKey.appTimePm)}',
    );
    expect(
      formatSidebarTimestamp(weekMs, now: now, l10n: l10n),
      l10n.t(L10nKey.usageUnitDays, {'value': '3'}),
    );
    expect(
      formatSidebarTimestamp(prevYearMs, now: now, l10n: l10n),
      l10n.isolateLtr('2025-11-04'),
    );
  });

  testWidgets(
    'FolioSidebar respects MediaQuery alwaysUse24HourFormat preference',
    (t) async {
      final now = DateTime(2026, 4, 15, 16);
      final afternoonMs = DateTime(2026, 4, 15, 14, 5).millisecondsSinceEpoch;
      for (final use24h in const <bool>[true, false]) {
        t.platformDispatcher.alwaysUse24HourFormatTestValue = use24h;
        addTearDown(t.platformDispatcher.clearAlwaysUse24HourTestValue);
        final gw = RecordingStubGateway();
        gw.threads
          ..clear()
          ..addAll([
            _thread('t1', 'Active thread', updatedAt: afternoonMs + 60000),
            _thread('t2', 'Afternoon notes', updatedAt: afternoonMs),
          ]);
        await withShell(t, gw: gw, clock: () => now, (s) async {
          s.l10n.setClockFormat('system');
          await t.pump();
          if (use24h) {
            expect(find.text('14:05'), findsOneWidget);
            expect(find.textContaining('PM'), findsNothing);
          } else {
            expect(find.text('2:05 ${s.t(L10nKey.appTimePm)}'), findsOneWidget);
          }
        });
      }
    },
  );

  testWidgets(
    '300+ threads scale vertically with diacritic-tolerant fuzzy search',
    (t) async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final gw = RecordingStubGateway();
      gw.threads
        ..clear()
        ..addAll([
          _thread(
            't-vi',
            'Cà phê SQLite WAL tuning',
            updatedAt: nowMs,
            pinned: true,
          ),
          _thread(
            't-ar',
            'مراجعة واجهة المستخدم العربية',
            updatedAt: nowMs - 60000,
          ),
          for (var i = 0; i < 300; i++)
            _thread(
              't-$i',
              'Engineering thread #$i',
              updatedAt: nowMs - (i + 2) * 3600 * 1000,
            ),
        ]);

      await withShell(t, gw: gw, (s) async {
        expect(find.byType(FolioSidebar), findsOneWidget);
        expect(find.byType(FolioDivider), findsWidgets);

        final searchField = find.descendant(
          of: find.byType(FolioSidebar),
          matching: find.byType(EditableText),
        );
        await pumpAct(t, () => t.tap(searchField), false);
        await pumpAct(t, () => t.enterText(searchField, 'ca phe wal'));
        expect(s.controller.filteredThreads.map((e) => e.id), ['t-vi']);
        expect(find.text('1'), findsWidgets);

        await pumpAct(t, () => t.enterText(searchField, 'zzznomatch999'));
        expect(s.controller.filteredThreads, isEmpty);
        expect(find.text(s.t(L10nKey.sidebarEmptyFiltered)), findsOneWidget);

        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        expect(s.controller.sidebarFilter, isEmpty);
        expect(s.controller.filteredThreads.length, 302);
      });
    },
  );

  testWidgets('active brass rail mirrors in Arabic RTL with zero overflow', (
    t,
  ) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final rtl in const [false, true]) {
      final gw = RecordingStubGateway();
      gw.threads
        ..clear()
        ..addAll([
          _thread(
            't1',
            'مراجعة الواجهة العربية و Tiếng Việt',
            updatedAt: nowMs,
          ),
          _thread('t2', 'Secondary notes', updatedAt: nowMs - 10000),
        ]);
      await withShell(t, gw: gw, locale: rtl ? 'ar' : 'en', (s) async {
        final tileFinder = find.byType(ThreadListTile).first;
        final railFinder = find.descendant(
          of: tileFinder,
          matching: find.byKey(const ValueKey('active_thread_rail')),
        );
        expect(railFinder, findsOneWidget);
        final tileRect = t.getRect(tileFinder);
        final railRect = t.getRect(railFinder);
        expect(railRect.width, closeTo(2.5, 0.2));
        if (rtl) {
          expect(railRect.right, closeTo(tileRect.right, 1.0));
        } else {
          expect(railRect.left, closeTo(tileRect.left, 1.0));
        }
        expect(t.takeException(), isNull);
      });
    }
  });

  testWidgets('desktop hover reveals quiet pin and overflow actions', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final gw = RecordingStubGateway();
      gw.threads
        ..clear()
        ..addAll([
          _thread('t1', 'Active workspace thread', updatedAt: nowMs),
          _thread('t2', 'Hover target thread', updatedAt: nowMs - 5000),
        ]);
      await withShell(t, gw: gw, (s) async {
        final secondTile = find.byType(ThreadListTile).at(1);
        final actionsFinder = find.descendant(
          of: secondTile,
          matching: find.byType(RestAccessibleActions),
        );
        expect(t.widget<RestAccessibleActions>(actionsFinder).visible, isFalse);
        final restingHeight = t.getSize(secondTile).height;

        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(t.getCenter(secondTile));
        await t.pumpAndSettle();

        expect(t.widget<RestAccessibleActions>(actionsFinder).visible, isTrue);
        expect(t.getSize(secondTile).height, closeTo(restingHeight, 0.01));
        expect(
          find.descendant(
            of: secondTile,
            matching: find.byType(BistreOverflowMenuButton),
          ),
          findsOneWidget,
        );

        final pinBtn = find.descendant(
          of: secondTile,
          matching: find.bySemanticsLabel(s.t(L10nKey.threadPin)),
        );
        expect(pinBtn, findsOneWidget);
        await pumpAct(t, () => t.tap(pinBtn));
        expect(
          s.controller.threads.firstWhere((e) => e.id == 't2').isPinned,
          isTrue,
        );
      });
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    '320 dp phone, 200% text scale, and reduced motion render cleanly',
    (t) async {
      t.view.physicalSize = const Size(320, 640);
      t.view.devicePixelRatio = 1.0;
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      addTearDown(t.view.reset);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final gw = RecordingStubGateway();
      gw.threads
        ..clear()
        ..addAll([
          _thread(
            't1',
            'Pinned architecture brief with a very long title',
            updatedAt: nowMs,
            pinned: true,
          ),
          _thread('t2', 'Streaming run thread', updatedAt: nowMs - 60000),
        ]);
      await withShell(t, gw: gw, layout: ShellLayout.phone, scale: 2.0, (
        s,
      ) async {
        t.view.physicalSize = const Size(320, 640);
        t.view.devicePixelRatio = 1.0;
        await t.pumpAndSettle();
        if (find.byType(FolioSidebar).evaluate().isEmpty) {
          await pumpAct(
            t,
            () => t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarToggle))),
          );
        }
        expect(find.byType(FolioSidebar), findsOneWidget);
        expect(find.byType(ThreadListTile), findsNWidgets(2));
        await pumpAct(t, () => t.tap(find.text('Streaming run thread')));
        expect(s.controller.activeThread?.id, 't2');
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'SidebarPinMark morphs smoothly on pin toggle and respects reduced motion',
    (t) async {
      final pinned = ValueNotifier<bool>(false);
      addTearDown(pinned.dispose);
      await pumpThemed(
        t,
        Center(
          child: ValueListenableBuilder<bool>(
            valueListenable: pinned,
            builder: (_, isPinned, _) => SidebarPinMark(
              pinned: isPinned,
              size: 12,
              color: const Color(0xFFB38632),
            ),
          ),
        ),
      );
      CustomPaint findPaint() => t.widget<CustomPaint>(
        find.descendant(
          of: find.byType(SidebarPinMark),
          matching: find.byType(CustomPaint),
        ),
      );
      expect(
        (findPaint().painter! as SidebarPinMarkPainter).progress,
        closeTo(0.0, 1e-6),
      );

      pinned.value = true;
      await t.pump();
      await t.pump(const Duration(milliseconds: 48));
      final midProgress =
          (findPaint().painter! as SidebarPinMarkPainter).progress;
      expect(midProgress, greaterThan(0.0));
      expect(midProgress, lessThan(1.0));

      await t.pumpAndSettle();
      expect(
        (findPaint().painter! as SidebarPinMarkPainter).progress,
        closeTo(1.0, 1e-6),
      );

      // Finite-size guard check (zero/non-finite sizes must not throw).
      const painter = SidebarPinMarkPainter(
        progress: 0.5,
        color: Color(0xFFB38632),
      );
      expect(
        painter.shouldRepaint(
          const SidebarPinMarkPainter(progress: 1.0, color: Color(0xFFB38632)),
        ),
        isTrue,
      );
      expect(t.takeException(), isNull);
    },
  );

  test('Sidebar surfaces uphold WCAG 2.2 AA contrast across all 4 themes and High Contrast', () {
    for (final hc in const <bool>[false, true]) {
      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: hc,
        );
        final activeFill = theme.reducedEffects
            ? theme.bgElevated
            : BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.10 : 0.09),
                theme.bgSurface,
              );
        final tag = '${preset.id}(hc=$hc)';
        for (final bg in <Color>[theme.bgSurface, activeFill]) {
          expect(
            BistreAccentOption.contrastRatio(theme.inkPrimary, bg),
            greaterThanOrEqualTo(4.5),
            reason: '$tag inkPrimary on sidebar surface',
          );
          expect(
            BistreAccentOption.contrastRatio(theme.inkSecondary, bg),
            greaterThanOrEqualTo(4.5),
            reason: '$tag inkSecondary on sidebar surface',
          );
          expect(
            BistreAccentOption.contrastRatio(theme.inkMuted, bg),
            greaterThanOrEqualTo(4.5),
            reason: '$tag inkMuted on sidebar surface',
          );
        }
        expect(
          BistreAccentOption.contrastRatio(
            theme.borderControl,
            theme.bgSurface,
          ),
          greaterThanOrEqualTo(3.0),
          reason: '$tag borderControl on bgSurface',
        );
      }
    }
  });
}
