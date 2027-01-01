import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/recording_stub_gateway.dart';
import 'support/test_helpers.dart';

Future<(RecordingStubGateway, FolioController, EngineThread, EngineNode)>
_bootBranchController() async {
  final gw = RecordingStubGateway();
  final thread = gw.seedThread(title: 'Todo Branch');
  final leaf = gw.seedNode(
    threadId: thread.id,
    role: 'assistant',
    content: 'Ready',
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.lifecycleController.bootstrap('memory');
  await ctrl.threadController.selectThread(thread.id);
  return (gw, ctrl, thread, leaf);
}

void main() {
  setUpAll(() async {
    await LazyFontGate.arabic.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
    await LazyFontGate.math.ensureLoaded();
  });

  test('EngineTodoItemRecord decodes JSON payloads matching Rust protocol', () {
    final rec = EngineTodoItemRecord.fromJson(const <String, Object?>{
      'id': 'todo-1',
      'thread_id': 'thread-1',
      'title': 'Bind todo RPCs',
      'details': 'Wire create/update/delete',
      'status': 'completed',
      'priority': 2,
      'position': 4,
      'created_at_node_id': 'n-1',
      'completed_at_node_id': 'n-2',
      'proof_links': <Object?>[
        <String, Object?>{
          'kind': 'file',
          'target': 'lib/bridge/frb_thread_rpc_mixin.dart',
          'label': 'FRB mixin',
        },
      ],
      'created_at_ms': 1000,
      'updated_at_ms': 2000,
    });
    expect(rec.id, 'todo-1');
    expect(rec.threadId, 'thread-1');
    expect(rec.title, 'Bind todo RPCs');
    expect(rec.details, 'Wire create/update/delete');
    expect(rec.isCompleted, isTrue);
    expect(rec.priority, 2);
    expect(rec.position, 4);
    expect(rec.createdAtNodeId, 'n-1');
    expect(rec.completedAtNodeId, 'n-2');
    expect(rec.proofLinks, hasLength(1));
    expect(rec.proofLinks.first.kind, 'file');
    expect(rec.proofLinks.first.displayLabel, 'FRB mixin');
    expect(rec.createdAtMs, 1000);
    expect(rec.updatedAtMs, 2000);
  });

  test(
    'createTodo anchors to active leaf node then reconciles engine id',
    () async {
      final (gw, ctrl, _, leaf) = await _bootBranchController();
      addTearDown(ctrl.dispose);

      gw.gate('createTodo');
      final future = ctrl.threadBranchController.createTodo('Write migration');
      expect(ctrl.threadStore.activeTodos, hasLength(1));
      expect(ctrl.threadStore.activeTodos.first.title, 'Write migration');
      expect(ctrl.threadStore.activeTodos.first.createdAtNodeId, leaf.id);

      gw.release('createTodo');
      final created = await future;
      expect(created, isNotNull);
      expect(ctrl.threadStore.activeTodos, hasLength(1));
      expect(ctrl.threadStore.activeTodos.first.id, created!.id);
      expect(ctrl.threadStore.activeTodos.first.createdAtNodeId, leaf.id);
      final call = gw.callsTo('createTodo').single;
      expect(call.named['createdAtNodeId'], leaf.id);
    },
  );

  test(
    'toggleTodoStatus anchors completion on complete, clears on reopen',
    () async {
      final (gw, ctrl, _, leaf) = await _bootBranchController();
      addTearDown(ctrl.dispose);

      final created = await ctrl.threadBranchController.createTodo(
        'Verify proofs',
      );
      expect(created, isNotNull);

      final completed = await ctrl.threadBranchController.toggleTodoStatus(
        created!.id,
      );
      expect(completed?.isCompleted, isTrue);
      expect(completed?.completedAtNodeId, leaf.id);
      expect(ctrl.threadStore.activeTodos.single.completedAtNodeId, leaf.id);

      final reopened = await ctrl.threadBranchController.toggleTodoStatus(
        created.id,
      );
      expect(reopened?.isPending, isTrue);
      expect(reopened?.completedAtNodeId, isNull);
      expect(ctrl.threadStore.activeTodos.single.completedAtNodeId, isNull);
      expect(gw.callsTo('updateTodo'), hasLength(2));
    },
  );

  test('updateTodo title edit preserves completedAtNodeId anchor', () async {
    final (gw, ctrl, _, leaf) = await _bootBranchController();
    addTearDown(ctrl.dispose);

    final created = await ctrl.threadBranchController.createTodo('Old title');
    await ctrl.threadBranchController.toggleTodoStatus(created!.id);
    expect(ctrl.threadStore.activeTodos.single.completedAtNodeId, leaf.id);

    final renamed = await ctrl.threadBranchController.updateTodo(
      created.id,
      title: 'Renamed title',
    );
    expect(renamed?.title, 'Renamed title');
    expect(renamed?.completedAtNodeId, leaf.id);
    expect(ctrl.threadStore.activeTodos.single.completedAtNodeId, leaf.id);
    expect(gw.callsTo('updateTodo').last.named['completedAtNodeId'], isNull);
  });

  test('failed todo mutations roll back activeTodos cleanly', () async {
    final (gw, ctrl, _, _) = await _bootBranchController();
    addTearDown(ctrl.dispose);

    final created = await ctrl.threadBranchController.createTodo('Keep intact');
    expect(ctrl.threadStore.activeTodos, hasLength(1));

    gw.on<EngineTodoItemRecord>('updateTodo', (_) {
      throw StateError('diag.storage.io: disk_full');
    });
    final failedUpdate = await ctrl.threadBranchController.toggleTodoStatus(
      created!.id,
    );
    expect(failedUpdate, isNull);
    expect(ctrl.threadStore.activeTodos.single.isPending, isTrue);

    gw.on<bool>('deleteTodo', (_) {
      throw StateError('diag.storage.io: disk_full');
    });
    final failedDelete = await ctrl.threadBranchController.deleteTodo(
      created.id,
    );
    expect(failedDelete, isFalse);
    expect(ctrl.threadStore.activeTodos, hasLength(1));
    expect(ctrl.threadStore.activeTodos.single.id, created.id);
  });

  test('stale branch switch ignores late todo mutation response', () async {
    final gw = RecordingStubGateway();
    final threadA = gw.seedThread(title: 'Branch A');
    final threadB = gw.seedThread(title: 'Branch B');
    gw.seedNode(threadId: threadA.id, role: 'assistant', content: 'A');
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('memory');
    await ctrl.threadController.selectThread(threadA.id);

    gw.gate('createTodo');
    final pendingCreate = ctrl.threadBranchController.createTodo('Stale task');
    expect(ctrl.threadStore.activeTodos, hasLength(1));

    await ctrl.threadController.selectThread(threadB.id);
    expect(ctrl.threadStore.activeTodos, isEmpty);

    gw.release('createTodo');
    await pendingCreate;
    expect(ctrl.threadStore.activeTodos, isEmpty);
  });

  test('dispatchTodoProofLink routes every TodoProofKind', () async {
    const todo = EngineTodoItemRecord(
      id: 't1',
      threadId: 'thread-7',
      title: 'Check evidence',
      status: 'completed',
    );
    final events = <String>[];
    Future<void> run(EngineTodoProofLink link) => dispatchTodoProofLink(
      todo,
      link,
      onRevealNode: (tid, nid) async => events.add('node:$tid:$nid'),
      onOpenWebLink: (url) async {
        events.add('url:$url');
        return true;
      },
      onOpenFile: (path) async {
        events.add('file:$path');
        return true;
      },
      onCopyText: (text) async => events.add('copy:$text'),
      onCopied: () => events.add('toast:copied'),
    );

    await run(const EngineTodoProofLink(kind: 'node', target: 'node-42'));
    await run(
      const EngineTodoProofLink(kind: 'url', target: 'https://example.com'),
    );
    await run(
      const EngineTodoProofLink(kind: 'file', target: '/tmp/report.md'),
    );
    await run(
      const EngineTodoProofLink(kind: 'command', target: 'just check-all'),
    );
    await run(
      const EngineTodoProofLink(kind: 'note', target: 'verified locally'),
    );

    expect(events, const <String>[
      'node:thread-7:node-42',
      'url:https://example.com',
      'file:/tmp/report.md',
      'copy:just check-all',
      'toast:copied',
      'copy:verified locally',
      'toast:copied',
    ]);
  });

  testWidgets(
    'SharedTodoLedgerBar supports toggle, edit, add, delete, proofs',
    (tester) async {
      var todos = <EngineTodoItemRecord>[
        const EngineTodoItemRecord(
          id: 't1',
          threadId: 'th1',
          title: 'Audit bridge',
          proofLinks: <EngineTodoProofLink>[
            EngineTodoProofLink(kind: 'node', target: 'n9', label: 'Node 9'),
          ],
        ),
      ];
      final createdTitles = <String>[];
      final toggledIds = <String>[];
      final renamed = <String>[];
      final deletedIds = <String>[];
      final openedProofs = <String>[];

      late StateSetter rebuildHost;
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: SizedBox(
            width: 560,
            child: StatefulBuilder(
              builder: (context, setState) {
                rebuildHost = setState;
                return SharedTodoLedgerBar(
                  todos: todos,
                  reduceMotionOverride: true,
                  onCreateTodo: (title) {
                    createdTitles.add(title);
                    setState(() {
                      todos = <EngineTodoItemRecord>[
                        ...todos,
                        EngineTodoItemRecord(
                          id: 't2',
                          threadId: 'th1',
                          title: title,
                        ),
                      ];
                    });
                  },
                  onToggleTodo: (todo) {
                    toggledIds.add(todo.id);
                    setState(() {
                      todos = <EngineTodoItemRecord>[
                        for (final item in todos)
                          if (item.id == todo.id)
                            item.copyWith(
                              status: item.isCompleted
                                  ? 'pending'
                                  : 'completed',
                            )
                          else
                            item,
                      ];
                    });
                  },
                  onUpdateTodoTitle: (todo, nextTitle) {
                    renamed.add('${todo.id}:$nextTitle');
                    setState(() {
                      todos = <EngineTodoItemRecord>[
                        for (final item in todos)
                          if (item.id == todo.id)
                            item.copyWith(title: nextTitle)
                          else
                            item,
                      ];
                    });
                  },
                  onDeleteTodo: (todo) {
                    deletedIds.add(todo.id);
                    setState(() {
                      todos = <EngineTodoItemRecord>[
                        for (final item in todos)
                          if (item.id != todo.id) item,
                      ];
                    });
                  },
                  onOpenProofLink: (todo, link) => openedProofs.add(
                    '${todo.id}:${link.kind}:${link.target}',
                  ),
                );
              },
            ),
          ),
        ),
        size: const Size(640, 480),
        settle: true,
      );

      await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('todo_toggle_t1')));
      await tester.pumpAndSettle();
      expect(toggledIds, const <String>['t1']);

      await tester.tap(find.byKey(const Key('todo_proof_t1_0')));
      await tester.pumpAndSettle();
      expect(openedProofs, const <String>['t1:node:n9']);

      await tester.tap(find.byKey(const Key('todo_edit_t1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('todo_edit_input_t1')),
        'Audit bridge complete',
      );
      await tester.tap(find.byKey(const Key('todo_edit_confirm_t1')));
      await tester.pumpAndSettle();
      expect(renamed, const <String>['t1:Audit bridge complete']);

      await tester.tap(find.byKey(const Key('shared_todo_add_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('shared_todo_add_input')),
        'Ship release notes',
      );
      await tester.tap(find.byKey(const Key('shared_todo_add_confirm')));
      await tester.pumpAndSettle();
      expect(createdTitles, const <String>['Ship release notes']);
      expect(find.byKey(const Key('shared_todo_add_input')), findsNothing);

      await tester.tap(find.byKey(const Key('todo_delete_t2')));
      await tester.pumpAndSettle();
      expect(deletedIds, const <String>['t2']);

      rebuildHost(() {});
      await tester.pump();
    },
  );
}
