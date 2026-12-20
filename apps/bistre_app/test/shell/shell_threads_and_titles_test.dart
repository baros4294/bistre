import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/bistre_contrast.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

void _assertNoNestedButtons(SemanticsNode root) {
  void visit(SemanticsNode node, bool insideButton) {
    final isBtn = node.getSemanticsData().flagsCollection.isButton;
    if (isBtn && insideButton) {
      fail('Nested Semantics(button: true) found: "${node.label}"');
    }
    node.visitChildren((child) {
      visit(child, insideButton || isBtn);
      return true;
    });
  }

  visit(root, false);
}

List<String> _collectSemanticsLabels(SemanticsNode root) {
  final labels = <String>[];
  void visit(SemanticsNode node) {
    if (node.label.isNotEmpty) labels.add(node.label);
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(root);
  return labels;
}

Future<void> _withSemantics(
  WidgetTester tester,
  Future<void> Function() body,
) async {
  final handle = tester.ensureSemantics();
  try {
    await body();
  } finally {
    handle.dispose();
  }
}

SemanticsData _buttonDataOf(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData();
}

void _focusButton(WidgetTester tester, Finder buttonFinder) {
  final focusable = find.descendant(
    of: buttonFinder,
    matching: find.byType(FocusableActionDetector),
  );
  Focus.of(
    tester.element(
      find.descendant(
        of: focusable.first,
        matching: find.byType(GestureDetector),
      ),
    ),
  ).requestFocus();
}

void main() {
  testWidgets(
    'unseen completed reply stays marked unread after restart until opened',
    (t) async {
      final (gw, unseen, never, seen) = await seedUnreadRunsGateway();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller, rs = c.threadRunState;
        const idle = ThreadRunState.idle;
        expect(
          (c.activeThread?.id, rs(unseen.id), rs(seen.id), rs(never.id)),
          (seen.id, ThreadRunState.doneUnread, idle, idle),
        );
        await pumpAct(t, () => c.selectThread(unseen.id), false);
        expect(
          (
            rs(unseen.id),
            await gw.getKvMeta('thread.last_viewed_rev:${unseen.id}'),
          ),
          (idle, '1'),
        );
      });
    },
  );

  testWidgets(
    'title generation dispatches, surfaces failures, follows direction, and uses locale',
    (t) async {
      const det = FolioController.extractDiagnosticDetail;
      const p = 'diag.provider.request_failed:http_400;reason=';
      expect(
        det(StateError('AnyhowException(${p}Step list required)')),
        'http_400;reason=Step list required',
      );
      expect(
        FolioController.extractDiagnosticReason(
          det('Exception: ${p}Field (x) invalid'),
        ),
        'Field (x) invalid',
      );
      expect(
        det('AnyhowException(diag.ota.verify_failed:sig_mismatch)'),
        'sig_mismatch',
      );

      final gw1 = seedTitleGen(
        title: 'Freshly Generated Title',
        msgs: const [
          'Tell me about Rust traits',
          'Traits define shared behavior.',
        ],
      );
      await withShell(t, gw: gw1, (s) async {
        final regen = iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle));
        expect(regen, findsAtLeastNWidgets(1));
        await tapVisible(t, regen.first);
        expect(gw1.callsTo('generateThreadTitle'), hasLength(1));
        expect(s.controller.activeThread?.title, 'Freshly Generated Title');
        expect(find.text('Freshly Generated Title'), findsWidgets);
      });
      final gw2 = seedTitleGen(title: 'Auto First Turn Title');
      await withShell(t, gw: gw2, (s) async {
        final ok = await s.controller.submitPassage(
          'How does Rust ownership prevent data races?',
        );
        await t.pumpAndSettle();
        expect(
          (ok, s.controller.activeThread?.title),
          (true, 'Auto First Turn Title'),
        );
        expect(gw2.callsTo('generateThreadTitle'), hasLength(1));
      });
      const why = 'Model rejected title request';
      final gw3 = seedTitleGen(
        err: 'AnyhowException($p$why)',
        msgs: const ['Explain Raft consensus'],
      );
      await withShell(t, gw: gw3, (s) async {
        await tapVisible(
          t,
          iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle)).first,
        );
        expect(find.byType(ComposerNotice), findsOne);
        expect(s.controller.lastDiagnosticReason, why);
        expect(find.textContaining(why), findsOne);
      });
      const ar = 'مرحبا بالعالم';
      await pumpThemed(
        t,
        const OwnDirection(text: ar, child: Text(ar)),
        withOverlay: false,
      );
      final dir = find
          .ancestor(
            of: find.byType(Text),
            matching: find.byType(Directionality),
          )
          .first;
      expect(t.widget<Directionality>(dir).textDirection, TextDirection.rtl);
      await withShell(t, (s) async {
        s.controller.defaultThreadTitle = 'محادثة جديدة';
        await pumpAct(t, s.controller.createNewFolio);
        expect(s.controller.activeThread?.title, 'محادثة جديدة');
      });
    },
  );

  testWidgets(
    'BistreApp CTA, Settings, provider CRUD, streaming DAG, Unlimited budget, OTA, and RTL',
    (t) async {
      final gw = seedTitleGen(
        title: 'Bistre Chat',
        connected: false,
        thread: false,
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        void has(List<String> xs) {
          for (final x in xs) expect(find.text(x), findsOne);
        }

        Future<void> tapAll(List<String> xs) async {
          for (final x in xs) await tapVisible(t, find.text(x));
        }

        Finder edIn(String k) => find.descendant(
          of: find.byKey(Key(k)),
          matching: find.byType(EditableText),
        );

        expect(find.bySemanticsLabel('Send'), findsOne);
        has(const ['Connect an AI provider', 'Add API Key']);
        await tapVisible(t, find.text('Add API Key'));
        expect(find.text('Back to chat'), findsOne);
        for (final n in 'OpenAI,Google Gemini,Anthropic,OpenRouter'.split(','))
          expect(find.text(n), findsWidgets);
        await t.enterText(
          edIn('provider_api_key_input'),
          'sk-test-demo-key-9988',
        );
        await tapAll(const ['Save key', 'Load models', kTestChatModel]);
        await pumpAct(t, c.dismissToast);
        await tapVisible(t, find.text('Anthropic').first);
        await tapAll(const ['Delete provider', 'Click again to delete']);
        expect(find.text('Anthropic'), findsNothing);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.trust));
        final sw = find.byType(BistreSwitch).first;
        await tapVisible(t, sw);
        expect(t.widget<BistreSwitch>(sw).value, isTrue);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.updates));
        await tapVisible(t, find.text('Check for updates'));
        has(const ['Update available: v2.6.0', 'Verified']);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        await t.enterText(edIn('composer_input'), 'Xin chào từ Bistre: مرحبا');
        await t.pump();
        await tapVisible(t, find.bySemanticsLabel('Send'));
        has(const ['Reply draft #1', 'fn main() {}']);
        await tapVisible(t, find.bySemanticsLabel('Try again').last);
        has(const ['Reply draft #2', '2 / 2']);
        await tapVisible(t, find.bySemanticsLabel('Previous version'));
        has(const ['Reply draft #1', '1 / 2']);
        await pumpAct(t, c.toggleInspector);
        expect(find.text('Export Markdown'), findsOne);
        await pumpAct(t, c.toggleInspector);
        const mods = [LogicalKeyboardKey.controlLeft];
        await sendKeyChord(t, mods, LogicalKeyboardKey.keyK);
        expect(find.text('Quick actions'), findsOne);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        c.dismissToast();
        await openSettingsOn(s, SettingsTab.appearance);
        await scrollSettingsTo(t, find.text('Tiếng Việt'));
        await tapVisible(t, find.text('Tiếng Việt'));
        expect(find.text('Quay lại trò chuyện'), findsOne);
        await scrollSettingsTo(t, find.text('العربية'));
        await tapVisible(t, find.text('العربية'));
        final ar = find.text('العودة إلى المحادثة');
        expect(ar, findsOne);
        expect(Directionality.of(t.element(ar)), TextDirection.rtl);
        c.closeSettings();
      });
    },
  );

  testWidgets(
    'branch mutations guard stale switches, regen undo cancels target thread, and delete cleans split pane',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Alpha', updatedAtMs: 2000);
      final b = gw.seedThread(title: 'Beta', updatedAtMs: 1000);
      final uA = gw.seedNode(threadId: a.id, role: 'user', content: 'Q-A');
      final rA = gw.seedNode(
        threadId: a.id,
        parentId: uA.id,
        role: 'assistant',
        content: 'R-A',
      );
      gw.seedNode(threadId: b.id, role: 'user', content: 'Q-B');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.activeThread?.id, a.id);

        // Stale edit completing after switching to Beta must not overwrite Beta's nodes.
        gw.gate('editUserNodeAndStream');
        final editFut = c.editUserMessageAndResend(uA.id, 'Edited Q-A');
        await c.selectThread(b.id);
        await pumpFrames(t);
        gw.release('editUserNodeAndStream');
        await editFut;
        await pumpFrames(t);
        expect(c.activeThread?.id, b.id);
        expect(c.visibleBranchNodes.single.content, 'Q-B');

        // Regenerate on Alpha, switch to Beta, tap Undo toast: cancels Alpha, never Beta.
        await c.selectThread(a.id);
        await pumpFrames(t);
        await c.regenerateFromAssistantNode(rA);
        gw.emit(RunStartedEvent(threadId: a.id, nodeId: 'r-new'));
        gw.emit(RunStartedEvent(threadId: b.id, nodeId: 'b-live'));
        await c.selectThread(b.id);
        await pumpFrames(t);
        c.toast.value?.onAction?.call();
        await pumpFrames(t);
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          contains(a.id),
        );
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          isNot(contains(b.id)),
        );

        // Deleting a thread open in SplitSecondaryPane clears its maps and closes split view.
        c.toggleSplitView(secondaryThreadId: a.id);
        c.attachLocalFile('/tmp/alpha.txt', threadId: a.id);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (true, a.id));
        await c.deleteThread(a.id);
        await pumpFrames(t);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (false, null));
        expect(c.isThreadStreaming(a.id), isFalse);
      });
    },
  );

  testWidgets(
    'ThreadListTile and AssistantListTile have zero nested buttons, stay discoverable at rest, and reveal on focus-within',
    (tester) async {
      await _withSemantics(tester, () async {
        const thread = EngineThread(
          id: 't1',
          workspaceId: 'ws1',
          title: 'Weekly Notes',
          mode: 'chat',
          createdAtMs: 1000,
          updatedAtMs: 2000,
        );
        const assistant = EngineAssistant(
          id: 'a1',
          name: 'Writer',
          roleSubtitle: 'Editor',
          systemPrompt: 'Help write clearly',
          defaultMode: 'chat',
          badgeCode: 'W',
          isBuiltin: false,
          createdAtMs: 1000,
        );

        final l10n = await pumpFresh(
          tester,
          SizedBox(
            width: 280,
            child: Column(
              children: [
                ThreadListTile(
                  thread: thread,
                  runState: ThreadRunState.idle,
                  isSelected: false,
                  isConfirmingDelete: false,
                  isGeneratingTitle: false,
                  subtitle: null,
                  onTap: () {},
                  onTogglePin: () {},
                  onRename: () {},
                  onRegenerateTitle: () {},
                  onRequestDelete: () {},
                ),
                AssistantListTile(
                  assistant: assistant,
                  isSelected: false,
                  canDelete: true,
                  onTap: () {},
                  onEdit: () {},
                  onDelete: () {},
                ),
              ],
            ),
          ),
        );

        final threadNode = tester.getSemantics(find.byType(ThreadListTile));
        final asstNode = tester.getSemantics(find.byType(AssistantListTile));
        _assertNoNestedButtons(threadNode);
        _assertNoNestedButtons(asstNode);

        final threadLabels = _collectSemanticsLabels(threadNode);
        expect(threadLabels, contains(l10n.t(L10nKey.threadPin)));
        expect(threadLabels, contains(l10n.t(L10nKey.threadRename)));
        expect(threadLabels, contains(l10n.t(L10nKey.threadDelete)));

        final asstLabels = _collectSemanticsLabels(asstNode);
        expect(
          asstLabels,
          contains(l10n.t(L10nKey.settingsAssistantsEditTitle)),
        );
        expect(
          asstLabels,
          contains(l10n.t(L10nKey.settingsAssistantsDeleteAction)),
        );

        final threadActions = find.descendant(
          of: find.byType(ThreadListTile),
          matching: find.byType(RestAccessibleActions),
        );
        expect(
          tester.widget<RestAccessibleActions>(threadActions).visible,
          isFalse,
        );

        _focusButton(
          tester,
          find.descendant(
            of: find.byType(ThreadListTile),
            matching: iconButtonByLabel(l10n.t(L10nKey.threadRename)),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<RestAccessibleActions>(threadActions).visible,
          isTrue,
        );
      });
    },
  );

  testWidgets('ChatTabStrip and TabSwitcherModal have zero nested buttons', (
    tester,
  ) async {
    await _withSemantics(tester, () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'First tab', updatedAtMs: 2000);
      final t2 = gw.seedThread(title: 'Second tab', updatedAtMs: 1000);

      await withShell(tester, gw: gw, (shell) async {
        await shell.controller.selectThread(t1.id);
        await shell.controller.selectThread(t2.id);
        await tester.pumpAndSettle();

        expect(find.byType(ChatTabStrip), findsOneWidget);
        _assertNoNestedButtons(tester.getSemantics(find.byType(ChatTabStrip)));

        await pumpFresh(
          tester,
          SizedBox(
            width: 720,
            height: 520,
            child: TabSwitcherModal(
              controller: shell.controller,
              isWide: true,
              onClose: () {},
            ),
          ),
          size: const Size(900, 700),
        );
        _assertNoNestedButtons(
          tester.getSemantics(find.byType(TabSwitcherModal)),
        );
      });
    });
  });

  testWidgets(
    'SelectableModelRow, ToolTimelineRow, and AppearanceThemeCustomizer have zero nested buttons',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          await shell.controller.saveUiPrefs(
            shell.controller.uiPrefs.copyWith(
              customTheme: const BistreCustomThemeOverrides(
                bgCanvas: '#FBF6EE',
              ),
            ),
            quiet: true,
          );
          await pumpFresh(
            tester,
            SingleChildScrollView(
              child: SizedBox(
                width: 520,
                child: Column(
                  children: [
                    SelectableModelRow(
                      model: const EngineProviderModel(
                        id: 'test-chat-model',
                        displayName: 'Test Chat',
                      ),
                      selected: true,
                      onTap: () {},
                      onConfigure: () {},
                      onHide: () {},
                    ),
                    ToolTimelineRow(
                      entry: const ToolActivityEntry(
                        id: 'call-1',
                        toolName: 'write_file',
                        summary: 'Write notes.md',
                        argumentsJson: '{"path":"notes.md"}',
                        status: 'completed',
                        outputText: 'ok',
                        checkpointId: 'cp-1',
                      ),
                      onRewindCheckpoint: (_) {},
                    ),
                    AppearanceThemeCustomizer(controller: shell.controller),
                  ],
                ),
              ),
            ),
            size: const Size(800, 900),
          );

          _assertNoNestedButtons(
            tester.getSemantics(find.byType(SelectableModelRow)),
          );
          _assertNoNestedButtons(
            tester.getSemantics(find.byType(ToolTimelineRow)),
          );

          final customizerToggle = find.byKey(
            const ValueKey<String>('appearance_customize_surfaces_toggle'),
          );
          expect(
            _buttonDataOf(tester, customizerToggle).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(customizerToggle);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, customizerToggle).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          _assertNoNestedButtons(
            tester.getSemantics(find.byType(AppearanceThemeCustomizer)),
          );
        });
      });
    },
  );
}
