import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/theme/bistre_contrast.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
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
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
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

  testWidgets(
    'PassageItem message actions remain in semantics at rest and reveal on focus-within',
    (tester) async {
      await _withSemantics(tester, () async {
        final l10n = await pumpFresh(
          tester,
          SizedBox(
            width: 640,
            child: PassageItem(
              node: const EngineNode(
                id: 'n1',
                threadId: 't1',
                role: 'assistant',
                content: 'Hello world',
                createdAtMs: 1000,
              ),
              onOpenAttachment: (_) {},
              assistantName: 'Bistre',
              activeProvider: null,
              layoutMode: FolioLayoutMode.openFolio,
              showTokenMetrics: false,
              branchInfo: null,
              showBottomDivider: false,
              reduceMotionOverride: true,
              onCopy: () {},
              onCopyCode: (_) {},
              onSaveCode: (_, _) async {},
              onReply: () {},
              onQuoteThinking: (_) {},
              onToggleContextPin: () {},
              onEditResend: (_) async => true,
              onRegenerate: () {},
              onDelete: () {},
              onBranchDelta: (_) {},
            ),
          ),
          size: const Size(800, 600),
        );

        final passageNode = tester.getSemantics(find.byType(PassageItem));
        final labels = _collectSemanticsLabels(passageNode);
        expect(labels, contains(l10n.t(L10nKey.chatActionCopy)));
        expect(labels, contains(l10n.t(L10nKey.chatActionRegenerate)));
        expect(labels, contains(l10n.t(L10nKey.chatActionMore)));

        final visFinder = find.descendant(
          of: find.byType(PassageItem),
          matching: find.byType(Visibility),
        );
        expect(tester.widget<Visibility>(visFinder).visible, isFalse);

        _focusButton(tester, iconButtonByLabel(l10n.t(L10nKey.chatActionCopy)));
        await tester.pumpAndSettle();
        expect(tester.widget<Visibility>(visFinder).visible, isTrue);
      });
    },
  );
}
