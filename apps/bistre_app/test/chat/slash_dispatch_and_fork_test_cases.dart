import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/overlays/session_tree_overlay.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _composerEditable() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

void registerSlashDispatchAndForkTests() {
  testWidgets(
    'Send button executes bare slash commands locally and preserves path pass-through',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        Future<void> tapSend(String text) async {
          await t.enterText(_composerEditable(), text);
          await t.pump();
          await tapVisible(
            t,
            find.bySemanticsLabel(s.t(L10nKey.shellComposerSend)),
          );
        }

        final srcThread = s.controller.activeThread!.id;
        await tapSend('/compact');
        expect(gw.callsTo('compactThread').single.args['instructions'], isNull);
        expect(find.byType(ComposerTriggerMenu), findsNothing);

        await tapSend('/tree');
        expect(s.controller.sessionTreeOpen, isTrue);
        s.controller.closeSessionTree();
        await pumpFrames(t, 4);

        await tapSend('/rewind');
        expect(s.controller.rewindMenuOpen, isTrue);
        s.controller.closeRewindMenu();
        await pumpFrames(t, 4);

        final forkTarget = s.controller.visibleBranchNodes.last.id;
        await tapSend('/fork');
        expect(gw.callsTo('forkThread').single.args['nodeId'], forkTarget);

        await s.controller.selectThread(srcThread);
        await pumpFrames(t, 4);
        await tapSend('/summarize');
        expect(gw.callsTo('summarizeIntoNewChat').single.arg(0), srcThread);

        await s.controller.selectThread(srcThread);
        await pumpFrames(t, 4);
        await tapSend('/continue');
        expect(gw.callsTo('continueTurn'), hasLength(1));

        await tapSend('/clear');
        expect(s.controller.visibleBranchNodes, isEmpty);

        for (final guarded in const [
          '/fork',
          '/rewind',
          '/continue',
          '/summarize',
        ]) {
          await tapSend(guarded);
        }
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);

        await tapSend('/etc/hosts');
        expect(gw.callsTo('sendAndStreamReply'), hasLength(1));
      });
    },
  );

  testWidgets('SessionTreeOverlay fork button calls forkThread with node ID', (
    t,
  ) async {
    final gw = seedTripGateway();
    await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
      final srcThread = s.controller.activeThread!.id;
      final firstNodeId = s.controller.visibleBranchNodes.first.id;

      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/for');
      await t.pumpAndSettle();
      final menu = t.widget<ComposerTriggerMenu>(
        find.byType(ComposerTriggerMenu),
      );
      expect(menu.items.any((i) => i.token == '/fork'), isTrue);

      s.controller.openSessionTree();
      await pumpFrames(t, 6);
      expect(find.byType(SessionTreeOverlay), findsOneWidget);

      final forkButtons = find.descendant(
        of: find.byType(SessionTreeOverlay),
        matching: iconButtonByLabel(s.t(L10nKey.chatActionBranchNewChat)),
      );
      expect(forkButtons, findsWidgets);
      await tapVisible(t, forkButtons.first);

      expect(find.byType(SessionTreeOverlay), findsNothing);
      expect(gw.callsTo('forkThread').single.args['nodeId'], firstNodeId);
      expect(s.controller.activeThread!.id, isNot(srcThread));
    });
  });
}
