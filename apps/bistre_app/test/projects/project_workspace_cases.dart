import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/projects/project_workspace_view.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _btn(String label) => find.widgetWithText(EngravedButton, label);

class _WorkspaceFixture {
  _WorkspaceFixture(this.gw, this.projects, this.memories, this.jobs);

  final RecordingStubGateway gw;
  final List<EngineProject> projects;
  final List<EngineMemoryEntry> memories;
  final List<EngineCronJob> jobs;
}

_WorkspaceFixture _seedWorkspaceGateway({bool empty = false}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final projects = <EngineProject>[
    EngineProject(
      id: 'p1',
      name: 'bistre',
      folderPath: empty ? '' : '/work/bistre',
      instructions: empty ? '' : 'Keep changes small.',
    ),
    if (!empty)
      const EngineProject(id: 'p2', name: 'Novel', folderPath: '/books/novel'),
  ];
  final memories = <EngineMemoryEntry>[
    if (!empty) ...const [
      EngineMemoryEntry(
        id: 'm-p1',
        scope: 'project',
        scopeId: 'p1',
        key: 'guards',
        content: 'Keep guards green',
        pinned: true,
        updatedAtMs: 2000,
      ),
      EngineMemoryEntry(
        id: 'm-p2',
        scope: 'project',
        scopeId: 'p2',
        key: 'plot',
        content: 'Novel plot note',
        updatedAtMs: 1500,
      ),
      EngineMemoryEntry(
        id: 'm-global',
        scope: 'global',
        scopeId: 'default',
        key: 'pref',
        content: 'Global preference',
        updatedAtMs: 1000,
      ),
    ],
  ];
  final jobs = <EngineCronJob>[
    if (!empty) ...const [
      EngineCronJob(
        id: 'c-p1',
        name: 'Nightly lint',
        scheduleExpr: '0 2 * * *',
        prompt: 'Run lint',
        workspaceId: 'p1',
        nextRunMs: 5000,
      ),
      EngineCronJob(
        id: 'c-p2',
        name: 'Word count',
        scheduleExpr: '0 8 * * *',
        prompt: 'Count words',
        workspaceId: 'p2',
        nextRunMs: 6000,
      ),
      EngineCronJob(
        id: 'c-global',
        name: 'Daily brief',
        scheduleExpr: '0 9 * * *',
        prompt: 'Summarize',
        nextRunMs: 7000,
      ),
    ],
  ];
  var hookApproved = false;
  if (!empty) {
    final t1 = gw.seedThread(title: 'SQLite WAL actor', updatedAtMs: 3000);
    final t2 = gw.seedThread(title: 'Draft chapter', updatedAtMs: 2000);
    gw.seedThread(title: 'Loose chat', updatedAtMs: 1000);
    gw.threads[0] = t1.withWorkspace('p1');
    gw.threads[1] = t2.withWorkspace('p2');
  } else {
    gw.seedThread(title: 'Loose chat', updatedAtMs: 1000);
  }
  gw
    ..on<List<EngineProject>>(
      'listProjects',
      (_) => List<EngineProject>.unmodifiable(projects),
    )
    ..on<EngineProject>('saveProject', (c) {
      final p = c.arg(0)! as EngineProject;
      final i = projects.indexWhere((x) => x.id == p.id);
      if (i >= 0) {
        projects[i] = p;
      } else {
        projects.add(p);
      }
      return p;
    })
    ..on<List<EngineMemoryEntry>>(
      'listMemoryEntries',
      (_) => List<EngineMemoryEntry>.unmodifiable(memories),
    )
    ..on<EngineMemoryEntry>('upsertMemoryEntry', (c) {
      final id = (c.named['id'] as String?) ?? '';
      final saved = EngineMemoryEntry(
        id: id.isEmpty ? 'm-${memories.length + 1}' : id,
        scope: c.named['scope']! as String,
        scopeId: c.named['scopeId']! as String,
        key: c.named['key']! as String,
        content: c.named['content']! as String,
        pinned: (c.named['pinned'] as bool?) ?? false,
        updatedAtMs: ++gw.clock,
      );
      final i = memories.indexWhere((x) => x.id == saved.id);
      if (i >= 0) {
        memories[i] = saved;
      } else {
        memories.insert(0, saved);
      }
      return saved;
    })
    ..on<void>(
      'deleteMemoryEntry',
      (c) => memories.removeWhere((m) => m.id == c.arg(0)),
    )
    ..on<List<EngineCronJob>>(
      'listCronJobs',
      (_) => List<EngineCronJob>.unmodifiable(jobs),
    )
    ..on<EngineCronJob>('upsertCronJob', (c) {
      final j = c.arg(0)! as EngineCronJob;
      if (j.scheduleExpr.trim().split(RegExp(r'\s+')).length != 5) {
        throw const FormatException('Invalid schedule');
      }
      final saved = j.id.isEmpty
          ? EngineCronJob(
              id: 'c-${jobs.length + 1}',
              name: j.name,
              workspaceId: j.workspaceId,
              assistantId: j.assistantId,
              scheduleExpr: j.scheduleExpr,
              prompt: j.prompt,
              enabled: j.enabled,
              nextRunMs: 9000,
            )
          : j;
      final i = jobs.indexWhere((x) => x.id == saved.id);
      if (i >= 0) {
        jobs[i] = saved;
      } else {
        jobs.add(saved);
      }
      return saved;
    })
    ..on<void>(
      'deleteCronJob',
      (c) => jobs.removeWhere((j) => j.id == c.arg(0)),
    )
    ..on<EngineWorkspaceHooksStatus?>(
      'workspaceHooksStatus',
      (_) => empty
          ? null
          : EngineWorkspaceHooksStatus(
              hooks: const [
                EngineWorkspaceHook(event: 'pre_tool_use', command: 'lint.sh'),
              ],
              digest: 'd1',
              approved: hookApproved,
            ),
    )
    ..on<void>('approveWorkspaceHooks', (_) => hookApproved = true);
  return _WorkspaceFixture(gw, projects, memories, jobs);
}

