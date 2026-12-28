import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shell/about_specimen_card.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_parser.dart';
import 'package:bistre_app/features/settings/shell/settings_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/storage_footprint_ledger.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay_parts.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const String _kSampleCoreLog =
    '2026-12-27T14:08:12Z [core] [info] boot: WAL checkpoint complete\n'
    '2026-12-27T14:15:44Z [core] [warn] provider: Retry scheduled\n'
    '2026-12-27T14:22:03Z [core] [error] mcp: Tool probe failed\n'
    '14:30:19.120 [ui] [info] settings: Opened diagnostics inspector';

const String _kSampleLog =
    'Bistre app log (secrets and chat messages omitted)\n'
    'version=0.9.4 os=linux schema=12 wal=true daemon=true\n'
    'provider_dialect=openai model=gpt-4o trust=balanced mode=act\n\n'
    '--- core ---\n'
    '2026-12-27T14:08:12Z [core] [info] boot: WAL checkpoint complete\n'
    '2026-12-27T14:15:44Z [core] [warn] provider: Retry scheduled\n'
    '2026-12-27T14:22:03Z [core] [error] mcp: Tool probe failed\n\n'
    '--- ui ---\n'
    '14:30:19.120 [ui] [info] settings: Opened diagnostics inspector';

Widget _wrap(
  Widget child, {
  BistreThemeData? theme,
  BistreLocalizationController? l10n,
  double textScale = 1.0,
}) {
  final resolved = theme ?? BistreThemeData.resolve(isDark: false);
  final loc = l10n ?? BistreLocalizationController();
  return WidgetsApp(
    color: resolved.bgCanvas,
    builder: (context, _) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: Directionality(
        textDirection: loc.textDirection,
        child: BistreLocalizations(
          controller: loc,
          child: BistreTheme(
            data: resolved,
            child: ColoredBox(
              color: resolved.bgCanvas,
              child: Overlay(
                key: ValueKey<Object>(identityHashCode(child)),
                initialEntries: [OverlayEntry(builder: (_) => child)],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 84 Pillar 1: grouped settings nav rail, 2px active rail, fuzzy search, and 48dp mobile targets',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.general);
        final nav = find.byType(SearchableSettingsNav);
        expect(nav, findsOneWidget);
        expect(
          find.descendant(of: nav, matching: find.text('Essentials')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: nav, matching: find.text('Models')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: nav, matching: find.text('System')),
          findsOneWidget,
        );
        final rubric = find.byKey(
          const ValueKey<String>('settings_nav_active_rubric'),
        );
        expect(rubric, findsOneWidget);
        expect(tester.getSize(rubric).width, closeTo(2.0, 0.01));

        final searchField = find.descendant(
          of: find.byType(SearchableSettingsNav),
          matching: find.byType(EditableText),
        );
        await tester.enterText(searchField, 'shortcuts');
        await pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey<String>('settings_nav_search_count')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Wave 84 Pillar 1 mobile: grouped mobile drill-down list has >= 48dp targets',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        s.controller.openSettings();
        await pumpFrames(tester, 8);
        expect(find.text('Essentials'), findsOneWidget);
        final firstCard = find.byType(MobileSettingsCard).first;
        expect(firstCard, findsOneWidget);
        expect(tester.getSize(firstCard).height, greaterThanOrEqualTo(48.0));
      });
    },
  );

  testWidgets(
    'Wave 84 Pillar 2: ShortcutsOverlay and ShortcutsSettingsView surface groups, matched/total, and 320dp 200% scale',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        expect(shortcutSectionForAction('palette'), ShortcutSection.navigation);
        expect(
          shortcutSectionForAction('toggle_plan_mode'),
          ShortcutSection.composer,
        );
        expect(
          shortcutSectionForAction('new_chat'),
          ShortcutSection.conversation,
        );
        expect(shortcutSectionForAction('settings'), ShortcutSection.window);

        await tester.pumpWidget(
          _wrap(
            ShortcutsOverlay(
              controller: s.controller,
              onTriggerFindInChat: () {},
              onTriggerSearch: () {},
              onToggleSidebar: () {},
            ),
            textScale: 2.0,
          ),
        );
        await pumpFrames(tester, 6);
        expect(find.text('16 / 16'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          _wrap(
            SingleChildScrollView(
              child: ShortcutsSettingsView(controller: s.controller),
            ),
            textScale: 2.0,
          ),
        );
        await pumpFrames(tester, 6);
        expect(
          find.byKey(
            const ValueKey<String>('shortcuts_settings_section_filter'),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 84 Pillar 3: diagnostic log parser honors 24h clock and DiagnosticLogCard filters, searches, and exports',
    (tester) async {
      final l10n = BistreLocalizationController();
      expect(l10n.use24HourClock, isTrue);
      final parsed24 = parseDiagnosticLogReport(_kSampleLog, l10n);
      expect(parsed24.metadata['version'], '0.9.4');
      expect(parsed24.entries.length, 4);
      expect(parsed24.entries.first.timestamp, '14:08');
      expect(parsed24.entries[2].severity, DiagnosticLogSeverity.error);

      l10n.setClockFormat('12h');
      final parsed12 = parseDiagnosticLogReport(_kSampleLog, l10n);
      expect(parsed12.entries.first.timestamp, '2:08 PM');

      await withShell(tester, (s) async {
        s.gateway.on<String>('getDiagnosticLog', (_) => _kSampleCoreLog);
        await tester.pumpWidget(
          _wrap(
            SingleChildScrollView(
              child: DiagnosticLogCard(controller: s.controller),
            ),
          ),
        );
        await pumpFrames(tester, 4);
        await tester.tap(find.byKey(const Key('diagnostic_log_toggle_btn')));
        await pumpFrames(tester, 8);
        expect(find.byKey(const Key('diagnostic_log_filter')), findsOneWidget);
        expect(find.byKey(const Key('diagnostic_log_search')), findsOneWidget);
        expect(
          find.byKey(const Key('diagnostic_log_export_btn')),
          findsOneWidget,
        );
        expect(find.text('4 / 4'), findsOneWidget);

        final search = find.descendant(
          of: find.byKey(const Key('diagnostic_log_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(search, 'mcp');
        await pumpFrames(tester, 4);
        expect(find.text('1 / 4'), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Wave 84 Pillar 4: AboutSpecimenCard and StorageFootprintLedger across presets, HC, RTL, Vietnamese, 320dp 200%',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cases = <(BistreThemeData, String)>[
          (BistreThemeData.resolve(isDark: false, themeId: 'day'), 'en'),
          (BistreThemeData.resolve(isDark: true, themeId: 'deep_sepia'), 'vi'),
          (BistreThemeData.resolve(isDark: true, themeId: 'night'), 'ar'),
          (BistreThemeData.resolve(isDark: true, themeId: 'pure_black'), 'en'),
          (BistreThemeData.resolve(isDark: true, highContrast: true), 'ar'),
        ];

        for (final (theme, locale) in cases) {
          final l10n = BistreLocalizationController()..setLocale(locale);
          await tester.pumpWidget(
            _wrap(
              SingleChildScrollView(
                child: Column(
                  children: [
                    AboutSpecimenCard(controller: s.controller),
                    StorageFootprintLedger(
                      stats: s.controller.storageStats,
                      files: const <EngineStorageFileEntry>[],
                    ),
                  ],
                ),
              ),
              theme: theme,
              l10n: l10n,
              textScale: 2.0,
            ),
          );
          await pumpFrames(tester, 4);
          expect(find.byKey(const Key('about_specimen_card')), findsOneWidget);
          expect(
            find.text(l10n.t(L10nKey.settingsAboutTelemetryLocalOnly)),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      });
    },
  );
}
