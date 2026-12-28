import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_font_picker_row.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show RecordingStubGateway, ShellLayout;
import '../support/test_helpers.dart';

Widget _buildRailHarness(String selected, {bool reduceMotion = false}) =>
    SizedBox(
      width: 240,
      child: SlidingRubricSelectionRail<String>(
        selected: selected,
        itemIds: const <String>['a', 'b', 'c'],
        reduceMotionOverride: reduceMotion,
        builder: (_, keyFor, gliding) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final id in const <String>['a', 'b', 'c'])
              SizedBox(
                key: keyFor(id),
                height: 44,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text('Item $id (${gliding ? 'g' : 's'})'),
                ),
              ),
          ],
        ),
      ),
    );

void main() {
  testWidgets(
    'SlidingRubricSelectionRail glides mid-flight and settles instantly under reduced motion',
    (tester) async {
      late StateSetter setRailState;
      var selected = 'a';
      var reduceMotion = false;
      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setRailState = setState;
            return _buildRailHarness(selected, reduceMotion: reduceMotion);
          },
        ),
        size: const Size(300, 200),
      );
      expect(find.byType(Transform), findsNothing);

      setRailState(() => selected = 'c');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      final glidingTransforms = tester
          .widgetList<Transform>(
            find.descendant(
              of: find.byType(SlidingRubricSelectionRail<String>),
              matching: find.byType(Transform),
            ),
          )
          .toList();
      expect(glidingTransforms, isNotEmpty);
      final dy = glidingTransforms.first.transform.getTranslation().y;
      expect(dy, greaterThan(0));
      expect(dy, lessThan(88));

      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(SlidingRubricSelectionRail<String>),
          matching: find.byType(Transform),
        ),
        findsNothing,
      );

      setRailState(() {
        selected = 'a';
        reduceMotion = true;
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        find.descendant(
          of: find.byType(SlidingRubricSelectionRail<String>),
          matching: find.byType(Transform),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'VSyncDisclosureChevron rotates in LTR, mirrors in RTL, and bypasses animation under reduced motion',
    (tester) async {
      await pumpFresh(
        tester,
        const VSyncDisclosureChevron(open: true),
        size: const Size(64, 64),
      );
      expect(
        tester.widget<AnimatedRotation>(find.byType(AnimatedRotation)).turns,
        0.25,
      );

      await pumpFresh(
        tester,
        const Directionality(
          textDirection: TextDirection.rtl,
          child: VSyncDisclosureChevron(open: true),
        ),
        size: const Size(64, 64),
      );
      expect(
        tester.widget<AnimatedRotation>(find.byType(AnimatedRotation)).turns,
        -0.25,
      );

      await pumpFresh(
        tester,
        const VSyncDisclosureChevron(open: true, vertical: true),
        size: const Size(64, 64),
      );
      expect(
        tester.widget<AnimatedRotation>(find.byType(AnimatedRotation)).turns,
        0.5,
      );

      await pumpFresh(
        tester,
        const VSyncDisclosureChevron(open: true, reduceMotionOverride: true),
        size: const Size(64, 64),
      );
      expect(find.byType(AnimatedRotation), findsNothing);
      expect(find.byType(Transform), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Settings workspace wires SlidingRubricSelectionRail and DisclosureReveal across Appearance and Providers',
    (tester) async {
      await withShell(tester, (s) async {
        await openSettingsTab(tester, s.controller, SettingsTab.appearance);
        expect(
          find.byType(SlidingRubricSelectionRail<SettingsTab>),
          findsOneWidget,
        );
        expect(find.byType(AppearanceFontPickerRow), findsNWidgets(2));
        expect(find.byType(VSyncDisclosureChevron), findsWidgets);

        final fontBtn = find.descendant(
          of: find.byType(AppearanceFontPickerRow).first,
          matching: find.byType(EngravedButton),
        );
        await tester.ensureVisible(fontBtn);
        await tester.tap(fontBtn);
        await tester.pumpAndSettle();
        final openFontDisclosures = tester
            .widgetList<DisclosureReveal>(
              find.descendant(
                of: find.byType(AppearanceFontPickerRow).first,
                matching: find.byType(DisclosureReveal),
              ),
            )
            .where((d) => d.open);
        expect(openFontDisclosures, isNotEmpty);

        await openSettingsTab(tester, s.controller, SettingsTab.providers);
        await tester.tap(find.text(s.controller.providers.first.name).first);
        await tester.pumpAndSettle();
        expect(find.byType(SlidingRubricSelectionRail<String>), findsNothing);
        expect(find.byType(DisclosureReveal), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Studio RunsDockPanel uses FolioSwitchTransition tab switching and DisclosureReveal collapsible sections',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Wave 17 Studio', updatedAtMs: 3000);
      gw.on<List<EngineAgentRun>>(
        'listAgentRuns',
        (_) => [
          EngineAgentRun(
            id: 'run-17',
            threadId: thread.id,
            rootNodeId: 'root-1',
            mode: 'act',
            status: EngineRunStatus.running,
            stepIndex: 1,
            maxSteps: 6,
            unattendedPolicy: 'ask',
            lastHeartbeatMs: 2000,
            costMicros: 5000,
            createdAtMs: 1000,
            updatedAtMs: 2000,
          ),
        ],
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(ctrl.dispose);

      await pumpFresh(
        tester,
        SizedBox(
          width: 340,
          height: 680,
          child: RunsDockPanel(controller: ctrl),
        ),
        size: const Size(360, 720),
      );
      expect(
        find.byWidgetPredicate((w) => w is BistreSegmentedControl),
        findsOneWidget,
      );
      expect(find.byType(VSyncDisclosureChevron), findsWidgets);
      expect(find.byType(DisclosureReveal), findsWidgets);
      expect(find.byType(FolioSwitchTransition), findsWidgets);

      final l10n = BistreLocalizations.of(
        tester.element(find.byType(RunsDockPanel)),
      );
      await tester.tap(find.text(l10n.t(L10nKey.studioTabFiles)));
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 17 Settings stays overflow-free on 320 dp phone 200% scale, Arabic RTL, Vietnamese, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          for (final tab in const <SettingsTab>[
            SettingsTab.appearance,
            SettingsTab.providers,
            SettingsTab.defaultModels,
          ]) {
            await openSettingsTab(tester, s.controller, tab);
            expect(tester.takeException(), isNull, reason: 'phone 320dp $tab');
          }
        },
        layout: ShellLayout.phone,
        scale: 2.0,
      );

      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, (s) async {
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          await openSettingsTab(tester, s.controller, SettingsTab.providers);
          expect(tester.takeException(), isNull);
        }, locale: locale);
      }

      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.id == 'night' || preset.id == 'oled',
          themeId: preset.id,
          highContrast: true,
        );
        await pumpFresh(
          tester,
          _buildRailHarness('b'),
          theme: theme,
          size: const Size(300, 200),
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
}