void registerProjectWorkspaceTests() {
  testWidgets(
    'Project Workspace opens from sidebar and CommandPalette with scoped data',
    (t) async {
      final fx = _seedWorkspaceGateway();
      await withShell(t, gw: fx.gw, (s) async {
        final sb = find.byType(FolioSidebar);
        await tapSettled(t, _in(sb, find.text('bistre')));
        final hub = find.byType(ProjectWorkspaceView);
        expect(s.controller.activeProjectWorkspaceId, 'p1');
        expect(find.byType(ProjectWorkspaceHeader), findsOneWidget);
        expect(hub, findsOneWidget);
        expect(_in(hub, find.text('SQLite WAL actor')), findsOneWidget);
        expect(_in(hub, find.text('Keep guards green')), findsOneWidget);
        expect(_in(hub, find.text('Nightly lint')), findsOneWidget);
        expect(_in(hub, find.text('Draft chapter')), findsNothing);
        expect(_in(hub, find.text('Loose chat')), findsNothing);
        expect(_in(hub, find.text('Novel plot note')), findsNothing);
        expect(_in(hub, find.text('Global preference')), findsNothing);
        expect(_in(hub, find.text('Word count')), findsNothing);
        expect(_in(hub, find.text('Daily brief')), findsNothing);

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(s.controller.activeProjectWorkspaceId, isNull);

        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();
        final pal = find.byType(CommandPalette);
        await t.enterText(_in(pal, find.byType(EditableText)), 'Novel');
        await t.pumpAndSettle();
        await tapSettled(t, _in(pal, find.text('Novel')).last);
        expect(s.controller.activeProjectWorkspaceId, 'p2');
        expect(_in(hub, find.text('Draft chapter')), findsOneWidget);
        expect(_in(hub, find.text('Novel plot note')), findsOneWidget);
        expect(_in(hub, find.text('Word count')), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Project Workspace adds, edits, pins, and deletes project memory',
    (t) async {
      final fx = _seedWorkspaceGateway();
      await withShell(t, gw: fx.gw, (s) async {
        s.controller.openProjectWorkspace('p1');
        await t.pumpAndSettle();
        final hub = find.byType(ProjectWorkspaceView);
        final addInput = _in(hub, find.byType(QuillInput)).first;
        await t.enterText(
          _in(addInput, find.byType(EditableText)),
          'Use zero migrations',
        );
        await tapSettled(t, _in(hub, _btn(s.t(L10nKey.memoryAddAction))));
        final created = fx.memories.firstWhere(
          (m) => m.content == 'Use zero migrations',
        );
        expect((created.scope, created.scopeId), ('project', 'p1'));
        expect(_in(hub, find.text('Use zero migrations')), findsOneWidget);

        final editLabel = s.t(L10nKey.memoryEdit, {'content': created.content});
        await tapSettled(t, _in(hub, iconButtonByLabel(editLabel)));
        final editField = _in(hub, find.byType(EditableText)).at(1);
        await t.enterText(editField, 'Zero schema migrations');
        await tapSettled(t, _in(hub, _btn(s.t(L10nKey.threadSave))));
        expect(_in(hub, find.text('Zero schema migrations')), findsOneWidget);
        final edited = fx.memories.firstWhere((m) => m.id == created.id);
        expect((edited.scope, edited.scopeId), ('project', 'p1'));

        final pinLabel = s.t(L10nKey.memoryPin, {'content': edited.content});
        await tapSettled(t, _in(hub, iconButtonByLabel(pinLabel)));
        expect(
          fx.memories.firstWhere((m) => m.id == created.id).pinned,
          isTrue,
        );

        final delBtn = find.byKey(ValueKey('memory_delete_${created.id}'));
        await tapSettled(t, delBtn);
        await tapSettled(t, delBtn);
        expect(
          s.controller.memoryEntries.any((m) => m.id == created.id),
          isFalse,
        );
      });
    },
  );

  testWidgets(
    'Project Workspace manages scoped schedules and collapsed project settings',
    (t) async {
      final fx = _seedWorkspaceGateway();
      await withShell(t, gw: fx.gw, (s) async {
        s.controller.openProjectWorkspace('p1');
        await t.pumpAndSettle();
        final hub = find.byType(ProjectWorkspaceView);
        await tapVisible(
          t,
          _in(hub, find.text(s.t(L10nKey.projectWorkspaceAddSchedule))),
        );
        final inputs = _in(hub, find.byType(QuillInput));
        await t.enterText(
          _in(inputs.at(1), find.byType(EditableText)),
          'Audit',
        );
        await t.enterText(_in(inputs.at(2), find.byType(EditableText)), 'bad');
        await t.enterText(
          _in(inputs.at(3), find.byType(EditableText)),
          'Check',
        );
        await tapVisible(t, _in(hub, _btn(s.t(L10nKey.automationsAddAction))));
        expect(
          t.widget<QuillInput>(inputs.at(2)).errorText,
          s.t(L10nKey.automationsInvalidSchedule),
        );

        await t.enterText(
          _in(inputs.at(2), find.byType(EditableText)),
          '0 3 * * 1',
        );
        await tapVisible(t, _in(hub, _btn(s.t(L10nKey.automationsAddAction))));
        final added = fx.jobs.firstWhere((j) => j.name == 'Audit');
        expect(added.workspaceId, 'p1');

        await tapVisible(t, _in(hub, switchByLabel('Nightly lint')));
        expect(fx.jobs.firstWhere((j) => j.id == 'c-p1').enabled, isFalse);

        await tapVisible(
          t,
          _in(hub, find.text(s.t(L10nKey.projectWorkspaceSettings))),
        );
        Future<void> tapHub(Finder f) async {
          await t.pumpAndSettle();
          final pos = Scrollable.of(t.element(f)).position;
          pos.jumpTo(pos.maxScrollExtent);
          await t.pump();
          await tapSettled(t, f);
        }

        final nameInput = _in(hub, find.byType(QuillInput)).at(1);
        await t.enterText(_in(nameInput, find.byType(EditableText)), '');
        await tapHub(_in(hub, _btn(s.t(L10nKey.settingsAssistantsSaveAction))));
        expect(
          t.widget<QuillInput>(nameInput).errorText,
          s.t(L10nKey.diagValidationInvalidInput),
        );
        await t.enterText(
          _in(nameInput, find.byType(EditableText)),
          'bistre-core',
        );
        await tapHub(_in(hub, _btn(s.t(L10nKey.settingsAssistantsSaveAction))));
        expect(fx.projects.first.name, 'bistre-core');
        await tapHub(_in(hub, _btn(s.t(L10nKey.settingsAgentHooksAllow))));
        expect(fx.gw.callsTo('approveWorkspaceHooks'), hasLength(1));
      });
    },
  );

  testWidgets(
    'Project Workspace handles empty state, phone layout, RTL, and 200% scale',
    (t) async {
      t.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final fx = _seedWorkspaceGateway(empty: true);
      await withShell(t, gw: fx.gw, layout: ShellLayout.phone, locale: 'ar', (
        s,
      ) async {
        s.controller.openProjectWorkspace('p1');
        await t.pumpAndSettle();
        final hub = find.byType(ProjectWorkspaceView);
        expect(
          _in(hub, find.text(s.t(L10nKey.projectWorkspaceChatsEmpty))),
          findsOneWidget,
        );
        expect(
          _in(hub, find.text(s.t(L10nKey.projectWorkspaceMemoriesEmpty))),
          findsOneWidget,
        );
        expect(
          _in(hub, find.text(s.t(L10nKey.automationsEmpty))),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);

        await tapSettled(
          t,
          _in(
            find.byType(ProjectWorkspaceHeader),
            _btn(s.t(L10nKey.sidebarNewFolio)),
          ),
        );
        expect(s.controller.activeProjectWorkspaceId, isNull);
        expect(s.controller.activeThread?.workspaceId, 'p1');
      });
    },
  );
}
