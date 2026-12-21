import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);
const _tap = tapVisible;
const _open = openChatShell;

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
  testWidgets('inline edit keepalive and single-pass branch index', (t) async {
    final sem = t.ensureSemantics();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw,
      title: 'Long',
      messages: 40,
      body: (i) => i.isEven
          ? 'question number $i'
          : 'answer number $i\n\n${'A long paragraph line. ' * 30}',
    );
    await withShell(t, gw: gw, (s) async {
      final feed = find.byType(CustomScrollView).last;
      final sc = find.descendant(of: feed, matching: find.byType(Scrollable));
      final pos = t.state<ScrollableState>(sc.first).position;
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      final first = find.textContaining(
        'question number 0',
        findRichText: true,
      );
      await t.tap(first.first);
      await pumpFrames(t, 4);
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionEdit)).first);
      await pumpFrames(t, 4);
      await t.enterText(
        _ed('question number 0'),
        'question number 0, reworded',
      );
      await t.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pump();
      pos.jumpTo(pos.maxScrollExtent);
      await pumpFrames(t, 4);
      expect(first, findsNothing);
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      expect(_ed('question number 0, reworded'), findsOne);
    });
    sem.dispose();

    final gw3 = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw3,
      title: 'Big',
      messages: 300,
      body: (i) => 'm$i',
    );
    await _open(t, gw3, layout: ShellLayout.desktop, (s) async {
      await s.controller.loadAllEarlierNodes();
      final before = s.controller.debugBranchIndexBuilds;
      for (final n in s.controller.visibleBranchNodes) {
        s.controller.branchInfoFor(n);
      }
      expect(s.controller.visibleBranchNodes, hasLength(300));
      expect(
        s.controller.debugBranchIndexBuilds - before,
        lessThanOrEqualTo(1),
      );
    });
  });

  testWidgets('user Regen Stop, Previous toast, Copy check, right-click menu', (
    t,
  ) async {
    final writes = mockClipboard(t);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final th = gw.seedThread(title: 'Retry', updatedAtMs: 1000);
    final user = gw.seedNode(
      threadId: th.id,
      role: 'user',
      content: 'Try again',
    );
    await _open(t, gw, layout: ShellLayout.desktop, (s) async {
      gw.gate('regenerateReply');
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)));
      await t.pump();
      expect(s.controller.isStreaming, isTrue);
      expect(find.bySemanticsLabel(s.t(L10nKey.chatActionStop)), findsOne);
      gw.release('regenerateReply');
      await _settle(t);
      expect(gw.callsTo('regenerateReply').single.args['userNodeId'], user.id);

      EngineNode lastReply() => s.controller.visibleBranchNodes.lastWhere(
        (n) => n.role == 'assistant',
      );
      final before = lastReply();
      await s.controller.regenerateFromAssistantNode(before);
      await _settle(t);
      expect(
        (s.controller.toastKey, s.controller.toastActionKey),
        (L10nKey.toastRegenerated, L10nKey.toastRegeneratedPrevious),
      );
      expect(lastReply().id, isNot(before.id));
      await _tap(t, find.text(s.t(L10nKey.toastRegeneratedPrevious)));
      expect(
        (lastReply().id, s.controller.toastKey, s.controller.activeThread?.id),
        (before.id, null, th.id),
      );

      final copyBtn = iconButtonByLabel(s.t(L10nKey.chatActionCopy)).first;
      await t.tap(copyBtn);
      await t.pump();
      final check = iconButtonByLabel(s.t(L10nKey.chatActionCopied));
      expect(check, findsOne);
      await t.pump(const Duration(milliseconds: 1500));
      expect(check, findsNothing);

      final del = s.t(L10nKey.chatActionDelete);
      bool hasDel(Widget w) =>
          w is ContextMenuRegion && w.entries.any((e) => e.label == del);
      final msg = find
          .descendant(
            of: find.byType(FolioMessageFeed),
            matching: find.byWidgetPredicate(hasDel),
          )
          .last;
      await t.tapAt(
        t.getBottomLeft(msg) + const Offset(80, -16),
        buttons: kSecondaryButton,
      );
      await _settle(t);
      final copyItem = find.text(s.t(L10nKey.chatActionCopy));
      expect(copyItem, findsOne);
      expect(find.text(del), findsWidgets);
      await t.tap(copyItem);
      await _settle(t);
      expect(writes.last, isNotEmpty);
      expect(copyItem, findsNothing);

      final side = find.byType(FolioSidebar);
      final row = find
          .descendant(of: side, matching: find.byType(ContextMenuRegion))
          .first;
      await t.tap(row, buttons: kSecondaryButton);
      await _settle(t);
      final ren = find.text(s.t(L10nKey.threadRename));
      expect(ren, findsOne);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      expect(ren, findsNothing);
    });
  });

  testWidgets(
    'Composer popover chips and phone tray toggle expose expanded state',
    (tester) async {
      await _withSemantics(tester, () async {
        var trayOpen = false;
        await withShell(tester, (shell) async {
          await pumpFresh(
            tester,
            StatefulBuilder(
              builder: (_, setState) => Wrap(
                children: [
                  ThinkingControl(value: 'auto', onChanged: (_) {}),
                  MediaOptionsControl(
                    info: const EngineModelCatalogInfo(
                      writesImages: true,
                      aspectRatios: <String>['1:1', '16:9'],
                    ),
                    value: const MediaOptions(),
                    onChanged: (_) {},
                  ),
                  const ContextGaugeRing(
                    usage: EngineContextBreakdown(
                      totalSent: 1000,
                      limitTokens: 10000,
                    ),
                    limitTokens: 10000,
                  ),
                  ComposerToolsControl(controller: shell.controller),
                  ComposerTrayToggle(
                    open: trayOpen,
                    marked: false,
                    onToggle: () => setState(() => trayOpen = !trayOpen),
                  ),
                ],
              ),
            ),
            size: const Size(1280, 760),
          );

          final thinkingChip = find.descendant(
            of: find.byType(ThinkingControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(thinkingChip);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final mediaChip = find.descendant(
            of: find.byType(MediaOptionsControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, mediaChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final gaugeChip = find.descendant(
            of: find.byType(ContextGaugeRing),
            matching: find.byType(BistreInteractive),
          );
          expect(
            _buttonDataOf(tester, gaugeChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final toolsChip = find.descendant(
            of: find.byType(ComposerToolsControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, toolsChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final trayBtn = find.descendant(
            of: find.byType(ComposerTrayToggle),
            matching: find.byType(BistreIconButton),
          );
          expect(
            _buttonDataOf(tester, trayBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(trayBtn);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, trayBtn).flagsCollection.isExpanded,
            Tristate.isTrue,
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
