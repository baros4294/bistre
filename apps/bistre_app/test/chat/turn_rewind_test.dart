import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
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

void main() {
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
          find.descendant(
            of: find.byType(TurnRewindOverlay),
            matching: iconButtonByLabel(s.t(L10nKey.shellClose)),
          ),
          findsOneWidget,
        );
        expect(find.text('Close settings'), findsNothing);
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindConflictWarning)), findsOneWidget);

        await tapVisible(t, _key('rewind_confirm_action'));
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
        await tapVisible(t, _key('rewind_scope_code'));
        await pumpFrames(t, 2);
        await tapVisible(t, _key('rewind_confirm_action'));
        await _settle(t);
        final second = gw.callsTo('executeRewind').last;
        expect(second.args['mode'], EngineRewindMode.codeOnly);
        expect(second.args['overwriteConflictPaths'], <String>['src/app.dart']);

        s.controller.openRewindMenu();
        await _settle(t);
        await tapVisible(t, _key('rewind_scope_conversation'));
        await pumpFrames(t, 2);
        await tapVisible(t, _key('rewind_confirm_action'));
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
        s.controller.openWorkbenchTab(WorkbenchTab.files);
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
        expect(
          find.descendant(
            of: find.byType(TurnRewindOverlay),
            matching: _btn(s.t(L10nKey.shellClose)),
          ),
          findsOneWidget,
        );
        expect(find.text('Close settings'), findsNothing);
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

  testWidgets(
    'preview failure shows inline error banner, disables restore actions, and recovers on Retry',
    (t) async {
      var failPreview = true;
      final gw = _seedRewindGateway()
        ..on<EngineRewindPreview>('previewRewind', (_) {
          if (failPreview) {
            throw StateError(
              'diag.io.permission_denied:reason=Workspace index unavailable',
            );
          }
          return _samplePreview();
        });
      await openChatShell(t, gw, (s) async {
        s.controller.openRewindMenu();
        await _settle(t);

        expect(find.byType(TurnRewindOverlay), findsOneWidget);
        expect(_key('rewind_preview_error'), findsOneWidget);
        expect(_key('rewind_preview_error_copy'), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindPreviewError)), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindNoFileChanges)), findsNothing);
        expect(s.controller.lastDiagnosticKey, isNull);

        expect(
          t.widget<EngravedButton>(_key('rewind_confirm_action')).onPressed,
          isNull,
        );
        expect(
          t.widget<BistreInteractive>(_key('rewind_scope_code')).onTap,
          isNull,
        );

        failPreview = false;
        await tapVisible(t, _key('rewind_preview_retry'));
        await _settle(t);

        expect(_key('rewind_preview_error'), findsNothing);
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(
          t.widget<EngravedButton>(_key('rewind_confirm_action')).onPressed,
          isNotNull,
        );
      });
    },
  );

  testWidgets(
    'execute failure keeps TurnRewindOverlay open with inline banner and Retry recovers',
    (t) async {
      var failExecute = true;
      final gw = _seedRewindGateway()
        ..on<EngineRewindResult>('executeRewind', (c) {
          if (failExecute) {
            throw StateError(
              'diag.io.permission_denied:reason=File is locked by another process',
            );
          }
          return EngineRewindResult(
            restoredFiles: const <String>['src/app.dart'],
            conversationRewound: c.args['mode'] != EngineRewindMode.codeOnly,
          );
        });
      await openChatShell(t, gw, (s) async {
        s.controller.openRewindMenu();
        await _settle(t);

        await tapVisible(t, _key('rewind_confirm_action'));
        await _settle(t);

        expect(find.byType(TurnRewindOverlay), findsOneWidget);
        expect(_key('rewind_execute_error'), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindExecuteError)), findsOneWidget);
        expect(_key('rewind_submitting_indicator'), findsNothing);
        expect(s.controller.lastDiagnosticKey, isNull);
        expect(
          t.widget<EngravedButton>(_key('rewind_confirm_action')).onPressed,
          isNotNull,
        );

        failExecute = false;
        await tapVisible(t, _key('rewind_execute_retry'));
        await _settle(t);

        expect(find.byType(TurnRewindOverlay), findsNothing);
        expect(gw.callsTo('executeRewind'), hasLength(2));
      });
    },
  );

  testWidgets(
    'pending preview and execute show FolioProgressBar states and block duplicate submissions',
    (t) async {
      final previewGate = Completer<EngineRewindPreview>();
      final executeGate = Completer<EngineRewindResult>();
      final gw = _seedRewindGateway()
        ..on<EngineRewindPreview>('previewRewind', (_) => previewGate.future)
        ..on<EngineRewindResult>('executeRewind', (_) => executeGate.future);
      await openChatShell(t, gw, (s) async {
        s.controller.openRewindMenu();
        await pumpFrames(t, 4);

        expect(_key('rewind_preview_loading'), findsOneWidget);
        expect(find.byType(FolioProgressBar), findsOneWidget);
        expect(find.text(s.t(L10nKey.rewindPreviewLoading)), findsOneWidget);
        expect(
          t.getSize(_key('rewind_preview_loading')).height,
          greaterThanOrEqualTo(72),
        );
        expect(
          t.widget<EngravedButton>(_key('rewind_confirm_action')).onPressed,
          isNull,
        );

        previewGate.complete(_samplePreview());
        await _settle(t);
        expect(_key('rewind_preview_loading'), findsNothing);

        await tapVisible(t, _key('rewind_confirm_action'));
        await pumpFrames(t);
        expect(_key('rewind_submitting_indicator'), findsOneWidget);
        expect(find.byType(FolioProgressBar), findsOneWidget);
        expect(
          t.widget<EngravedButton>(_key('rewind_confirm_action')).onPressed,
          isNull,
        );

        await t.tap(_key('rewind_confirm_action'), warnIfMissed: false);
        await pumpFrames(t, 2);
        expect(gw.callsTo('executeRewind'), hasLength(1));

        executeGate.complete(
          const EngineRewindResult(
            restoredFiles: <String>['src/app.dart'],
            conversationRewound: true,
          ),
        );
        await _settle(t);
        expect(find.byType(TurnRewindOverlay), findsNothing);
      });
    },
  );

  testWidgets(
    'desktop split-pane shows 20-turn rail beside diff cards with independent scrolling',
    (t) async {
      final gw = _seedManyTurnsGateway(20);
      await withShell(t, gw: gw, (s) async {
        await s.controller.selectThread(gw.threads.first.id);
        await pumpFrames(t, 6);
        s.controller.openRewindMenu();
        await _settle(t);

        final railRect = t.getRect(_key('rewind_turn_rail'));
        final diffRect = t.getRect(_key('rewind_diff_pane'));
        expect(railRect.right, lessThan(diffRect.left));
        expect(find.byType(ToolDiffViewer), findsOneWidget);

        await t.drag(_key('rewind_turn_rail'), const Offset(0, -300));
        await pumpFrames(t, 4);
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'phone layout renders 20 turns single-column without overflow and keeps both panes scrollable',
    (t) async {
      final gw = _seedManyTurnsGateway(20);
      await withShell(t, gw: gw, layout: ShellLayout.phone, (s) async {
        await s.controller.selectThread(gw.threads.first.id);
        await pumpFrames(t, 6);
        s.controller.openRewindMenu();
        await _settle(t);

        expect(_key('workbench_narrow_rail_toggle'), findsOneWidget);
        await tapVisible(t, _key('workbench_narrow_rail_toggle'));
        await pumpFrames(t, 4);

        final railRect = t.getRect(_key('rewind_turn_rail'));
        final diffRect = t.getRect(_key('rewind_diff_pane'));
        expect(railRect.bottom, lessThan(diffRect.top));
        expect(
          find.descendant(
            of: find.byType(TurnRewindOverlay),
            matching: find.byWidgetPredicate(
              (w) => w is FolioDivider && w.vertical,
            ),
          ),
          findsNothing,
        );
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(t.takeException(), isNull);

        await t.drag(_key('rewind_turn_rail'), const Offset(0, -120));
        await pumpFrames(t);
        await t.drag(_key('rewind_diff_pane'), const Offset(0, -120));
        await pumpFrames(t);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'single-turn rewind collapses turn into header, supports 100+ file fuzzy search and split toggle',
    (t) async {
      final files = List<EngineRewindFilePreview>.generate(
        105,
        (i) => EngineRewindFilePreview(
          filePath: 'crates/pkg/src/mod_$i.rs',
          action: EngineRewindFileAction.restore,
          diffText:
              '--- a/crates/pkg/src/mod_$i.rs\n+++ b/crates/pkg/src/mod_$i.rs\n@@ -1 +1 @@\n-old_$i\n+new_$i\n',
        ),
        growable: false,
      );
      final gw = seedTripGateway()
        ..on<EngineRewindPreview>(
          'previewRewind',
          (_) => EngineRewindPreview(files: files),
        );
      await withShell(t, gw: gw, (s) async {
        await s.controller.selectThread(gw.threads.first.id);
        await pumpFrames(t, 6);
        s.controller.openRewindMenu();
        await _settle(t);

        expect(_key('rewind_collapsed_turn_pill'), findsOneWidget);
        expect(_key('rewind_turn_rail'), findsNothing);
        expect(_key('rewind_file_search'), findsOneWidget);

        await t.enterText(_key('rewind_file_search'), 'mod_99');
        await pumpFrames(t, 4);
        expect(find.text('mod_99.rs'), findsOneWidget);
        await t.testTextInput.receiveAction(TextInputAction.done);
        await _settle(t);
        expect(find.textContaining('new_99'), findsOneWidget);

        await tapVisible(t, _key('tool_diff_mode_toggle'));
        await _settle(t);
        expect(find.text(s.t(L10nKey.toolDiffOriginal)), findsOneWidget);
        expect(find.text(s.t(L10nKey.toolDiffModified)), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'single-turn header metadata is non-interactive and footer uses noun-only segmented scopes',
    (t) async {
      final gw = seedTripGateway()
        ..on<EngineRewindPreview>('previewRewind', (_) => _samplePreview());
      await withShell(t, gw: gw, (s) async {
        await s.controller.selectThread(gw.threads.first.id);
        await pumpFrames(t, 6);
        s.controller.openRewindMenu();
        await _settle(t);

        final pill = _key('rewind_collapsed_turn_pill');
        expect(pill, findsOneWidget);
        expect(t.widget(pill), isA<Semantics>());
        expect(
          find.ancestor(of: pill, matching: find.byType(BistreInteractive)),
          findsNothing,
        );
        expect(
          find.descendant(of: pill, matching: find.byType(BistreInteractive)),
          findsNothing,
        );
        final sem = t.getSemantics(pill);
        expect(sem.flagsCollection.isButton, isFalse);
        expect(
          find.descendant(
            of: _key('workbench_header_meta'),
            matching: find.text('\u00B7'),
          ),
          findsOneWidget,
        );

        final seg = _key('rewind_scope_segmented');
        expect(seg, findsOneWidget);
        expect(
          find.byType(BistreSegmentedControl<EngineRewindMode>),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: seg,
            matching: find.text(s.t(L10nKey.rewindScopeConversation)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: seg,
            matching: find.text(s.t(L10nKey.rewindScopeCode)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: seg,
            matching: find.text(s.t(L10nKey.rewindScopeBoth)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: seg,
            matching: find.text(s.t(L10nKey.rewindRestoreBoth)),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: _key('rewind_confirm_action'),
            matching: find.text(s.t(L10nKey.rewindRestoreBoth)),
          ),
          findsOneWidget,
        );
      });
    },
  );

  registerTurnRewindPerfTests(_seedRewindGateway);
}

EngineRewindPreview _samplePreview() => const EngineRewindPreview(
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
      diffText: '--- a/src/extra.dart\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-x\n',
    ),
  ],
);

RecordingStubGateway _seedManyTurnsGateway(int count) {
  final nodes = <EngineNode>[];
  String? parentId;
  for (var i = 1; i <= count; i++) {
    final uId = 'u-$i', aId = 'a-$i';
    nodes.add(
      EngineNode(
        id: uId,
        threadId: 'thread-1',
        parentId: parentId,
        role: 'user',
        content: 'Refactor turn $i across auth store and router',
        createdAtMs: i * 2000,
      ),
    );
    nodes.add(
      EngineNode(
        id: aId,
        threadId: 'thread-1',
        parentId: uId,
        role: 'assistant',
        content: 'Applied turn $i changes.',
        createdAtMs: i * 2000 + 1000,
      ),
    );
    parentId = aId;
  }
  return _seedRewindGateway()..on<List<EngineNode>>('listNodes', (_) => nodes);
}

RecordingStubGateway _seedRewindGateway() => seedTripGateway(twoTurns: true)
  ..on<EngineRewindPreview>('previewRewind', (_) => _samplePreview())
  ..on<EngineRewindResult>(
    'executeRewind',
    (c) => EngineRewindResult(
      restoredFiles: const <String>['src/app.dart', 'src/extra.dart'],
      conversationRewound: c.args['mode'] != EngineRewindMode.codeOnly,
    ),
  );
