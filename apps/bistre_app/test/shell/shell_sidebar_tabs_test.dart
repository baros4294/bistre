import 'dart:async';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';
import 'sidebar_row_overflow_cases.dart';

Finder _txt(String s) => find.text(s);
Finder _sem(String s) => find.bySemanticsLabel(s);
const _do = pumpAct;
void _expectMonotonic(List<double> v, {required bool up}) {
  for (var i = 1; i < v.length; i++) {
    expect(
      v[i],
      up
          ? greaterThanOrEqualTo(v[i - 1] - 0.5)
          : lessThanOrEqualTo(v[i - 1] + 0.5),
    );
  }
}

bool _focusInside(WidgetTester t, Finder modal) {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return false;
  final el = t.element(modal);
  var inside = false;
  ctx.visitAncestorElements((e) => !(inside = e == el));
  return inside;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'sidebar toggles cleanly in LTR and RTL and keeps controls accessible',
    (t) async {
      for (final rtl in const [false, true]) {
        final (gw, _, _) = seedThreadPair('Chat', 'Other', firstMsg: 'hello');
        gw.threads.removeWhere((x) => x.title == 'Other');
        await withShell(t, gw: gw, locale: rtl ? 'ar' : 'en', (s) async {
          expect(s.controller.sidebarOpen, isTrue);
          expect(find.byType(FolioSidebar), findsOneWidget);
          await _do(t, s.controller.toggleSidebar);
          expect(s.controller.sidebarOpen, isFalse);
          expect(find.byType(FolioSidebar), findsNothing);
          await _do(t, s.controller.toggleSidebar);
          expect(s.controller.sidebarOpen, isTrue);
          expect(find.byType(FolioSidebar), findsOneWidget);
        });
      }
      await withShell(t, (s) async {
        final tog = _sem(s.t(L10nKey.sidebarToggle)),
            set = _sem(s.t(L10nKey.sidebarSettings));
        final sem = t.ensureSemantics();
        await t.pumpAndSettle();
        expect(tog, findsOne);
        expect(t.widgetList(set).length, greaterThanOrEqualTo(1));
        await _do(t, s.controller.toggleSidebar);
        expect(find.byType(FolioSidebar), findsNothing);
        expect(tog, findsOne);
        expect(t.widgetList(set).length, greaterThanOrEqualTo(1));
        await _do(t, s.controller.toggleSidebar);
        expect(find.byType(FolioSidebar), findsOneWidget);
        sem.dispose();
      });
    },
  );

  testWidgets('Studio toggles composer cleanly in LTR and RTL', (t) async {
    for (final rtl in const [false, true]) {
      await withShell(t, locale: rtl ? 'ar' : 'en', (s) async {
        expect(s.controller.studioPaneOpen, isFalse);
        for (final (wantOpen, opening) in const [
          (true, true),
          (false, false),
        ]) {
          final c = await sampleStudioToggle(t, s);
          expect(s.controller.studioPaneOpen, wantOpen);
          final shift = (c.last - c.first).abs();
          expect(shift, greaterThan(50));
          _expectMonotonic(c, up: opening ? rtl : !rtl);
        }
      });
    }
  });

  testWidgets(
    'Tab stays inside command palette, returns focus, and SidebarDock glides on reopen',
    (t) async {
      await withShell(t, (s) async {
        final comp = find.byType(EditableText).last;
        await _do(t, () => t.tap(comp), false);
        final focus = t.widget<EditableText>(comp).focusNode;
        expect(focus.hasFocus, isTrue);
        await _do(t, s.controller.toggleCommandPalette);
        final modal = find.byType(FolioModalBackdrop);
        for (var i = 0; i < 12; i++) {
          await _do(t, () => t.sendKeyEvent(LogicalKeyboardKey.tab), false);
          expect(_focusInside(t, modal), isTrue);
        }
        await _do(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        expect(
          (s.controller.commandPaletteOpen, focus.hasFocus),
          (false, true),
        );
      });
      final widths = <double>[],
          setOpen = await pumpTrailingSidebarDock(t, widths);
      final panel = find.byKey(const Key('panel'));
      expect(t.getTopLeft(panel).dx, 560);
      setOpen(false);
      await t.pump(const Duration(milliseconds: 40));
      setOpen(true);
      widths.clear();
      await pumpFrames(t, 8);
      await t.pumpAndSettle();
      expect(t.getTopLeft(panel).dx, 560);
      expect(widths.last, closeTo(560, 0.01));
      for (var i = 1; i < widths.length; i++)
        expect(widths[i], lessThanOrEqualTo(widths[i - 1] + 0.01));
    },
  );

  testWidgets('bulk close empty tabs, pin/budget controls, and tools popover', (
    t,
  ) async {
    await withShell(t, (s) async {
      final c = s.controller;
      await c.submitPassage('Keep this active thread');
      await t.pump(const Duration(milliseconds: 200));
      await c.createNewFolio();
      final asst = ensureAssistantNode(s);
      await c.selectThread(c.activeThread!.id);
      await c.threadBranchController.togglePinNode(asst.id);
      await c.threadBranchController.setActiveChatSpendLimitMicros(2500000);
      expect(
        (c.isNodePinned(asst.id), c.activeChatSpendLimitMicros),
        (true, 2500000),
      );
      expect(
        (
          c.threadWorkspaceController.toolPermissionFor('agent_delegate'),
          c.threadWorkspaceController.toolPermissionFor('shell'),
        ),
        ('off', 'ask'),
      );
      await _do(
        t,
        () => c.threadWorkspaceController.setToolPermission('shell', 'off'),
      );
      expect(c.threadWorkspaceController.toolPermissionFor('shell'), 'off');
      await tapSettled(t, find.byType(ComposerAddControl));
      await tapSettled(t, find.byKey(const Key('composer_add_tools')));
      expect(_txt(s.t(L10nKey.chatToolsTitle)), findsOne);
      expect(_txt(s.t(L10nKey.chatToolsWebSearch)), findsOne);
    });
  });

  testWidgets(
    'FolioTopBanner, FolioToastBanner, SidebarDock, MessageNavRail, and 300-chat sidebar',
    (t) async {
      var dismissed = false, jumped = -1;
      final ui = buildOverlayShowcase(
        onDismiss: () => dismissed = true,
        onJump: (i) => jumped = i,
      );
      final l10n = await pumpFresh(t, ui, settle: true);
      expect(_txt('Update v$kTestNextVersion is available'), findsOne);
      expect(_txt('Connection OK'), findsOne);
      await tapSettled(t, _sem(l10n.t(L10nKey.chatNavMap)));
      await tapSettled(t, find.textContaining('First user prompt'));
      const msg = ToastMessage(
        L10nKey.toastProviderConnectionOk,
        args: {'durationMs': 300, 'count': 12},
        tone: ToastTone.ok,
      );
      expect((jumped, msg.tone, dismissed), (0, ToastTone.ok, false));
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 0; i < 300; i++)
        await gw.createThread('Synthetic Chat $i', 'chat');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_test');
      final bar = FolioSidebar(controller: ctrl, onSelectThreadComplete: () {});
      await pumpFresh(
        t,
        SizedBox(width: 280, height: 700, child: bar),
        settle: true,
      );
      expect(_txt('Synthetic Chat 299'), findsOne);
      expect(_txt('Synthetic Chat 0'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'margin wheel scrolls feed, tabs switch on close, user name labels messages, rebuilds isolated',
    (t) async {
      await withShell(t, gw: seedRichFeedGateway(), (s) async {
        await _do(t, () => t.view.physicalSize = const Size(1320, 520));
        final c = s.controller, pos = feedScrollPos(t);
        expect(pos.maxScrollExtent, greaterThan(0));
        expect(pos.pixels, moreOrLessEquals(pos.maxScrollExtent));
        final r = t.getRect(find.byType(FolioMessageFeed));
        final ptr = TestPointer(1, PointerDeviceKind.mouse)
          ..hover(Offset(r.right - 24, r.center.dy));
        final before = pos.pixels;
        await t.sendEventToBinding(ptr.scroll(const Offset(0, -240)));
        await t.pumpAndSettle();
        expect(pos.pixels, lessThan(before));
        await _do(t, () => pos.jumpTo(0));
        final ana = find.textContaining(
          'Ana Lima',
          findRichText: true,
          skipOffstage: false,
        );
        expect(ana, findsNothing);
        await c.applySettingMutation(
          const EngineSettingMutation.textValue(
            'user_display_name',
            'Ana Lima',
          ),
        );
        await t.pumpAndSettle();
        expect(ana, findsWidgets);
        var rootSig = 0, sideB = 0, feedB = 0;
        void onAppear() => rootSig++;
        c.appearance.addListener(onAppear);
        final prev = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (e, _) {
          if (e.widget is FolioSidebar) sideB++;
          if (e.widget is FolioMessageFeed) feedB++;
        };
        addTearDown(() => debugOnRebuildDirtyWidget = prev);
        await _do(t, () => c.showToast(L10nKey.toastCopied), false);
        expect(_txt(s.t(L10nKey.toastCopied)), findsOne);
        await _do(t, c.dismissToast, false);
        for (final q in const ['h', 'he', 'hel']) {
          unawaited(c.updateSearch(q));
          await t.pump();
        }
        await t.pump(FolioController.searchDebounce);
        await t.pumpAndSettle();
        expect(c.threadSearchController.searchQuery, 'hel');
        await c.updateSearch('');
        expect(rootSig, 0);
        c.appearance.removeListener(onAppear);
        c.composerDraftController.scheduleDraftSave('a draft');
        await _do(t, c.flushPendingDraft, false);
        s.gateway.emit(
          DraftSavedEvent(threadId: c.activeThread!.id, updatedAtMs: 0),
        );
        await t.pump();
        expect((c.draftSavedState.value, sideB), (true, 0));
        feedB = 0;
        for (final q in const ['c', 'ch'])
          await _do(t, () => c.setSidebarFilter(q), false);
        expect(feedB, 0);
        debugOnRebuildDirtyWidget = prev;
        final first = c.activeThread!.id,
            second = c.threads.firstWhere((x) => x.id != first).id;
        await c.selectThread(second);
        expect(c.activeThread?.id, second);
        await c.selectThread(first);
        expect(c.activeThread?.id, first);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane paginates active branch live, RunsDockPanel hydrates Next Request, and ChatFilesTab derives line bounds',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final b = gw.seedThread(title: 'Secondary', updatedAtMs: 1000);
      final rootB = gw.seedNode(threadId: b.id, role: 'user', content: 'Ask B');
      gw.seedNode(
        threadId: b.id,
        parentId: rootB.id,
        role: 'assistant',
        content: 'Old sibling branch',
      );
      gw.seedNode(
        threadId: b.id,
        parentId: rootB.id,
        role: 'assistant',
        content: 'Active branch reply',
      );
      gw.on<EngineInspectedRequest>('inspectNextRequest', (c) {
        final tid = c.args['threadId'] as String? ?? '';
        return EngineInspectedRequest(
          method: 'POST',
          url: 'https://api.example.test',
          dialect: 'openai_chat',
          model: 'test-chat-model',
          headers: const <(String, String)>[],
          bodyJson: '{"thread":"$tid"}',
        );
      });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        // RunsDockPanel refreshes Next Request automatically across thread switches.
        c.toggleStudioPane();
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.studioTabPrompt)));
        await pumpFrames(t);
        expect(
          c.threadWorkspaceController.inspectedRequest?.bodyJson,
          '{"thread":"${a.id}"}',
        );
        await c.selectThread(b.id);
        await pumpFrames(t);
        expect(
          c.threadWorkspaceController.inspectedRequest?.bodyJson,
          '{"thread":"${b.id}"}',
        );

        // ChatFilesTab resolves actual hunk/read bounds rather than hardcoding L1-L20.
        final cp = EngineCheckpoint(
          id: 'cp-1',
          threadId: b.id,
          filePath: 'lib/app.dart',
          preHashBlake3: 'aaaa1111',
          postHashBlake3: 'bbbb2222',
          createdAtMs: 1000,
        );
        final diffRange = resolveCheckpointLineRange(cp, <ToolActivityEntry>[
          const ToolActivityEntry(
            id: 't1',
            toolName: 'edit',
            summary: 'edit lib/app.dart',
            status: 'completed',
            checkpointId: 'cp-1',
            diffText: '@@ -40,3 +42,7 @@\n+line',
          ),
        ], const <EngineNode>[]);
        final emptyRange = resolveCheckpointLineRange(
          cp,
          const <ToolActivityEntry>[],
          const <EngineNode>[],
        );
        expect(diffRange, 'L42-L48');
        expect(emptyRange, isEmpty);
      });
    },
  );

  testWidgets(
    'InlineTitleEditor and FolioSidebar restore focus after rename commit and cancel without stealing blur focus',
    (t) async {
      await withShell(t, (s) async {
        Finder inWidget<W>(Finder m) =>
            find.descendant(of: find.byType(W), matching: m);
        final headerBtn = inWidget<InlineTitleEditor>(
          find.byType(HeaderPressable),
        );
        bool? headerFocused() =>
            t.widget<HeaderPressable>(headerBtn).focusNode?.hasFocus;
        await tapSettled(t, headerBtn);
        await t.enterText(
          inWidget<InlineTitleEditor>(find.byType(EditableText)),
          'Renamed Header',
        );
        await t.testTextInput.receiveAction(TextInputAction.done);
        await t.pumpAndSettle();
        expect(
          (s.controller.activeThread?.title, headerFocused()),
          ('Renamed Header', true),
        );

        await tapSettled(t, headerBtn);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(headerFocused(), isTrue);

        await tapSettled(t, headerBtn);
        final composer = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        await tapSettled(t, composer);
        expect(
          (
            t.widget<EditableText>(composer).focusNode.hasFocus,
            headerFocused(),
          ),
          (true, false),
        );

        final sidebarTile = inWidget<FolioSidebar>(find.byType(ThreadListTile));
        bool? tileFocused() =>
            t.widget<ThreadListTile>(sidebarTile.first).focusNode?.hasFocus;
        t.widget<ThreadListTile>(sidebarTile.first).focusNode?.requestFocus();
        await t.pumpAndSettle();
        Future<void> startSidebarRename() async {
          await tapSettled(
            t,
            find.descendant(
              of: sidebarTile.first,
              matching: iconButtonByLabel(s.t(L10nKey.shellHeaderChatActions)),
            ),
          );
          await tapSettled(t, find.text(s.t(L10nKey.threadRename)));
        }

        await startSidebarRename();
        await t.enterText(
          inWidget<FolioSidebar>(find.byType(EditableText)).last,
          'Sidebar Renamed',
        );
        await tapSettled(
          t,
          inWidget<FolioSidebar>(iconButtonByLabel(s.t(L10nKey.threadSave))),
        );
        expect(
          (s.controller.activeThread?.title, tileFocused()),
          ('Sidebar Renamed', true),
        );

        await startSidebarRename();
        await tapSettled(
          t,
          inWidget<FolioSidebar>(iconButtonByLabel(s.t(L10nKey.threadCancel))),
        );
        expect(tileFocused(), isTrue);
      });
    },
  );

  testWidgets(
    'persisted assistant sidebarTab restores Assistant tab and sidebar shows three tabs',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.kvMeta['settings.ui_prefs'] = '{"sidebarTab":"assistant"}';
      await withShell(t, gw: gw, (s) async {
        expect(SidebarTab.values, <SidebarTab>[
          SidebarTab.assistant,
          SidebarTab.chat,
          SidebarTab.pinned,
        ]);
        expect(s.controller.sidebarTab, SidebarTab.assistant);
        expect(SidebarTab.fromStorage('assistant'), SidebarTab.assistant);
        expect(SidebarTab.fromStorage('pinned'), SidebarTab.pinned);
        expect(SidebarTab.fromStorage('unknown'), SidebarTab.chat);
        expect(find.byType(FolioSidebar), findsOneWidget);
        expect(_txt(s.t(L10nKey.sidebarTabAssistant)), findsOne);
        expect(_txt(s.t(L10nKey.sidebarTabChat)), findsOne);
        expect(_txt(s.t(L10nKey.sidebarTabPinned)), findsOne);
        expect(
          find.byKey(const Key('sidebar_add_assistant_btn')),
          findsOneWidget,
        );
        expect(find.byType(AssistantListTile), findsWidgets);
      });
    },
  );

  testWidgets(
    'Assistant tab supports create, edit, duplicate, and confirmed delete with last-assistant guard',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        await tapSettled(t, _txt(s.t(L10nKey.sidebarTabAssistant)));
        expect(s.controller.sidebarTab, SidebarTab.assistant);
        expect(s.controller.assistants.length, 1);

        // Create a custom assistant via the modal editor.
        await tapSettled(t, find.byKey(const Key('sidebar_add_assistant_btn')));
        expect(
          find.byKey(const Key('assistant_editor_dialog')),
          findsOneWidget,
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_name_input')),
            matching: find.byType(EditableText),
          ),
          'Editor Bot',
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_subtitle_input')),
            matching: find.byType(EditableText),
          ),
          'Tight prose reviewer',
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_prompt_input')),
            matching: find.byType(EditableText),
          ),
          'Keep replies concise and concrete.',
        );
        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_sampling_toggle')),
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_temp_input')),
            matching: find.byType(EditableText),
          ),
          '0.4',
        );
        await tapSettled(t, find.byKey(const Key('assistant_editor_save_btn')));
        expect(find.byKey(const Key('assistant_editor_dialog')), findsNothing);
        expect(s.controller.assistants.length, 2);
        final created = s.controller.assistants.last;
        expect((created.name, created.temperatureMilli), ('Editor Bot', 400));

        // Edit the created assistant and duplicate it.
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer();
        Future<void> openAssistantMenu(String name) async {
          await mouse.moveTo(
            t.getCenter(
              find.descendant(
                of: find.byType(FolioSidebar),
                matching: _txt(name),
              ),
            ),
          );
          await t.pumpAndSettle();
          await tapSettled(
            t,
            iconButtonByLabel(
              joinSemanticsLabel(name, s.t(L10nKey.chatActionMore)),
            ),
          );
        }

        await openAssistantMenu('Editor Bot');
        await tapSettled(
          t,
          _txt(
            s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Editor Bot'}),
          ),
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_name_input')),
            matching: find.byType(EditableText),
          ),
          'Copy Editor',
        );
        await tapSettled(t, find.byKey(const Key('assistant_editor_save_btn')));
        expect(s.controller.assistants.last.name, 'Copy Editor');

        await openAssistantMenu('Copy Editor');
        await tapSettled(
          t,
          _txt(
            s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Copy Editor'}),
          ),
        );
        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_duplicate_btn')),
        );
        expect(s.controller.assistants.length, 3);

        // Hover row to reveal hover-gated overflow trigger, then delete via confirmation dialog.
        await openAssistantMenu('Copy Editor');
        await tapSettled(
          t,
          _txt(
            s.t(L10nKey.settingsAssistantsDeleteNamed, {'name': 'Copy Editor'}),
          ),
        );
        await tapSettled(t, find.byKey(const Key('bistre_confirm_accept')));
        expect(s.controller.assistants.length, 2);

        // Delete the duplicated copy via the editor dialog confirm modal.
        final copyName = s.t(L10nKey.settingsAssistantsCopyName, {
          'name': 'Copy Editor',
        });
        await openAssistantMenu(copyName);
        await tapSettled(
          t,
          _txt(s.t(L10nKey.settingsAssistantsEditNamed, {'name': copyName})),
        );
        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_delete_btn')),
        );
        await tapSettled(t, find.byKey(const Key('bistre_confirm_accept')));
        expect(s.controller.assistants.length, 1);
        await openAssistantMenu('Default');
        expect(
          _txt(s.t(L10nKey.settingsAssistantsDeleteNamed, {'name': 'Default'})),
          findsNothing,
        );
      });
    },
  );

  testWidgets(
    'deleting active assistant refreshes cached threads, keeps fallback selection, and guards createNewFolio',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.assistants.add(
        const EngineAssistant(
          id: 'custom_active',
          name: 'Active Custom',
          roleSubtitle: 'Owned active chat',
          systemPrompt: 'Be concise.',
          defaultMode: 'act',
          badgeCode: 'AC',
          iconSlug: 'assistant',
          isBuiltin: false,
          createdAtMs: 20,
        ),
      );
      gw.threads
        ..clear()
        ..addAll(const <EngineThread>[
          EngineThread(
            id: 'thread-active',
            workspaceId: 'ws-default',
            title: 'Active custom thread',
            mode: 'act',
            assistantId: 'custom_active',
            createdAtMs: 10,
            updatedAtMs: 20,
          ),
          EngineThread(
            id: 'thread-other',
            workspaceId: 'ws-default',
            title: 'Other custom thread',
            mode: 'act',
            assistantId: 'custom_active',
            createdAtMs: 5,
            updatedAtMs: 10,
          ),
        ]);
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await tapSettled(t, _txt(s.t(L10nKey.sidebarTabAssistant)));
        expect(ctrl.activeThread?.assistantId, 'custom_active');
        expect(ctrl.activeAssistantId, 'custom_active');

        expect(
          await ctrl.assistantCatalogController.deleteAssistant(
            'custom_active',
          ),
          isTrue,
        );
        await t.pumpAndSettle();

        expect(ctrl.activeThread?.assistantId, 'default_assistant');
        expect(ctrl.activeAssistantId, 'default_assistant');
        final defaultTile = t.widget<AssistantListTile>(
          find.byType(AssistantListTile).first,
        );
        expect(defaultTile.isSelected, isTrue);

        // Switching to another cached thread previously owned by the deleted assistant
        // must not restore the deleted assistantId.
        await ctrl.selectThread('thread-other');
        await t.pumpAndSettle();
        expect(ctrl.activeThread?.assistantId, 'default_assistant');
        expect(ctrl.activeAssistantId, 'default_assistant');

        // Creating a new folio persists the fallback ID, and explicit missing IDs are guarded.
        await ctrl.createNewFolio();
        expect(ctrl.activeThread?.assistantId, 'default_assistant');
        await ctrl.createNewFolio(assistantId: 'missing_deleted_id');
        expect(ctrl.activeThread?.assistantId, 'default_assistant');
      });
    },
  );

  testWidgets(
    'AssistantEditorDialog scopes ModelPickerField, clears stale model, validates inline, and shows controller diagnostic',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..providers.add(
          const EngineProvider(
            id: 'prov-alt',
            name: 'Alt Provider',
            dialect: 'openai_compatible',
            baseUrl: 'https://alt.example/v1',
            defaultModel: 'test-reasoning-model',
            keyHint: '••••alt1',
            hasApiKey: true,
            isEnabled: true,
            isBuiltin: false,
            useServerStateCache: false,
            createdAtMs: 10,
            updatedAtMs: 10,
          ),
        )
        ..assistants.add(
          const EngineAssistant(
            id: 'custom_stale',
            name: 'Stale Bot',
            roleSubtitle: 'Stale provider',
            systemPrompt: '',
            defaultMode: 'act',
            badgeCode: 'SB',
            iconSlug: 'assistant',
            defaultProviderId: 'deleted-provider',
            defaultModelId: 'stale-model',
            isBuiltin: false,
            createdAtMs: 25,
          ),
        )
        ..on<List<EngineProviderModel>>(
          'listCachedModels',
          (c) => c.arg(0) == 'prov-alt'
              ? const <EngineProviderModel>[
                  EngineProviderModel(
                    id: 'test-reasoning-model',
                    displayName: 'Test Reasoning',
                  ),
                ]
              : const <EngineProviderModel>[
                  EngineProviderModel(
                    id: 'test-chat-model',
                    displayName: 'Test Chat',
                  ),
                ],
        );
      await withShell(t, gw: gw, (s) async {
        await tapSettled(t, _txt(s.t(L10nKey.sidebarTabAssistant)));
        // Editing an assistant whose saved provider no longer exists clears its model.
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer();
        await mouse.moveTo(
          t.getCenter(
            find.descendant(
              of: find.byType(FolioSidebar),
              matching: _txt('Stale Bot'),
            ),
          ),
        );
        await t.pumpAndSettle();
        await tapSettled(
          t,
          iconButtonByLabel(
            joinSemanticsLabel('Stale Bot', s.t(L10nKey.chatActionMore)),
          ),
        );
        await tapSettled(
          t,
          _txt(s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Stale Bot'})),
        );
        final stalePicker = t.widget<ModelPickerField>(
          find.byType(ModelPickerField),
        );
        expect(stalePicker.providerId, isEmpty);
        expect(stalePicker.textController.text, isEmpty);
        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_cancel_btn')),
        );

        // Create flow: inline validation instead of silent save disabling.
        await tapSettled(t, find.byKey(const Key('sidebar_add_assistant_btn')));
        await tapSettled(t, find.byKey(const Key('assistant_editor_save_btn')));
        expect(
          _txt(s.t(L10nKey.settingsAssistantsNameRequired)),
          findsOneWidget,
        );

        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_sampling_toggle')),
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_temp_input')),
            matching: find.byType(EditableText),
          ),
          '3.5',
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_max_tokens_input')),
            matching: find.byType(EditableText),
          ),
          '0',
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_top_p_input')),
            matching: find.byType(EditableText),
          ),
          '1.5',
        );
        await t.pumpAndSettle();
        expect(
          _txt(s.t(L10nKey.settingsAssistantsTemperatureInvalid)),
          findsOneWidget,
        );
        expect(
          _txt(s.t(L10nKey.settingsAssistantsMaxTokensInvalid)),
          findsOneWidget,
        );
        expect(
          _txt(s.t(L10nKey.settingsAssistantsTopPInvalid)),
          findsOneWidget,
        );

        // Fix fields, pick provider + model, then switch provider and verify model clears.
        await t.enterText(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_name_input')),
            matching: find.byType(EditableText),
          ),
          'Validated Bot',
        );
        for (final k in const [
          'assistant_editor_temp_input',
          'assistant_editor_max_tokens_input',
          'assistant_editor_top_p_input',
        ]) {
          await t.enterText(
            find.descendant(
              of: find.byKey(Key(k)),
              matching: find.byType(EditableText),
            ),
            '',
          );
        }
        await tapVisible(
          t,
          find.byKey(const Key('assistant_editor_provider_dropdown')),
        );
        await tapSettled(t, _txt('OpenAI').last);
        final pickerAfterP1 = t.widget<ModelPickerField>(
          find.byType(ModelPickerField),
        );
        expect(pickerAfterP1.providerId, 'openai');
        pickerAfterP1.textController.text = 'test-chat-model';
        await t.pumpAndSettle();

        await tapVisible(
          t,
          find.byKey(const Key('assistant_editor_provider_dropdown')),
        );
        await t.enterText(
          find.descendant(
            of: find.byKey(
              const ValueKey<String>('bistre_dropdown_search_input'),
            ),
            matching: find.byType(EditableText),
          ),
          'alt',
        );
        await t.pumpAndSettle();
        await tapSettled(t, _txt('Alt Provider').last);
        final pickerAfterP2 = t.widget<ModelPickerField>(
          find.byType(ModelPickerField),
        );
        expect(pickerAfterP2.providerId, 'prov-alt');
        expect(pickerAfterP2.textController.text, isEmpty);

        // Save failure renders controller.lastDiagnosticKey instead of hardcoded storage error.
        gw.on<EngineAssistant>(
          'createAssistant',
          (_) => throw StateError('diag.provider.rate_limited'),
        );
        await tapSettled(t, find.byKey(const Key('assistant_editor_save_btn')));
        expect(
          find.descendant(
            of: find.byKey(const Key('assistant_editor_error_banner')),
            matching: _txt(s.t(L10nKey.diagProviderRateLimited)),
          ),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Pinned tab filters pinned replies by sidebar search query and restores on clear',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'General Chat', updatedAtMs: 2000);
      final n1 = gw.seedNode(
        threadId: th.id,
        role: 'assistant',
        content: 'SQLite WAL checkpoint tuning',
      );
      final n2 = gw.seedNode(
        threadId: th.id,
        parentId: n1.id,
        role: 'assistant',
        content: 'Markdown table renderer notes',
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await c.threadBranchController.togglePinNode(n1.id);
        await c.threadBranchController.togglePinNode(n2.id);
        await t.pumpAndSettle();

        await tapSettled(t, _txt(s.t(L10nKey.sidebarTabPinned)));
        final pinnedList = find.byType(SidebarPinnedList);
        expect(pinnedList, findsOneWidget);
        expect(
          find.descendant(
            of: pinnedList,
            matching: _txt('SQLite WAL checkpoint tuning'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pinnedList,
            matching: _txt('Markdown table renderer notes'),
          ),
          findsOneWidget,
        );

        final filterField = find.descendant(
          of: find.byType(FolioSidebar),
          matching: find.byType(QuillInput),
        );
        await t.enterText(filterField, 'WAL');
        await t.pumpAndSettle();
        expect(
          find.descendant(
            of: pinnedList,
            matching: _txt('SQLite WAL checkpoint tuning'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pinnedList,
            matching: _txt('Markdown table renderer notes'),
          ),
          findsNothing,
        );
        expect(c.pinnedNodes.length, 2);
        expect(c.filteredPinnedNodes.length, 1);

        await t.enterText(filterField, 'unmatched-token');
        await t.pumpAndSettle();
        expect(find.byType(SidebarEmptyListState), findsOneWidget);

        await t.enterText(filterField, '');
        await t.pumpAndSettle();
        expect(c.filteredPinnedNodes.length, 2);
        expect(
          find.descendant(
            of: pinnedList,
            matching: _txt('Markdown table renderer notes'),
          ),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'AssistantEditorDialog stacks sampling fields on narrow viewport and high text scale',
    (t) async {
      for (final scenario in const [
        (layout: ShellLayout.phone, scale: 1.0),
        (layout: ShellLayout.desktop, scale: 1.6),
      ]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        await withShell(
          t,
          gw: gw,
          layout: scenario.layout,
          scale: scenario.scale,
          (s) async {
            if (_txt(s.t(L10nKey.sidebarTabAssistant)).evaluate().isEmpty) {
              await tapSettled(
                t,
                iconButtonByLabel(s.t(L10nKey.sidebarToggle)).first,
              );
            }
            await tapSettled(t, _txt(s.t(L10nKey.sidebarTabAssistant)));
            await tapSettled(
              t,
              find.byKey(const Key('sidebar_add_assistant_btn')),
            );
            final samplingToggle = find.byKey(
              const Key('assistant_editor_sampling_toggle'),
            );
            await t.ensureVisible(samplingToggle);
            await tapSettled(t, samplingToggle);
            final tempTop = t
                .getTopLeft(
                  find.byKey(const Key('assistant_editor_temp_input')),
                )
                .dy;
            final maxTop = t
                .getTopLeft(
                  find.byKey(const Key('assistant_editor_max_tokens_input')),
                )
                .dy;
            final topPTop = t
                .getTopLeft(
                  find.byKey(const Key('assistant_editor_top_p_input')),
                )
                .dy;
            expect(tempTop, lessThan(maxTop));
            expect(maxTop, lessThan(topPTop));
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'FolioSidebar inline rename focuses post-frame with full selection and Escape cancels without bubbling',
    (t) async {
      for (final scenario in const [
        (locale: 'en', scale: 1.0, theme: 'light'),
        (locale: 'en', scale: 2.0, theme: 'light'),
        (locale: 'ar', scale: 2.0, theme: 'dark'),
      ]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final th = gw.seedThread(title: 'Quarterly Notes', updatedAtMs: 2000);
        await withShell(
          t,
          gw: gw,
          locale: scenario.locale,
          scale: scenario.scale,
          (s) async {
            if (scenario.theme == 'dark') {
              await s.controller.applySettingMutation(
                const EngineSettingMutation.textValue('theme', 'dark'),
                quiet: true,
              );
              await t.pumpAndSettle();
            }
            gw.emit(RunStartedEvent(threadId: th.id, nodeId: 'live-1'));
            await pumpFrames(t, 4);

            final sidebar = find.byType(FolioSidebar);
            final tile = find.descendant(
              of: sidebar,
              matching: find.byType(ThreadListTile),
            );
            await t.tap(
              find.descendant(
                of: tile.first,
                matching: iconButtonByLabel(
                  s.t(L10nKey.shellHeaderChatActions),
                ),
              ),
            );
            await pumpFrames(t, 4);
            await t.tap(find.text(s.t(L10nKey.threadRename)));
            await pumpFrames(t, 4);

            final renameField = find
                .descendant(of: sidebar, matching: find.byType(EditableText))
                .last;
            final editable = t.widget<EditableText>(renameField);
            expect(editable.focusNode.hasFocus, isTrue);
            expect(
              editable.controller.selection,
              const TextSelection(baseOffset: 0, extentOffset: 15),
            );

            await t.sendKeyEvent(LogicalKeyboardKey.escape);
            await pumpFrames(t, 4);
            expect(s.controller.activeThread?.title, 'Quarterly Notes');
            expect(
              t.widget<ThreadListTile>(tile.first).focusNode?.hasFocus,
              isTrue,
            );
            expect(gw.callsTo('cancelRun'), isEmpty);
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );

  registerSidebarRowOverflowTests();
}
