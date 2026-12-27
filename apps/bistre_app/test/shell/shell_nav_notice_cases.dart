import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Finder _txt(String s) => find.text(s);

Future<void> _navVis(WidgetTester t, ShellHarness s, String v) => pumpAct(
  t,
  () => s.controller.applySettingMutation(
    EngineSettingMutation.textValue('message_nav_visibility', v),
  ),
);

void registerShellNoticeActionTests() {
  testWidgets(
    'ComposerNotice renders declarative Reconnect, Review run, Settings, and Retry actions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Notice Actions');
      final userNode = gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'Hello',
      );
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        Future<void> tapFixFor(
          String? tid,
          String diagKey,
          L10nKey buttonKey,
        ) async {
          ctrl.session.setDiagnosticFor(tid, diagKey);
          ctrl.notify();
          await t.pump();
          final btn = find.descendant(
            of: find.byType(ComposerNotice),
            matching: find.widgetWithText(EngravedButton, s.t(buttonKey)),
          );
          expect(btn, findsOneWidget);
          await t.tap(btn);
          await t.pump();
        }

        await tapFixFor(
          null,
          'diag.daemon.disconnected',
          L10nKey.chatFixReconnect,
        );
        await tapFixFor(
          null,
          'diag.daemon.unavailable',
          L10nKey.chatFixReconnect,
        );
        expect(gw.callsTo('reconnectEventStream'), hasLength(2));

        await tapFixFor(
          null,
          'diag.run.indeterminate_halt',
          L10nKey.chatFixReviewRun,
        );
        expect(ctrl.studioPaneOpen, isTrue);

        for (final key in const <String>[
          'diag.provider.body_invalid',
          'diag.provider.headers_invalid',
        ]) {
          await tapFixFor(null, key, L10nKey.settingsTabProviders);
          expect(ctrl.settingsOpen, isTrue);
          expect(ctrl.settingsTab, SettingsTab.providers);
          ctrl.closeSettings();
          await t.pump();
        }

        await tapFixFor(
          null,
          'diag.wallet.check_unavailable',
          L10nKey.chatFixSpendingLimit,
        );
        expect(ctrl.settingsTab, SettingsTab.trust);
        ctrl.closeSettings();
        await t.pump();

        for (final key in const <String>[
          'diag.network.captive_portal',
          'diag.storage.io_error',
        ]) {
          final before = gw.callsTo('regenerateReply').length;
          await tapFixFor(thread.id, key, L10nKey.chatActionRegenerate);
          expect(gw.callsTo('regenerateReply').length, before + 1);
          expect(
            gw.callsTo('regenerateReply').last.args['userNodeId'],
            userNode.id,
          );
          ctrl.session.clearPendingRunStart(thread.id);
          ctrl.notify();
          await t.pump();
        }
      });
    },
  );
}

void registerShellNavRailTests() {
  testWidgets(
    'MessageNavRail popover stays inside viewport, hides tool steps, jumps, and auto-hides',
    (t) async {
      for (final (sz, lc, sc) in const [
        (Size(360, 800), 'en', 1.0),
        (Size(320, 640), 'en', 1.0),
        (Size(360, 800), 'ar', 1.0),
        (Size(360, 800), 'en', 2.0),
      ]) {
        final (gw, _) = seedToolTurnGateway();
        await withShell(
          t,
          layout: ShellLayout.phone,
          locale: lc,
          scale: sc,
          gw: gw,
          (s) async {
            t.view.physicalSize = sz;
            await _navVis(t, s, 'always');
            await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatNavMap)));
            final count = lc == 'ar' ? s.l10n.isolateLtr('(2/2)') : '(2/2)';
            final hdr = '${s.t(L10nKey.chatNavMap)} $count';
            const gh = 'GitHub - baros4294/bistre';
            expect(_txt(hdr), findsOne);
            expect(find.textContaining(gh), findsNothing);
            expect(_txt(s.t(L10nKey.chatEmptyIntro)), findsNothing);
            final box = find.ancestor(
              of: _txt(hdr),
              matching: find.byType(ConstrainedBox),
            );
            final r = t.getRect(box.first);
            expect(r.left, greaterThanOrEqualTo(0));
            expect(r.right, lessThanOrEqualTo(sz.width));
            expect(r.top, greaterThanOrEqualTo(0));
            expect(r.bottom, lessThanOrEqualTo(sz.height));
            expect(t.takeException(), isNull);
          },
        );
      }
      final (_, nodes) = seedToolTurnGateway('t1');
      int? jumped;
      final rail = buildNavRail(nodes, (i) => jumped = i);
      final l10n = await pumpFresh(t, rail, settle: true);
      await tapVisible(t, iconButtonByLabel(l10n.t(L10nKey.chatNavMap)));
      await tapVisible(
        t,
        find.textContaining('Bistre is a local-first AI client.'),
      );
      expect(jumped, 3);
      final gwLong = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(
        gwLong,
        title: 'Long thread',
        messages: 16,
        updatedAtMs: 2000,
        body: (i) =>
            'Turn $i with enough text to fill vertical viewport space.\nSecond line of turn $i.',
      );
      await withShell(t, gw: gwLong, (s) async {
        bool vis() => isNavRailVisible(t);
        Future<void> ms(int d) => t.pump(Duration(milliseconds: d));
        Future<void> drag(double dy) async {
          await t.drag(find.bySubtype<CustomScrollView>(), Offset(0, dy));
          await t.pump();
          await ms(250);
        }

        await _navVis(t, s, 'while_scrolling');
        expect(vis(), isFalse);
        await drag(260);
        expect(vis(), isTrue);
        await ms(4600);
        expect(vis(), isTrue);
        await ms(800);
        expect(vis(), isFalse);
        await drag(-140);
        expect(vis(), isTrue);
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(t.getCenter(find.byType(MessageNavRail)));
        await ms(6000);
        expect(vis(), isTrue);
        await mouse.moveTo(const Offset(10, 10));
        await ms(4800);
        expect(vis(), isTrue);
        await ms(700);
        expect(vis(), isFalse);
        await _navVis(t, s, 'hidden');
        await t.drag(find.bySubtype<CustomScrollView>(), const Offset(0, 180));
        await ms(300);
        expect(vis(), isFalse);
      });
    },
  );
}
