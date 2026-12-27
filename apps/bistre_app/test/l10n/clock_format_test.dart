import 'dart:io';

import 'package:bistre_app/design/primitives/folio_error_fallback.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_sheet.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const Set<String> _kDeferredWave66ClockFiles = <String>{
  'lib/features/shell/chrome/thread_export_sheet.dart',
  'lib/features/chat/feed/branch_compare_header.dart',
  'lib/features/chat/feed/branch_compare_views.dart',
};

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

      test('structural guard: no non-allowlisted Flutter lib file calls MediaQuery.*AlwaysUse24HourFormatOf', () {
        final libDir = Directory('lib');
        expect(libDir.existsSync(), isTrue);
        final forbidden = RegExp(
          r'MediaQuery\.(?:maybeA|a)lwaysUse24HourFormatOf\b',
        );
        final violations = <String>[];
        for (final entity in libDir.listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final rel = entity.path.replaceAll('\\', '/');
          if (_kDeferredWave66ClockFiles.contains(rel)) continue;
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
