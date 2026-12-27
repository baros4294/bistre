import 'dart:io';

import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/folio_error_fallback.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_sheet.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  group(
    'Centralized clock_format resolution in BistreLocalizationController',
    () {
      testWidgets(
        'resolves 24h, 12h, and system modes and isolates RTL clock digits',
        (tester) async {
          final l10n = loadShellCatalogs();
          final sample = DateTime(2026, 3, 14, 14, 5);
          expect(l10n.clockFormat, '24h');
          expect(l10n.use24HourClock, isTrue);
          expect(l10n.formatClockTime(sample), '14:05');
          expect(l10n.formatIsoDateTime(sample), '2026-03-14 14:05');

          l10n.setClockFormat('12h');
          expect(l10n.clockFormat, '12h');
          expect(l10n.use24HourClock, isFalse);
          expect(l10n.formatClockTime(sample), '2:05 PM');
          expect(l10n.formatIsoDateTime(sample), '2026-03-14 2:05 PM');

          l10n.setClockFormat('system');
          tester.platformDispatcher.alwaysUse24HourFormatTestValue = false;
          addTearDown(tester.platformDispatcher.clearAlwaysUse24HourTestValue);
          expect(l10n.use24HourClock, isFalse);
          expect(l10n.formatClockTime(sample), '2:05 PM');

          tester.platformDispatcher.alwaysUse24HourFormatTestValue = true;
          expect(l10n.use24HourClock, isTrue);
          expect(l10n.formatClockTime(sample), '14:05');

          l10n
            ..setLocale('ar')
            ..setClockFormat('24h');
          expect(l10n.formatClockTime(sample), '\u206614:05\u2069');
          l10n.setClockFormat('12h');
          expect(l10n.formatClockTime(sample), startsWith('\u20662:05\u2069 '));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        },
      );

      testWidgets(
        'FolioErrorFallback defaults to 24-hour standalone and respects l10n when mounted',
        (tester) async {
          final now = DateTime(2026, 3, 14, 18);
          final at = DateTime(2026, 3, 14, 14, 30);
          String? standalone;
          await tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: Builder(
                builder: (context) {
                  standalone = formatFolioTimestamp(context, at, now: now);
                  return FolioErrorFallback(
                    title: 'Render error',
                    occurredAt: at,
                  );
                },
              ),
            ),
          );
          expect(standalone, '14:30');

          final l10n = await pumpThemed(
            tester,
            Builder(
              builder: (context) => Text(
                formatFolioTimestamp(context, at, now: now),
                key: const ValueKey<String>('localized_fallback_time'),
              ),
            ),
          );
          expect(find.text('14:30'), findsOneWidget);
          l10n.setClockFormat('12h');
          await tester.pump();
          expect(find.text('2:30 PM'), findsOneWidget);
        },
      );

      testWidgets(
        'Settings > General clock control updates live timestamps across surfaces',
        (tester) async {
          final now = DateTime(2026, 3, 14, 15);
          final app = await ShellHarness.pump(tester, clock: () => now);
          final sampleMs = DateTime(2026, 3, 14, 14, 21).millisecondsSinceEpoch;
          await pumpThemed(
            tester,
            BistreLocalizations(
              controller: app.l10n,
              child: ListenableBuilder(
                listenable: app.controller,
                builder: (context, _) => Column(
                  children: [
                    SchemaSettingsSheet(
                      controller: app.controller,
                      sectionIds: const <String>['general.language'],
                    ),
                    Builder(
                      builder: (context) {
                        final l10n = BistreLocalizations.of(context);
                        return Text(
                          formatSidebarTimestamp(
                                sampleMs,
                                now: now,
                                l10n: l10n,
                              ) ??
                              '',
                          key: const ValueKey<String>('live_sidebar_stamp'),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            settle: true,
          );

          expect(
            find.byKey(const ValueKey<String>('setting_row_clock_format')),
            findsOneWidget,
          );
          expect(find.text('14:21'), findsOneWidget);

          await tester.tap(find.text(app.t(L10nKey.settingsClockFormat12h)));
          await tester.pumpAndSettle();
          expect(app.controller.settings.clockFormat, '12h');
          expect(app.l10n.clockFormat, '12h');
          expect(find.text('2:21 PM'), findsOneWidget);

          await tester.tap(find.text(app.t(L10nKey.settingsClockFormat24h)));
          await tester.pumpAndSettle();
          expect(app.controller.settings.clockFormat, '24h');
          expect(find.text('14:21'), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await app.dispose();
        },
      );

      testWidgets(
        'ThreadExportSheet metadata timestamps respect l10n clock_format 12h and 24h',
        (tester) async {
          final tsMs = DateTime(2026, 3, 14, 14, 30).millisecondsSinceEpoch;
          final gw = RecordingStubGateway();
          final th = gw.seedThread(title: 'Clock Check', updatedAtMs: tsMs);
          gw.nodes.add(
            EngineNode(
              id: 'n_clock_1',
              threadId: th.id,
              role: 'user',
              content: 'Export timestamp check',
              createdAtMs: tsMs,
            ),
          );
          final ctrl = FolioController(
            gateway: gw,
            defaultThreadTitle: 'Untitled',
            isDevEnvironment: true,
          );
          addTearDown(ctrl.dispose);
          await ctrl.lifecycleController.bootstrap('memory');
          await ctrl.selectThread(th.id);

          final l10n = await pumpThemed(
            tester,
            ThreadExportSheet(controller: ctrl, onClose: () {}),
            size: const Size(840, 720),
            settle: true,
          );

          expect(find.textContaining('2026-03-14 14:30'), findsOneWidget);

          l10n.setClockFormat('12h');
          await tester.pump();
          expect(find.textContaining('2026-03-14 2:30 PM'), findsOneWidget);
          expect(find.textContaining('2026-03-14 14:30'), findsNothing);

          l10n.setClockFormat('24h');
          await tester.pump();
          expect(find.textContaining('2026-03-14 14:30'), findsOneWidget);
        },
      );

      testWidgets(
        'formatBranchMeta and BranchCompareHeader respect l10n clock_format 12h and 24h',
        (tester) async {
          final firstMs = DateTime(2026, 3, 14, 14, 30).millisecondsSinceEpoch;
          final secondMs = DateTime(2026, 3, 14, 15, 5).millisecondsSinceEpoch;
          final s0 = BranchSiblingSummary(
            id: 's0',
            index: 0,
            total: 2,
            role: 'assistant',
            modelId: kTestChatModel,
            createdAtMs: firstMs,
            descendantCount: 2,
            tokenCount: 120,
            wordCount: 40,
            isActive: true,
            isCompared: false,
            preview: 'First branch',
          );
          final s1 = BranchSiblingSummary(
            id: 's1',
            index: 1,
            total: 2,
            role: 'assistant',
            modelId: kTestProModel,
            createdAtMs: secondMs,
            descendantCount: 3,
            tokenCount: 140,
            wordCount: 32,
            isActive: false,
            isCompared: true,
            preview: 'Second branch',
          );
          final frame = BranchCompareFrame(
            parentKey: 'p1',
            activeIndex: 0,
            compareIndex: 1,
            addedLines: 1,
            removedLines: 1,
            unchangedLines: 2,
            wordDelta: 0,
            siblings: <BranchSiblingSummary>[s0, s1],
          );

          final l10n = await pumpThemed(
            tester,
            BranchCompareHeader(
              frame: frame,
              activeIndex: 0,
              safeBase: 0,
              safeCompare: 1,
              viewMode: BranchCompareViewMode.diffHighlight,
              promoteTarget: 1,
              compact: false,
              reduceMotionOverride: true,
              swapAnimation: const AlwaysStoppedAnimation<double>(0),
              swapTurns: 0,
              isSwapTransition: false,
              onSelectBase: (_) {},
              onSelectCompare: (_) {},
              onSwap: () {},
              onSelectMode: (_) {},
              onPromote: (_) {},
              onClose: () {},
            ),
            size: const Size(840, 240),
            settle: true,
          );

          expect(formatBranchMeta(l10n, s0), contains('14:30'));
          expect(find.textContaining('14:30'), findsOneWidget);
          expect(find.textContaining('15:05'), findsOneWidget);

          l10n.setClockFormat('12h');
          await tester.pump();
          expect(formatBranchMeta(l10n, s0), contains('2:30 PM'));
          expect(formatBranchMeta(l10n, s0), isNot(contains('14:30')));
          expect(find.textContaining('2:30 PM'), findsOneWidget);
          expect(find.textContaining('3:05 PM'), findsOneWidget);
          expect(find.textContaining('14:30'), findsNothing);

          l10n.setClockFormat('24h');
          await tester.pump();
          expect(formatBranchMeta(l10n, s0), contains('14:30'));
          expect(find.textContaining('14:30'), findsOneWidget);
          expect(find.textContaining('15:05'), findsOneWidget);
        },
      );

      test('structural guard: no Flutter lib file calls MediaQuery.*AlwaysUse24HourFormatOf', () {
        final libDir = Directory('lib');
        expect(libDir.existsSync(), isTrue);
        final forbidden = RegExp(
          r'MediaQuery\.(?:maybeA|a)lwaysUse24HourFormatOf\b',
        );
        final violations = <String>[];
        for (final entity in libDir.listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final rel = entity.path.replaceAll('\\', '/');
          final contents = entity.readAsStringSync();
          if (forbidden.hasMatch(contents)) {
            violations.add(rel);
          }
        }
        expect(
          violations,
          isEmpty,
          reason:
              'Direct MediaQuery.*AlwaysUse24HourFormatOf calls must use '
              'BistreLocalizationController.use24HourClock: $violations',
        );
      });
    },
  );
}
