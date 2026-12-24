import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/library/projects_settings_view.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/chrome/inline_editor_dialog.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../projects/project_workspace_cases.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _btn(String label) => find.widgetWithText(EngravedButton, label);
Future<void> _pickFilter(WidgetTester t, String label) => pickDropdownOption(
  t,
  find.byKey(const ValueKey<String>('studio_files_filter_dropdown')),
  label,
);

void main() {
  testWidgets(
    'Projects group sidebar chats (LTR & RTL) and mount project folders with hooks',
    (t) async {
      for (final rtl in const [false, true]) {
        final (gw, _) = seedProjectGateway();
        await withShell(t, gw: gw, locale: rtl ? 'ar' : 'en', (s) async {
          final sb = find.byType(FolioSidebar);
          final proj = _in(sb, find.text('Novel'));
          final inside = _in(sb, find.text('Draft chapter'));
          final loose = _in(sb, find.text('Loose'));
          expect(proj, findsOneWidget);
          expect(t.getTopLeft(proj).dy, lessThan(t.getTopLeft(inside).dy));
          expect(t.getTopLeft(inside).dy, lessThan(t.getTopLeft(loose).dy));
          final inX = rtl ? t.getTopRight(inside).dx : t.getTopLeft(inside).dx;
          final loX = rtl ? t.getTopRight(loose).dx : t.getTopLeft(loose).dx;
          expect(rtl ? inX < loX : inX > loX, isTrue);
          await tapSettled(t, proj);
          expect(s.controller.activeProjectWorkspaceId, 'p1');
          await tapSettled(
            t,
            _in(
              sb,
              iconButtonByLabel(
                s.t(L10nKey.sidebarProjectToggleCollapse, {'name': 'Novel'}),
              ),
            ),
          );
          expect(inside, findsNothing);
          expect(
            s.controller.threads.any((x) => x.title == 'Draft chapter'),
            isTrue,
          );
          if (!rtl) {
            await tapSettled(
              t,
              iconButtonByLabel(
                s.t(L10nKey.sidebarProjectNewChatIn, {'name': 'Novel'}),
              ),
            );
            expect(
              (
                s.controller.activeThread?.workspaceId,
                s.controller.workspaceRootPath,
              ),
              ('p1', ''),
            );
          }
        });
      }
    },
  );

  testWidgets(
    'Projects mount project folders with hooks and @mount updates folder',
    (t) async {
      final (hGw, _) = seedProjectGateway(
        folderPath: '/books/novel',
        withHook: true,
      );
      await withShell(t, gw: hGw, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        final draft = c.threads.firstWhere((x) => x.title == 'Draft chapter');
        final loose = c.threads.firstWhere((x) => x.title == 'Loose');
        await c.selectThread(draft.id);
        await t.pumpAndSettle();
        expect(c.workspaceRootPath, '/books/novel');
        expect(
          iconButtonByLabel(s.t(L10nKey.settingsAgentAddFolder)),
          findsNothing,
        );
        final gear = iconButtonByLabel(
          s.t(L10nKey.sidebarProjectSettings, {'name': 'Novel'}),
        );
        await tapSettled(t, _in(find.byType(FolioSidebar), gear));
        expect(c.editingProjectId, 'p1');
        expect(c.settingsOpen, isFalse);
        final v = find.byType(InlineProjectEditorModal);
        expect(v, findsOneWidget);
        expect(_in(v, find.text(bidiIsolateLtr('lint.sh'))), findsOneWidget);
        await tapScrolled(
          t,
          _in(v, _btn(s.t(L10nKey.settingsAgentHooksAllow))),
        );
        final hc = hGw.callsTo('approveWorkspaceHooks').single;
        expect((hc.arg(0), hc.arg(1)), ('/books/novel', 'd1'));
        expect(_in(v, f(L10nKey.settingsAgentHooksAllowed)), findsOneWidget);

        c.closeInlineEditor(project: true);
        await t.pumpAndSettle();
        final appFolder = c.threadStore.workspaceRootPath;
        const desktopHostChannel = MethodChannel('bistre/desktop_host');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              desktopHostChannel,
              (call) async =>
                  call.method == 'pickLocalFolder' ? '/books/novel-v2' : null,
            );
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(desktopHostChannel, null),
        );
        await t.enterText(find.byType(EditableText).last, '@mount');
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(c.settingsOpen, isFalse);
        expect(c.workspaceRootPath, '/books/novel-v2');
        expect(c.threadStore.workspaceRootPath, appFolder);
        await c.selectThread(loose.id);
        await t.pumpAndSettle();
        expect(c.workspaceRootPath, c.threadStore.workspaceRootPath);
      });
    },
  );

  testWidgets('Projects move chat on phone and create/delete across layouts', (
    t,
  ) async {
    final (pGw, _) = seedProjectGateway();
    await withShell(t, gw: pGw, layout: ShellLayout.phone, (s) async {
      final c = s.controller;
      await c.selectThread(c.threads.firstWhere((x) => x.title == 'Loose').id);
      c.toggleInspector();
      await t.pumpAndSettle();
      await tapVisible(
        t,
        _in(
          find.byType(ChatInspectorDrawer),
          find.text(s.t(L10nKey.chatInspectorNoProject)),
        ),
      );
      await tapSettled(
        t,
        _in(
          find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
          find.text('Novel'),
        ),
      );
      expect(
        (
          pGw.callsTo('moveThreadToProject').single.arg(1),
          c.activeThread?.workspaceId,
        ),
        ('p1', 'p1'),
      );
    });

    for (final layout in ShellLayout.values) {
      final (gw, projects) = seedProjectGateway();
      await withShell(t, gw: gw, layout: layout, (s) async {
        final c = s.controller;
        Finder b(L10nKey k) => _btn(s.t(k));
        c.openProjectEditor('');
        await t.pumpAndSettle();
        final ed = _in(
          find.byType(InlineProjectEditorModal),
          find.byType(EditableText),
        );
        await t.enterText(ed.first, 'Thesis');
        await tapSettled(t, b(L10nKey.settingsProjectsCreate));
        expect(projects.map((p) => p.name), contains('Thesis'));
        c.openProjectEditor('p1');
        await t.pumpAndSettle();
        await tapScrolled(t, b(L10nKey.settingsProjectsDelete));
        expect(projects.any((p) => p.id == 'p1'), isTrue);
        await tapSettled(t, b(L10nKey.settingsProjectsDeleteConfirm));
        expect(projects.any((p) => p.id == 'p1'), isFalse);
        expect(
          c.projectOf(c.threads.firstWhere((x) => x.title == 'Draft chapter')),
          isNull,
        );
      });
    }
  });

  testWidgets('Studio header, Files filter, Sources, and Prompt inspector', (
    t,
  ) async {
    var fail = false;
    final gw = wireStudioFilesAndInspectGateway(
      files: [
        makeChatFile('made.png', fromUser: false),
        makeChatFile('sent.png', fromUser: true),
      ],
      shouldFail: () => fail,
    );
    await withShell(t, gw: gw, (s) async {
      final c = s.controller;
      Finder f(L10nKey k) => find.text(s.t(k));
      await c.selectThread(c.threads.first.id);
      await t.pumpAndSettle();
      final sem = t.ensureSemantics();
      final btn = find.bySemanticsLabel(s.t(L10nKey.studioTitle));
      expect(btn, findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Chat notes|Ghi chú')), findsNothing);
      await tapSettled(t, btn);
      expect(c.studioPaneOpen, isTrue);
      sem.dispose();
      expect(find.text('made.png'), findsOneWidget);
      expect(find.text('sent.png'), findsOneWidget);
      await _pickFilter(t, s.t(L10nKey.studioFilesSent));
      expect(find.text('sent.png'), findsOneWidget);
      expect(find.text('made.png'), findsNothing);
      await _pickFilter(t, s.t(L10nKey.studioFilesEdited));
      expect(f(L10nKey.studioFilesNoneOfKind), findsOneWidget);
      await tapVisible(t, f(L10nKey.studioTabSources));
      expect(f(L10nKey.studioSourcesEmpty), findsOneWidget);
      expect(c.inspectedRequest, isNull);
      await tapVisible(t, f(L10nKey.studioTabPrompt));
      expect(c.inspectedRequest, isNotNull);
      expect(
        find.textContaining('https://api.openai.com/v1/responses'),
        findsOneWidget,
      );
      fail = true;
      await c.refreshPromptInspector();
      await t.pumpAndSettle();
      expect(
        (c.inspectedRequest, c.inspectedRequestError),
        (null, 'diag.provider.headers_invalid'),
      );
      expect(f(L10nKey.diagProviderHeadersInvalid), findsOneWidget);
    });
  });

  testWidgets('Studio checkpoints filter and Overview goals/tasks/subagents', (
    t,
  ) async {
    final cps = <EngineCheckpoint>[];
    final cpGw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<List<EngineCheckpoint>>(
        'listCheckpoints',
        (_) => List.unmodifiable(cps),
      );
    await withShell(t, gw: cpGw, (h) async {
      final tid = h.controller.activeThread!.id;
      cps.addAll(seedInitialCheckpoints(tid));
      final tab = ListenableBuilder(
        listenable: h.controller,
        builder: (_, _) => ChatFilesTab(controller: h.controller),
      );
      await pumpFresh(
        t,
        SizedBox(width: 328, height: 600, child: tab),
        settle: true,
      );
      await _pickFilter(t, h.t(L10nKey.studioFilesMade));
      expect(find.text('lib/new_widget.dart'), findsOneWidget);
      expect(find.text('lib/existing.dart'), findsNothing);
      await _pickFilter(t, h.t(L10nKey.studioFilesEdited));
      expect(find.text('lib/existing.dart'), findsOneWidget);
      expect(find.text('lib/new_widget.dart'), findsNothing);
      cps.add(makeLiveCheckpoint(tid));
      cpGw.emit(makeLiveCheckpointEvent(tid));
      await t.pumpAndSettle();
      await _pickFilter(t, h.t(L10nKey.studioFilesMade));
      expect(find.text('lib/live_created.dart'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    final (ovGw, tasks, runs) = wireStudioOverviewGateway();
    await withShell(t, gw: ovGw, (app) async {
      final c = app.controller;
      final tid = c.activeThread!.id;
      seedStudioOverviewData(tid, tasks, runs);
      await c.setThreadGoal('Ship reactive tasks and studio view');
      await c.refreshBackgroundTasks();
      ovGw.emit(RunStateChangedEvent(threadId: tid, payloadJson: '{}'));
      c.toggleStudioPane();
      await t.pumpAndSettle();
      for (final x in [
        app.t(L10nKey.studioSectionGoals),
        app.t(L10nKey.studioSectionBgTasks),
        app.t(L10nKey.subagentTitle),
        'Run verification suite',
        'Audit storage layer',
      ]) {
        expect(find.text(x), findsOneWidget);
      }
      expect(find.text('Completed check 4'), findsNothing);
      await tapSettled(t, find.text(app.t(L10nKey.studioBgTasksSeeAll)));
      expect(find.text('Completed check 4'), findsOneWidget);
      ovGw.emit(makeWaitingTasksGoalEvent(tid));
      await t.pumpAndSettle();
      expect(
        find.text(app.t(L10nKey.studioGoalStatusWaitingForTasks)),
        findsWidgets,
      );
      await tapSettled(t, find.text(app.t(L10nKey.studioBgTasksStop)).first);
      expect(ovGw.callsTo('killBackgroundTask'), hasLength(1));
      expect(
        c.backgroundTasks.firstWhere((x) => x.id == 'bg-1').status,
        'killed',
      );
    });
  });

  testWidgets(
    'Library actions, slash draft/guide, prompt presets, and assistant switch',
    (t) async {
      final (gw, _) = wireLibraryActionGateway();
      await withShell(t, gw: gw, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        await c.selectThread(c.threads.first.id);
        await t.pumpAndSettle();
        final ask = c.visibleBranchNodes.first;
        final reply = c.visibleBranchNodes.last;
        await tapSettled(
          t,
          iconButtonByLabel(s.t(L10nKey.chatActionMore)).last,
        );
        await tapSettled(
          t,
          iconButtonByLabel(s.t(L10nKey.chatActionSaveSkill)),
        );
        expect(
          (
            gw.callsTo('saveReplyAsSkill').single.args['nodeId'],
            c.appSkills.length,
          ),
          (reply.id, 1),
        );

        final comp = find.byType(EditableText).last;
        await t.enterText(comp, '/draft ask about Braga');
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(
          (
            gw.callsTo('draftNextMessage').single.args['note'],
            t.widget<EditableText>(comp).controller.text,
          ),
          ('ask about Braga', 'And after Porto?'),
        );
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
        expect(c.visibleBranchNodes, hasLength(2));

        await t.enterText(comp, '/guide shorter, as a list');
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        final gc = gw.callsTo('regenerateReplyGuided').single;
        expect(
          (gc.args['userNodeId'], gc.args['guidance']),
          (ask.id, 'shorter, as a list'),
        );

        await c.savePromptPreset('Be brief.\nAnswer in lists.');
        expect(c.promptPresets.single.name, 'Be brief.');
        await c.savePromptPreset('Be brief.\nOne line only.');
        expect(c.promptPresets.single.text, 'Be brief.\nOne line only.');
        await c.deletePromptPreset(c.promptPresets.single);
        expect(c.promptPresets, isEmpty);

        await c.createCustomAssistant(
          name: 'Writer',
          roleSubtitle: '',
          systemPrompt: '',
        );
        expect(c.activeThread?.id, 'thread-1');
        final ups = gw.callsTo('updateThread').length;
        await c.saveUiPrefs(
          c.uiPrefs.copyWith(newChatOnAssistantSwitch: true),
          quiet: true,
        );
        await c.selectAssistant('default_assistant');
        await t.pumpAndSettle();
        expect(c.activeThread?.id, isNot('thread-1'));
        expect(
          (c.activeThread?.assistantId, gw.callsTo('updateThread').length),
          ('default_assistant', ups),
        );
      });
    },
  );

  testWidgets(
    'MCP token storage, data wipe, Auto-title, translate, and prompt edit',
    (t) async {
      final (gw, mcpTokens) = wireLibraryActionGateway();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        Finder b(L10nKey k) => _btn(s.t(k));
        Finder f(L10nKey k) => find.text(s.t(k));
        await seedLocalAndRemoteMcp(c);
        c.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
        await t.pumpAndSettle();
        final addTok = b(L10nKey.settingsAgentMcpTokenAdd);
        await tapScrolled(t, addTok);
        final row = find.byType(McpTokenRow);
        await t.enterText(_in(row, find.byType(EditableText)), 'secret-token');
        await tapSettled(t, _in(row, b(L10nKey.threadSave)));
        expect(mcpTokens, {'mcp_remote'});
        expect(f(L10nKey.settingsAgentMcpTokenSaved), findsOneWidget);
        expect(find.text('secret-token'), findsNothing);
        await tapSettled(t, b(L10nKey.settingsAgentMcpTokenChange));
        await tapSettled(t, _in(row, b(L10nKey.shellRemove)));
        expect(mcpTokens, isEmpty);
        expect(addTok, findsOneWidget);

        c.openSettingsAt(SettingsTab.updates, sectionKey: 'storage');
        await t.pumpAndSettle();
        await tapScrolled(t, b(L10nKey.settingsStorageEraseAction));
        expect(gw.callsTo('requestDataWipe'), isEmpty);
        await tapSettled(t, b(L10nKey.settingsStorageEraseConfirm));
        expect(gw.callsTo('requestDataWipe'), hasLength(1));
        expect(f(L10nKey.settingsStorageErasePending), findsOneWidget);
        await tapSettled(t, b(L10nKey.settingsStorageEraseCancel));
        expect(c.dataWipePending, isFalse);
      });

      final tGw = wireTitleAndTranslateGateway();
      await withShell(t, gw: tGw, (s) async {
        final c = s.controller;
        expect(await c.submitPassage('Explain SQLite WAL checkpoints'), isTrue);
        await t.pumpAndSettle();
        expect(tGw.callsTo('generateThreadTitle'), isNotEmpty);
        expect(c.activeThread?.title, 'Clean Auto Title');
        final reply = c.visibleBranchNodes.last;
        expect(reply.role, 'assistant');
        await c.translateMessage(reply, targetLanguage: 'Vietnamese');
        await t.pumpAndSettle();
        expect(tGw.callsTo('translateNode'), isNotEmpty);
        final br = c.branchInfoFor(c.visibleBranchNodes.last);
        expect((br?.total, br?.index), (2, 1));
        c.openSettings(SettingsTab.trust);
        await t.pumpAndSettle();
        expect(
          find.text(s.t(L10nKey.settingsTrustPrivacyHeading)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets('gated per-chat system prompt edit stays isolated per thread', (
    t,
  ) async {
    final pGw = RecordingStubGateway(seedConnectedOpenAi: true);
    final b = pGw.seedThread(title: 'Chat B', updatedAtMs: 1000);
    final a = pGw.seedThread(title: 'Chat A', updatedAtMs: 2000);
    await withShell(t, gw: pGw, (s) async {
      s.controller.toggleInspector();
      await t.pumpAndSettle();
      Finder pf() => _in(
        find.byType(ChatInspectorDrawer),
        find.byType(EditableText),
      ).first;
      pGw.gate('updateThread');
      await t.enterText(pf(), 'Answer in French');
      await t.pump();
      await s.controller.selectThread(b.id);
      await t.pumpAndSettle();
      expect(t.widget<EditableText>(pf()).controller.text, isEmpty);
      await s.controller.selectThread(a.id);
      await t.pumpAndSettle();
      pGw.release('updateThread');
      await t.pumpAndSettle();
      expect(t.widget<EditableText>(pf()).controller.text, 'Answer in French');
      final ls = await pGw.listThreads();
      expect(
        (
          ls.firstWhere((x) => x.id == a.id).systemPromptOverride,
          ls.firstWhere((x) => x.id == b.id).systemPromptOverride,
        ),
        ('Answer in French', null),
      );
    });
  });

  testWidgets(
    'ChatInspectorDrawer scopes controls to active chat, spend limit, and disclosures',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final plain = gw.seedThread(title: 'Plain chat', updatedAtMs: 2000);
      final tuned = gw.seedThread(title: 'Tuned chat', updatedAtMs: 1000);
      await gw.updateThread(
        threadId: tuned.id,
        temperatureMilli: 400,
        maxOutputTokens: 2048,
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.toggleInspector();
        await t.pumpAndSettle();
        final drawer = find.byType(ChatInspectorDrawer);
        expect(_in(drawer, find.byType(ThinkingEffortPicker)), findsNothing);
        expect(_in(drawer, find.byType(ModelPickerField)), findsNothing);
        expect(
          _in(
            drawer,
            find.text(s.t(L10nKey.settingsDefaultModelsGlobalHeading)),
          ),
          findsNothing,
        );
        expect(_in(drawer, find.byType(BistreSlider)), findsNothing);
        expect(
          _in(drawer, find.text(s.t(L10nKey.chatInspectorExportMd))),
          findsNothing,
        );
        final limitQuill = _in(
          drawer,
          find.byWidgetPredicate(
            (w) =>
                w is QuillInput &&
                w.semanticsLabel == s.t(L10nKey.settingsBudgetChatLimit),
          ),
        );
        final limitField = _in(limitQuill, find.byType(EditableText));
        final applyBtn = _in(
          drawer,
          _btn(s.t(L10nKey.settingsBudgetApplyAmount)),
        );
        await t.enterText(limitField, 'abc');
        await tapSettled(t, applyBtn);
        expect(
          t.widget<QuillInput>(limitQuill).errorText,
          s.t(L10nKey.settingsBudgetInvalidAmount),
        );
        expect(c.activeChatSpendLimitMicros, isNull);
        await t.enterText(limitField, '2.50');
        await t.pump();
        expect(t.widget<QuillInput>(limitQuill).errorText, isNull);
        await tapSettled(t, applyBtn);
        expect(c.activeChatSpendLimitMicros, 2500000);
        final removeBtn = _in(
          drawer,
          _btn(s.t(L10nKey.settingsProfileAvatarClear)),
        );
        expect(removeBtn, findsOneWidget);
        await c.selectThread(tuned.id);
        await t.pumpAndSettle();
        expect(t.widget<EditableText>(limitField).controller.text, isEmpty);
        expect(_in(drawer, find.byType(BistreSlider)), findsNWidgets(3));
        expect(
          _in(
            drawer,
            find.text(
              s.t(L10nKey.chatInspectorGenerationCustomCount, <String, Object?>{
                'count': 2,
              }),
            ),
          ),
          findsOneWidget,
        );
        await tapVisible(
          t,
          _in(drawer, find.text(s.t(L10nKey.chatInspectorConversationActions))),
        );
        for (final k in const [
          L10nKey.chatInspectorExportMd,
          L10nKey.chatInspectorExportHtml,
          L10nKey.chatInspectorExportJson,
        ]) {
          expect(_in(drawer, find.text(s.t(k))), findsNothing);
        }
        await c.selectThread(plain.id);
        await t.pumpAndSettle();
        expect(t.widget<EditableText>(limitField).controller.text, '2.50');
        await tapSettled(t, removeBtn);
        expect(c.activeChatSpendLimitMicros, isNull);
      });
    },
  );

  testWidgets(
    'ChatInspectorDrawer renders without overflow at 200% text scale and RTL',
    (t) async {
      t.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final (gw, _) = seedProjectGateway();
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        final c = s.controller;
        await c.setActiveChatSpendLimitMicros(5000000);
        c.toggleInspector();
        await t.pumpAndSettle();
        final drawer = find.byType(ChatInspectorDrawer);
        await tapVisible(
          t,
          _in(drawer, find.text(s.t(L10nKey.chatInspectorGenerationParams))),
        );
        await tapVisible(
          t,
          _in(drawer, find.text(s.t(L10nKey.chatInspectorConversationActions))),
        );
        expect(t.takeException(), isNull);
        expect(
          _in(drawer, find.text(s.t(L10nKey.settingsProfileAvatarClear))),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'WebSearchSettingsCard and BudgetSafetySettingsView bind inline errorText and clear on edit',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Budget chat');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_web_budget_err');
      await ctrl.selectThread(thread.id);
      final l = await pumpFresh(
        t,
        SingleChildScrollView(child: WebSearchSettingsCard(controller: ctrl)),
        size: const Size(760, 600),
        settle: true,
      );
      await pickDropdownOption(
        t,
        find.byKey(const ValueKey<String>('web_search_provider_dropdown')),
        l.t(L10nKey.settingsAgentWebSearxng),
      );
      final urlIn = find.byType(QuillInput).first;
      await t.enterText(_in(urlIn, find.byType(EditableText)), 'not-url');
      await tapSettled(t, _btn(l.t(L10nKey.threadSave)));
      expect(
        t.widget<QuillInput>(urlIn).errorText,
        l.t(L10nKey.settingsAgentInvalidUrl),
      );
      await t.enterText(
        _in(urlIn, find.byType(EditableText)),
        'https://search.example',
      );
      await t.pump();
      expect(t.widget<QuillInput>(urlIn).errorText, isNull);
      final l2 = await pumpFresh(
        t,
        BudgetSafetySettingsView(controller: ctrl),
        size: const Size(820, 1400),
        settle: true,
      );
      final dailyIn = find.byType(QuillInput).first;
      await t.enterText(_in(dailyIn, find.byType(EditableText)), '-2');
      await tapSettled(t, _btn(l2.t(L10nKey.settingsBudgetApplyAmount)).first);
      expect(t.widget<QuillInput>(dailyIn).errorText, isNotNull);
      await t.enterText(_in(dailyIn, find.byType(EditableText)), '5');
      await t.pump();
      expect(t.widget<QuillInput>(dailyIn).errorText, isNull);
    },
  );

  testWidgets(
    'Sidebar project buttons open inline modal over chat, save, and link to Settings',
    (t) async {
      final (gw, projects) = seedProjectGateway(folderPath: '/books/novel');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final sb = find.byType(FolioSidebar);
        final newBtn = iconButtonByLabel(s.t(L10nKey.settingsProjectsNew));
        await tapSettled(t, _in(sb, newBtn));
        expect(c.settingsOpen, isFalse);
        expect(c.projectEditorOpen, isTrue);
        final modal = find.byType(InlineProjectEditorModal);
        expect(modal, findsOneWidget);

        await t.enterText(_in(modal, find.byType(EditableText)).first, 'Atlas');
        final createBtn = _btn(s.t(L10nKey.settingsProjectsCreate));
        await tapSettled(t, _in(modal, createBtn));
        expect(c.projectEditorOpen, isFalse);
        expect(c.settingsOpen, isFalse);
        expect(projects.map((p) => p.name), contains('Atlas'));
        expect(c.toastKey, L10nKey.toastSettingsSaved);

        final editLabel = s.t(L10nKey.sidebarProjectSettings, {
          'name': 'Novel',
        });
        await tapSettled(t, _in(sb, iconButtonByLabel(editLabel)));
        expect(modal, findsOneWidget);
        expect(_in(modal, find.text('/books/novel')), findsOneWidget);
        await tapSettled(t, _in(modal, _btn(s.t(L10nKey.shortcutSettings))));
        expect(c.projectEditorOpen, isFalse);
        expect(c.settingsOpen, isTrue);
        expect(c.settingsTab, SettingsTab.projects);
        expect(find.byType(ProjectsSettingsView), findsOneWidget);
      });
    },
  );
  registerProjectWorkspaceTests();
}
