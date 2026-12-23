import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'turn_rewind_perf_cases.dart';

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
        expect(
          find.byType(ToolDiffViewer, skipOffstage: false),
          findsNWidgets(2),
        );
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

  testWidgets(
    'ChatFilesTab Rewind button opens diff confirmation sheet instead of immediate rewind',
    (t) async {
      final gw = seedTripGateway(twoTurns: true)
        ..on<EngineRewindPreview>(
          'previewRewind',
          (_) => const EngineRewindPreview(
            files: <EngineRewindFilePreview>[
              EngineRewindFilePreview(
                filePath: 'src/app.dart',
                action: EngineRewindFileAction.restore,
                diffText: '--- a/src/app.dart\n+++ b/src/app.dart\n@@ -1 +1 @@\n-new\n+old\n',
              ),
            ],
          ),
        )
        ..on<EngineRewindResult>(
          'executeRewind',
          (_) =>
              const EngineRewindResult(restoredFiles: <String>['src/app.dart']),
        )
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => const <EngineCheckpoint>[
            EngineCheckpoint(
              id: 'cp-42',
              threadId: 'thread-1',
              filePath: 'src/app.dart',
              preHashBlake3: 'aaa',
              postHashBlake3: 'bbb',
              createdAtMs: 100,
              preImageBytes: 12,
            ),
          ],
        );
      await withShell(t, gw: gw, (s) async {
        await s.controller.selectThread(gw.threads.first.id);
        await s.controller.refreshCheckpoints();
        s.controller.toggleStudioPane();
        await pumpFrames(t, 12);
        expect(find.byType(ChatFilesTab), findsOneWidget);
        final btn = find
            .widgetWithText(EngravedButton, s.t(L10nKey.toolRewind))
            .first;
        await t.ensureVisible(btn);
        await t.tap(btn);
        await pumpFrames(t, 8);
        expect(gw.callsTo('rewindCheckpoint'), isEmpty);
        expect(gw.callsTo('executeRewind'), isEmpty);
        expect(find.byType(TurnRewindOverlay), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindCheckpointTitle)), findsOneWidget);
        await t.tap(
          find.byKey(const ValueKey<String>('rewind_confirm_code_only')),
        );
        await pumpFrames(t, 8);
        final call = gw.callsTo('executeRewind').single;
        expect(call.args['mode'], EngineRewindMode.codeOnly);
        expect(
          (call.args['target']! as EngineRewindTarget).checkpointId,
          'cp-42',
        );
      });
    },
  );

  testWidgets(
    'slash /diff opens Studio Files filtered to edited files and toggles inline ToolDiffViewer',
    (t) async {
      final gw = seedTripGateway(twoTurns: true)
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => const <EngineCheckpoint>[
            EngineCheckpoint(
              id: 'cp-created',
              threadId: 'thread-1',
              filePath: 'src/new.dart',
              preHashBlake3: kAbsentFileDigest,
              postHashBlake3: 'bbb',
              createdAtMs: 100,
            ),
            EngineCheckpoint(
              id: 'cp-edited',
              threadId: 'thread-1',
              filePath: 'src/app.dart',
              preHashBlake3: 'aaa',
              postHashBlake3: 'ccc',
              createdAtMs: 200,
              preImageBytes: 12,
            ),
          ],
        )
        ..on<String?>(
          'getCheckpointDiff',
          (c) => c.named['checkpointId'] == 'cp-edited'
              ? '--- a/src/app.dart\n+++ b/src/app.dart\n@@ -1,1 +1,2 @@\n-oldLine\n+newLine1\n+newLine2\n'
              : null,
        );
      await openChatShell(t, gw, (s) async {
        s.controller.threadStore.workspaceRootPath = '/tmp/ws';
        final input = find.byType(EditableText).first;
        await t.tap(input);
        await pumpFrames(t);
        await t.enterText(input, '/diff');
        await pumpFrames(t, 4);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(t, 12);

        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
        expect(s.controller.studioPaneOpen, isTrue);
        expect(s.controller.studioFilesFilter, 'edited');
        expect(find.byType(ChatFilesTab), findsOneWidget);
        expect(find.text('src/app.dart'), findsOneWidget);
        expect(find.text('src/new.dart'), findsNothing);
        expect(
          find.text(s.t(L10nKey.toolDiffAdded, {'count': 2})),
          findsOneWidget,
        );
        expect(
          find.text(s.t(L10nKey.toolDiffRemoved, {'count': 1})),
          findsOneWidget,
        );

        final toggle = _key('checkpoint_diff_toggle_cp-edited');
        expect(toggle, findsOneWidget);
        expect(find.byType(ToolDiffViewer), findsNothing);
        await tapVisible(t, toggle);
        await pumpFrames(t, 6);
        expect(find.byType(ToolDiffViewer), findsOneWidget);
      });
    },
  );

  registerTurnRewindPerfTests(_seedRewindGateway);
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
