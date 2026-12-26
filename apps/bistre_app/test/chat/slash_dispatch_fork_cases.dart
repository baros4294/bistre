import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/overlays/overlay_focus_trap.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/overlays/session_tree_overlay.dart';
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
        await tapSend('/tree');
        expect(s.controller.sessionTreeOpen, isTrue);
        s.controller.closeSessionTree();
        await pumpFrames(t, 2);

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

  testWidgets('SessionTreeOverlay fork button calls forkThread with node ID', (
    t,
  ) async {
    final gw = seedTripGateway();
    await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
      final srcThread = s.controller.activeThread!.id;
      final firstNodeId = s.controller.visibleBranchNodes.first.id;

      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/for');
      await pumpFrames(t, 2);
      final menu = t.widget<ComposerTriggerMenu>(
        find.byType(ComposerTriggerMenu),
      );
      expect(menu.items.any((i) => i.token == '/fork'), isTrue);

      s.controller.openSessionTree();
      await pumpFrames(t, 2);
      expect(find.byType(SessionTreeOverlay), findsOneWidget);

      final forkButtons = find.descendant(
        of: find.byType(SessionTreeOverlay),
        matching: iconButtonByLabel(s.t(L10nKey.chatActionBranchNewChat)),
      );
      expect(forkButtons, findsWidgets);
      await t.tap(forkButtons.first);
      await pumpFrames(t, 2);

      expect(find.byType(SessionTreeOverlay), findsNothing);
      expect(gw.callsTo('forkThread').single.args['nodeId'], firstNodeId);
      expect(s.controller.activeThread!.id, isNot(srcThread));
    });
  });

  testWidgets(
    'SessionTreeOverlay supports ArrowDown/ArrowUp, filtering, IME guard, Enter jump, and shellClose',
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

        s.controller.openSessionTree(onlyUserPrompts: true);
        await pumpFrames(t, 4);
        expect(find.byType(SessionTreeOverlay), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SessionTreeOverlay),
            matching: iconButtonByLabel(s.t(L10nKey.shellClose)),
          ),
          findsOneWidget,
        );
        expect(find.text('Close settings'), findsNothing);

        final filterFinder = find.descendant(
          of: find.byType(SessionTreeOverlay),
          matching: find.byType(EditableText),
        );
        final filterCtrl = t.widget<EditableText>(filterFinder).controller;
        String? selectedLabel() => t
            .widgetList<BistreInteractive>(
              find.descendant(
                of: find.byType(SessionTreeOverlay),
                matching: find.byType(BistreInteractive),
              ),
            )
            .where((w) => w.selected == true)
            .map((w) => w.semanticsLabel)
            .firstOrNull;

        expect(selectedLabel(), contains(userNodes[0].content));

        // ArrowDown selects second prompt; ArrowUp steps back to first; ArrowDown again to second.
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(t, 2);
        expect(selectedLabel(), contains(userNodes[1].content));

        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await pumpFrames(t, 2);
        expect(selectedLabel(), contains(userNodes[0].content));

        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(t, 2);
        expect(selectedLabel(), contains(userNodes[1].content));

        // Active IME composition suppresses Arrow and Enter navigation.
        filterCtrl.value = const TextEditingValue(
          text: 'a',
          selection: TextSelection.collapsed(offset: 1),
          composing: TextRange(start: 0, end: 1),
        );
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(t, 2);
        expect(find.byType(SessionTreeOverlay), findsOneWidget);
        expect(revealed, isEmpty);

        // Clear IME composition, filter to the second prompt, and press Enter to jump.
        final secondText = userNodes[1].content;
        await t.enterText(filterFinder, secondText.substring(0, 6));
        await pumpFrames(t, 2);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(t, 4);

        expect(find.byType(SessionTreeOverlay), findsNothing);
        expect(revealed, <String>[userNodes[1].id]);
      });
    },
  );

  testWidgets(
    'SessionTreeOverlay fallback allThreadNodes labels tool role without user display name',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Fallback Tree', updatedAtMs: 2000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Run build check',
      );
      final tool = gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'tool',
        content: 'cargo test ok',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: tool.id,
        role: 'assistant',
        content: 'Build succeeded',
      );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        await s.controller.applySettingMutation(
          const EngineSettingMutation.textValue(
            'user_display_name',
            'Ada Lovelace',
          ),
        );
        s.controller.threadStore.treeOutline = const <EngineTreeOutlineNode>[];
        s.controller.openSessionTree();
        await pumpFrames(t, 4);

        final tree = find.byType(SessionTreeOverlay);
        expect(tree, findsOneWidget);
        expect(
          find.descendant(
            of: tree,
            matching: find.text(s.t(L10nKey.shellRoleTool)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: tree, matching: find.text('Ada Lovelace')),
          findsOneWidget,
        );
        final toolRow = find.descendant(
          of: tree,
          matching: find.byWidgetPredicate(
            (w) =>
                w is BistreInteractive &&
                (w.semanticsLabel?.contains('cargo test ok') ?? false),
          ),
        );
        expect(
          t.widget<BistreInteractive>(toolRow).semanticsLabel,
          '${s.t(L10nKey.shellRoleTool)}: cargo test ok',
        );
        expect(
          t.widget<BistreInteractive>(toolRow).semanticsLabel,
          isNot(contains('Ada Lovelace')),
        );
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
        await t.drag(find.byType(CustomScrollView), const Offset(0, 240));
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
        await s.controller.refreshMemorySkillsAndCron();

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
