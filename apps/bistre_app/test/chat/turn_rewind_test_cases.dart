import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _key(String k) => find.byKey(ValueKey<String>(k));
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);

void registerTurnRewindTests() {
  testWidgets(
    'slash /rewind and double-Esc open TurnRewindOverlay with diff preview and modes',
    (t) async {
      final gw = _seedRewindGateway();
      await openChatShell(t, gw, (s) async {
        final input = find.byType(EditableText).first;
        await t.tap(input);
        await pumpFrames(t);
        await t.enterText(input, '/rewind');
        await pumpFrames(t, 4);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await _settle(t);

        expect(find.byType(TurnRewindOverlay), findsOneWidget);
        expect(find.byType(ToolDiffViewer), findsNWidgets(2));
        expect(find.text(s.t(L10nKey.rewindConflictWarning)), findsOneWidget);

        await tapVisible(t, _key('rewind_action_both'));
        await _settle(t);
        final first = gw.callsTo('executeRewind').single;
        expect(first.args['mode'], EngineRewindMode.codeAndConversation);
        expect(first.args['skipPaths'], <String>['src/app.dart']);
        expect(find.byType(TurnRewindOverlay), findsNothing);

        await t.tap(input);
        await pumpFrames(t);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(t, 2);
        expect(find.byType(TurnRewindOverlay), findsNothing);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settle(t);
        expect(find.byType(TurnRewindOverlay), findsOneWidget);

        await tapVisible(t, _btn(s.t(L10nKey.rewindConflictOverwrite)));
        await tapVisible(t, _key('rewind_action_code_only'));
        await _settle(t);
        final second = gw.callsTo('executeRewind').last;
        expect(second.args['mode'], EngineRewindMode.codeOnly);
        expect(second.args['overwriteConflictPaths'], <String>['src/app.dart']);

        s.controller.openRewindMenu();
        await _settle(t);
        await tapVisible(t, _key('rewind_action_conversation_only'));
        await _settle(t);
        final third = gw.callsTo('executeRewind').last;
        expect(third.args['mode'], EngineRewindMode.conversationOnly);
      });
    },
  );
}

RecordingStubGateway _seedRewindGateway() => seedTripGateway(twoTurns: true)
  ..on<EngineRewindPreview>(
    'previewRewind',
    (_) => const EngineRewindPreview(
      files: <EngineRewindFilePreview>[
        EngineRewindFilePreview(
          filePath: 'src/app.dart',
          action: EngineRewindFileAction.restore,
          diffText: '--- a/src/app.dart\n+++ b/src/app.dart\n@@ -1,1 +1,1 @@\n-new\n+old\n',
          hasExternalConflict: true,
        ),
        EngineRewindFilePreview(
          filePath: 'src/extra.dart',
          action: EngineRewindFileAction.delete,
          diffText:
              '--- a/src/extra.dart\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-x\n',
        ),
      ],
    ),
  )
  ..on<EngineRewindResult>(
    'executeRewind',
    (c) => EngineRewindResult(
      restoredFiles: const <String>['src/app.dart', 'src/extra.dart'],
      conversationRewound: c.args['mode'] != EngineRewindMode.codeOnly,
    ),
  );
