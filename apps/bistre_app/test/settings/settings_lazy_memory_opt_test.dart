import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/shared/settings_master_detail.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_ledger.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'SettingsExpandableSection childBuilder skips building while collapsed and unmounts on collapse',
    (t) async {
      var builds = 0;
      var expanded = false;

      Widget buildHarness(StateSetter setState) => SettingsExpandableSection(
        label: 'Advanced',
        expanded: expanded,
        onToggle: () => setState(() => expanded = !expanded),
        childBuilder: (_) {
          builds++;
          return const InkText.label('Lazy Section Content');
        },
      );

      await pumpFresh(
        t,
        StatefulBuilder(builder: (_, setState) => buildHarness(setState)),
        size: const Size(640, 320),
      );

      expect(builds, 0);
      expect(find.text('Lazy Section Content'), findsNothing);

      await t.tap(find.text('Advanced'));
      await t.pumpAndSettle();
      expect(builds, greaterThanOrEqualTo(1));
      expect(find.text('Lazy Section Content'), findsOneWidget);

      await t.tap(find.text('Advanced'));
      await t.pumpAndSettle();
      expect(find.text('Lazy Section Content'), findsNothing);

      final buildsAfterCollapse = builds;
      await t.pump();
      expect(builds, buildsAfterCollapse);
    },
  );

  testWidgets(
    'DiagnosticLogCard mounts ledger and search controls only while expanded',
    (t) async {
      final (gw, _) = wireOtaLogGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_diag_lazy_test');

      final l10n = await pumpFresh(
        t,
        SingleChildScrollView(child: DiagnosticLogCard(controller: ctrl)),
        size: const Size(720, 640),
      );

      // Collapsed by default: no ledger or search input allocated.
      expect(find.byType(DiagnosticLogLedger), findsNothing);
      expect(find.byType(QuillInput), findsNothing);

      // Expand the app log card.
      await t.tap(find.text(l10n.t(L10nKey.settingsStorageAppLogShow)));
      await t.pumpAndSettle();
      expect(find.byType(DiagnosticLogLedger), findsOneWidget);
      expect(find.byType(QuillInput), findsOneWidget);

      // Collapse the app log card and verify ledger + search input unmount.
      await t.tap(find.text(l10n.t(L10nKey.settingsStorageAppLogHide)));
      await t.pumpAndSettle();
      expect(find.byType(DiagnosticLogLedger), findsNothing);
      expect(find.byType(QuillInput), findsNothing);
    },
  );

  testWidgets(
    'Settings narrowed store bindings ignore streaming feed and sidebarRun ticks',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_settings_narrow');

      var settingsTicks = 0;
      var prefsTicks = 0;
      var panesTicks = 0;
      void onSettings() => settingsTicks++;
      void onPrefs() => prefsTicks++;
      void onPanes() => panesTicks++;

      ctrl.stores.settings.addListener(onSettings);
      ctrl.prefs.addListener(onPrefs);
      ctrl.stores.panes.addListener(onPanes);
      addTearDown(() {
        ctrl.stores.settings.removeListener(onSettings);
        ctrl.prefs.removeListener(onPrefs);
        ctrl.stores.panes.removeListener(onPanes);
      });

      // High-frequency streaming updates must not wake Settings listeners.
      for (var i = 0; i < 30; i++) {
        ctrl.session.notifyFeed();
        ctrl.session.notifySidebarRun();
        ctrl.session.notifyComposer();
      }

      expect(settingsTicks, 0);
      expect(prefsTicks, 0);
      expect(panesTicks, 0);

      // Targeted settings mutations still wake the right listeners.
      ctrl.prefs.notify();
      expect(settingsTicks, greaterThan(0));
      expect(prefsTicks, greaterThan(0));
      expect(panesTicks, greaterThan(0));
    },
  );
}
