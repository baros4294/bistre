import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/overlays/overlay_focus_trap.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_fixtures.dart' show isNavRailVisible;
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
        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        Future<void> tapSend(String text) async {
          await t.enterText(_composerEditable(), text);
          await t.pump();
          await t.tap(sendBtn);
          await pumpFrames(t, 2);
        }

        final srcThread = s.controller.activeThread!.id;
        await tapSend('/compare');
        expect(find.byType(BranchCompareCanvas), findsNothing);
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);

        await tapSend('/rewind');
        expect(s.controller.rewindMenuOpen, isTrue);
        s.controller.closeRewindMenu();
        await pumpFrames(t, 2);

        final forkTarget = s.controller.visibleBranchNodes.last.id;
        await tapSend('/fork');
        expect(gw.callsTo('forkThread').single.args['nodeId'], forkTarget);

        await s.controller.selectThread(srcThread);
        await pumpFrames(t, 2);
        await tapSend('/continue');
        expect(gw.callsTo('continueTurn'), hasLength(1));

        await tapSend('/clear');
        expect(s.controller.visibleBranchNodes, isEmpty);

        for (final guarded in const ['/fork', '/rewind', '/continue']) {
          await tapSend(guarded);
        }
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);

        await tapSend('/etc/hosts');
        expect(gw.callsTo('sendAndStreamReply'), hasLength(1));
      });
    },
  );

  testWidgets(
    'Slash /clear copy matches non-destructive new-chat behavior and slash labels are unique',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final origId = s.controller.activeThread!.id;
        await t.tap(_composerEditable());
        await t.enterText(_composerEditable(), '/');
        await pumpFrames(t, 2);
        final menu = t.widget<ComposerTriggerMenu>(
          find.byType(ComposerTriggerMenu),
        );
        final clearItem = menu.items.singleWhere((i) => i.token == '/clear');
        expect(clearItem.description, s.t(L10nKey.composerSlashClearDesc));
        expect(clearItem.icon, BistreUiIcon.newChat);
        final labels = menu.items.map((i) => i.label).toList();
        final descs = menu.items.map((i) => i.description).toList();
        expect(labels.toSet().length, labels.length);
        expect(descs.toSet().length, descs.length);

        await t.enterText(_composerEditable(), '/clear');
        await t.pump();
        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await t.tap(sendBtn);
        await pumpFrames(t, 2);
        expect(s.controller.activeThread!.id, isNot(origId));
        expect(s.controller.visibleBranchNodes, isEmpty);
        expect(s.controller.threads.any((th) => th.id == origId), isTrue);
      });
    },
  );

  testWidgets(
    'Inline branch pager and /compare toggle side-by-side comparison and switch sibling branches',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Forked Folio', updatedAtMs: 2000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Compare WAL checkpoint options',
      );
      final b1 = gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Branch one uses passive WAL checkpoints.',
      );
      final b2 = gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Branch two uses dedicated writer actor checkpoints.',
      );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        expect(s.controller.visibleBranchNodes.last.id, b2.id);

        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await t.enterText(_composerEditable(), '/compare');
        await t.pump();
        await t.tap(sendBtn);
        await pumpFrames(t, 14);

        expect(find.byType(BranchCompareCanvas), findsOneWidget);
        expect(s.controller.isComparingBranch(u.id), isTrue);
        expect(
          find.descendant(
            of: find.byType(BranchCompareCanvas),
            matching: find.textContaining('Branch one uses passive'),
          ),
          findsOneWidget,
        );

        await t.tap(find.text(s.t(L10nKey.chatBranchCompareSwitch)));
        await pumpFrames(t, 4);
        expect(s.controller.visibleBranchNodes.last.id, b1.id);

        await t.tap(
          find.descendant(
            of: find.byType(BranchCompareCanvas),
            matching: iconButtonByLabel(s.t(L10nKey.chatBranchCompareClose)),
          ),
        );
        await pumpFrames(t, 2);
        expect(find.byType(BranchCompareCanvas), findsNothing);
      });
    },
  );

  testWidgets(
    'BranchCompareCanvas stacks cleanly on 320dp phone and 200% RTL without overflow',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Responsive Fork', updatedAtMs: 2000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Root question',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'First sibling response with details.',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Second sibling response with alternatives.',
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.selectThread(th.id);

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: BranchCompareCanvas(
            controller: ctrl,
            parentKey: u.id,
            activeIndex: 1,
            onSelectBranch: (_) {},
            onClose: () {},
          ),
        ),
        size: const Size(320, 640),
        locale: 'ar',
        textScale: 2.0,
        settle: true,
      );
      expect(find.byType(BranchCompareCanvas), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'jumpToPreviousUserPrompt cycles prompts inline and unified Rust action stream ranks queries',
    (t) async {
      final gw = seedTripGateway(twoTurns: true);
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final revealed = <String>[];
        s.controller.revealRequest.addListener(() {
          if (s.controller.revealRequest.value case final id?) revealed.add(id);
        });
        final userNodes = s.controller.visibleBranchNodes
            .where((n) => n.role == 'user')
            .toList();
        expect(userNodes.length, greaterThanOrEqualTo(2));

        s.controller.jumpToPreviousUserPrompt();
        s.controller.jumpToPreviousUserPrompt();
        s.controller.jumpToPreviousUserPrompt();
        expect(revealed, <String>[
          userNodes[0].id,
          userNodes[1].id,
          userNodes[0].id,
        ]);

        final trigger = parseActionTrigger('check @wal');
        expect(trigger.trigger, ActionTriggerKind.mention);
        expect(trigger.query, 'wal');

        final ranked = queryActionStream(
          trigger: ActionTriggerKind.palette,
          query: 'cmp',
          items: const <ActionItemInput>[
            ActionItemInput(
              id: 'compare',
              trigger: ActionTriggerKind.slash,
              source: ActionSourceKind.slashCommand,
              token: '/compare',
              label: 'Compare Branches',
              description: 'Inspect sibling DAG branches inline',
            ),
            ActionItemInput(
              id: 'clear',
              trigger: ActionTriggerKind.slash,
              source: ActionSourceKind.slashCommand,
              token: '/clear',
              label: 'Clear Chat',
              description: 'Start a fresh conversation',
            ),
          ],
        );
        expect(ranked.items, hasLength(1));
        expect(ranked.items.first.id, 'compare');
      });
    },
  );

  testWidgets(
    'MessageNavRail with revealOnFocus opens on Tab, keeps rail visible across Map Escape, and hides on blur',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_rail');
      final afterFocus = FocusNode(debugLabel: 'after_rail');
      final focusEvents = <bool>[];
      addTearDown(() {
        beforeFocus.dispose();
        afterFocus.dispose();
      });

      Widget focusBtn(FocusNode node, String label) => BistreInteractive(
        focusNode: node,
        onTap: () {},
        builder: (_, _, _) => InkText(label),
      );

      await pumpFresh(
        tester,
        Shortcuts(
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
          },
          child: Actions(
            actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
            child: Column(
              children: [
                focusBtn(beforeFocus, 'Before Rail'),
                MessageNavRail(
                  nodes: const <EngineNode>[
                    EngineNode(
                      id: 'n-0',
                      threadId: 't-1',
                      role: 'user',
                      content: 'First',
                      createdAtMs: 1,
                    ),
                    EngineNode(
                      id: 'n-1',
                      threadId: 't-1',
                      role: 'assistant',
                      content: 'Second',
                      createdAtMs: 2,
                    ),
                  ],
                  visible: false,
                  revealOnFocus: true,
                  reduceMotionOverride: true,
                  onFocusChanged: focusEvents.add,
                  onJumpTop: () {},
                  onJumpPrev: () {},
                  onJumpNext: () {},
                  onJumpLatest: () {},
                  onJumpToIndex: (_) {},
                ),
                focusBtn(afterFocus, 'After Rail'),
              ],
            ),
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );

      final railExclude = tester.widget<ExcludeFocus>(
        find
            .descendant(
              of: find.byType(MessageNavRail),
              matching: find.byType(ExcludeFocus),
            )
            .first,
      );
      expect(railExclude.excluding, isFalse);
      expect(isNavRailVisible(tester), isFalse);

      beforeFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(isNavRailVisible(tester), isTrue);
      expect(focusEvents.last, isTrue);

      // Tab twice more to reach the Message Map trigger (3rd of 5 rail buttons).
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final mapBtnFocus = FocusManager.instance.primaryFocus;
      expect(mapBtnFocus, isNotNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(BistreOverlayFocusTrap), findsOneWidget);
      expect(isNavRailVisible(tester), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BistreOverlayFocusTrap), findsNothing);
      expect(isNavRailVisible(tester), isTrue);
      expect(FocusManager.instance.primaryFocus, equals(mapBtnFocus));

      // Tab past the remaining two rail buttons onto afterFocus.
      for (var i = 0; i < 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(afterFocus.hasFocus, isTrue);
      expect(isNavRailVisible(tester), isFalse);
      expect(focusEvents.last, isFalse);
    },
  );

  testWidgets(
    'while_scrolling MessageNavRail reveals on focus, pauses 5s cooldown, and hides cleanly on hidden',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(
        gw,
        title: 'Keyboard rail thread',
        messages: 16,
        updatedAtMs: 2000,
        body: (i) =>
            'Turn $i with enough text to fill vertical viewport space.\nSecond line of turn $i.',
      );
      await withShell(t, gw: gw, (s) async {
        Future<void> ms(int d) => t.pump(Duration(milliseconds: d));
        Future<void> setVis(String v) async {
          await s.controller.applySettingMutation(
            EngineSettingMutation.textValue('message_nav_visibility', v),
            quiet: true,
          );
          await t.pumpAndSettle();
        }

        FocusNode firstRailButtonFocus() => Focus.of(
          t.element(
            find
                .descendant(
                  of: find.byType(MessageNavRail),
                  matching: find.byType(BistreIcon),
                )
                .first,
          ),
        );

        await setVis('while_scrolling');
        expect(isNavRailVisible(t), isFalse);

        // Idle rail reveals on keyboard focus and stays open past 5 s.
        final railFocus = firstRailButtonFocus();
        railFocus.requestFocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isTrue);
        await ms(6000);
        expect(isNavRailVisible(t), isTrue);
        expect(railFocus.hasFocus, isTrue);

        // Leaving focus hides the idle rail immediately.
        railFocus.unfocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isFalse);

        // Scroll reveals the rail; focusing pauses the 5 s cooldown until blur.
        await t.drag(find.bySubtype<CustomScrollView>(), const Offset(0, 240));
        await t.pump();
        await ms(250);
        expect(isNavRailVisible(t), isTrue);

        firstRailButtonFocus().requestFocus();
        await t.pump();
        await ms(6000);
        expect(isNavRailVisible(t), isTrue);

        firstRailButtonFocus().unfocus();
        await ms(4600);
        expect(isNavRailVisible(t), isTrue);
        await ms(800);
        expect(isNavRailVisible(t), isFalse);

        // Switching to hidden while focused re-enables ExcludeFocus and drops focus.
        firstRailButtonFocus().requestFocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isTrue);
        await setVis('hidden');
        expect(isNavRailVisible(t), isFalse);
        expect(firstRailButtonFocus().hasFocus, isFalse);
      });
    },
  );

  testWidgets(
    'installed app skills appear in / menu with Skills badge and run without a workspace',
    (t) async {
      final gw = seedTripGateway()
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'release-notes',
              description: 'Draft release notes',
              path: '/data/skills/release-notes/SKILL.md',
            ),
          ],
        )
        ..on<String>(
          'loadSkillBody',
          (c) => c.arg(0) == '/data/skills/release-notes/SKILL.md'
              ? 'Write concise release notes.'
              : '',
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        expect(s.controller.workspaceRootPath, isEmpty);
        await t.tap(_composerEditable());
        await t.enterText(_composerEditable(), '/');
        await pumpFrames(t, 4);

        final menu = t.widget<ComposerTriggerMenu>(
          find.byType(ComposerTriggerMenu),
        );
        final item = menu.items.singleWhere((i) => i.token == '/release-notes');
        expect(item.description, 'Draft release notes');
        expect(item.badge, s.t(L10nKey.skillsHubTitle));
        expect(item.badge, isNot(s.t(L10nKey.memoryTitle)));

        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await t.enterText(_composerEditable(), '/release-notes');
        await t.pump();
        await t.tap(sendBtn);
        await pumpFrames(t, 4);

        final loadCall = gw.callsTo('loadSkillBody').single;
        expect(loadCall.arg(0), '/data/skills/release-notes/SKILL.md');
        expect(loadCall.named['threadId'], s.controller.activeThread?.id);
        expect(
          t.widget<EditableText>(_composerEditable()).controller.text,
          'Write concise release notes.\n',
        );
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      });
    },
  );

  testWidgets(
    'workspace skills shadow same-named app skills and disabled app skills are excluded',
    (t) async {
      final gw = seedTripGateway()
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'review',
              description: 'Workspace review',
              path: '/ws/skills/review/SKILL.md',
            ),
            EngineSkillIndex(
              name: 'review',
              description: 'App review',
              path: '/data/skills/review/SKILL.md',
            ),
            EngineSkillIndex(
              name: 'deploy',
              description: 'Deploy checklist',
              path: '/data/skills/deploy/SKILL.md',
            ),
            EngineSkillIndex(
              name: 'off-skill',
              description: 'Disabled skill',
              path: '/data/skills/off-skill/SKILL.md',
            ),
          ],
        )
        ..on<List<EngineSkillStateEntry>>(
          'listSkillsState',
          (_) => const <EngineSkillStateEntry>[
            EngineSkillStateEntry(
              slug: 'off-skill',
              name: 'off-skill',
              description: 'Disabled skill',
              source: 'app',
              enabledGlobal: false,
              effectiveEnabled: false,
              loaded: false,
              notSent: true,
              readOnly: false,
              disableModelInvocation: false,
            ),
          ],
        )
        ..on<String>(
          'loadSkillBody',
          (c) => c.arg(0) == '/ws/skills/review/SKILL.md'
              ? 'Workspace review body'
              : 'App review body',
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        await s.controller.setWorkspaceRootPath('/ws');
        await s.controller.memoryCronController.refreshMemorySkillsAndCron();

        await t.tap(_composerEditable());
        await t.enterText(_composerEditable(), '/');
        await pumpFrames(t, 4);

        final menu = t.widget<ComposerTriggerMenu>(
          find.byType(ComposerTriggerMenu),
        );
        final reviewItems = menu.items
            .where((i) => i.token == '/review')
            .toList();
        expect(reviewItems, hasLength(1));
        expect(reviewItems.single.description, 'Workspace review');
        expect(reviewItems.single.badge, s.t(L10nKey.skillsHubTitle));
        expect(menu.items.any((i) => i.token == '/deploy'), isTrue);
        expect(menu.items.any((i) => i.token == '/off-skill'), isFalse);

        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await t.enterText(_composerEditable(), '/review');
        await t.pump();
        await t.tap(sendBtn);
        await pumpFrames(t, 4);

        expect(
          gw.callsTo('loadSkillBody').single.arg(0),
          '/ws/skills/review/SKILL.md',
        );
        expect(
          t.widget<EditableText>(_composerEditable()).controller.text,
          'Workspace review body\n',
        );
      });
    },
  );

  testWidgets(
    'failed or empty skill load preserves composer draft and shows inline notice',
    (t) async {
      final gw = seedTripGateway()
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'missing-skill',
              description: 'Deleted from disk',
              path: '/data/skills/missing-skill/SKILL.md',
            ),
          ],
        )
        ..on<String>(
          'loadSkillBody',
          (_) => throw StateError('diag.storage.not_found: skill_not_found'),
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        await t.tap(_composerEditable());
        await t.enterText(_composerEditable(), '/');
        await pumpFrames(t, 4);

        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await t.enterText(_composerEditable(), '/missing-skill');
        await t.pump();
        await t.tap(sendBtn);
        await pumpFrames(t, 4);

        expect(
          t.widget<EditableText>(_composerEditable()).controller.text,
          '/missing-skill',
        );
        expect(s.controller.lastDiagnosticKey, 'diag.storage.not_found');
        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      });
    },
  );
}
