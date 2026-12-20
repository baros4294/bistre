import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
List<String> _texts(ShellHarness s) =>
    s.controller.visibleBranchNodes.map((n) => n.content).toList();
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
  test('plain text drops Markdown marks and keeps lines, lists, and code', () {
    expect(
      markdownToPlainText(
        '# Plan\n> **Bold** and *soft* with `code`\n- see [docs](https://x.y)\n'
        '```dart\nfinal a_b = 2 * 3;\n```\nsnake_case_name stays, `__init__` too',
      ),
      'Plan\nBold and soft with code\n- see docs\nfinal a_b = 2 * 3;\n'
      'snake_case_name stays, __init__ too',
    );
  });

  testWidgets('exclude context, edit reply, confirm regen, history limit', (
    t,
  ) async {
    final gw = seedTripGateway();
    await _open(t, gw, (s) async {
      final reply = s.controller.visibleBranchNodes.last;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionExcludeContext)));
      expect(s.controller.isExcluded(reply.id), isTrue);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsOne);
      final left = gw.callsTo('setNodeExcluded').single;
      expect((left.args['nodeId'], left.args['excluded']), (reply.id, true));
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionIncludeContext)));
      expect(s.controller.isExcluded(reply.id), isFalse);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsNothing);

      final editBtn = iconButtonByLabel(s.t(L10nKey.chatActionEditReply));
      if (editBtn.evaluate().isEmpty) {
        await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      }
      await _tap(t, editBtn);
      await t.enterText(_ed('Porto.'), 'Porto, then Braga.');
      await _tap(t, _btn(s.t(L10nKey.chatActionSaveVersion)));
      expect(gw.callsTo('editReply').single.args['nodeId'], reply.id);
      final shown = s.controller.visibleBranchNodes.last;
      expect(
        (shown.content, shown.usageMeta?.editedFrom, shown.parentId),
        ('Porto, then Braga.', reply.id, reply.parentId),
      );

      await s.controller.saveUiPrefs(
        s.controller.uiPrefs.copyWith(confirmBeforeRegenerating: true),
        quiet: true,
      );
      await _settle(t);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last);
      expect(gw.callsTo('regenerateReply'), isEmpty);
      await _tap(
        t,
        iconButtonByLabel(s.t(L10nKey.chatActionRegenerateConfirm)).last,
      );
      expect(gw.callsTo('regenerateReply'), hasLength(1));

      await s.controller.setHistoryMessageLimit(20);
      expect(
        (
          s.controller.historyMessageLimit,
          await gw.getKvMeta(kHistoryLimitKvKey),
        ),
        (20, '20'),
      );
      await s.controller.setHistoryMessageLimit(7);
      expect(await gw.getKvMeta(kHistoryLimitKvKey), '20');
    });
  });

  testWidgets('branch, rewind, clear, and long user message Show more', (
    t,
  ) async {
    final gw = seedTripGateway(twoTurns: true);
    await _open(t, gw, (s) async {
      final src = s.controller.activeThread?.id;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionBranchNewChat)));
      expect(gw.callsTo('forkThread').single.args['threadId'], src);
      expect(s.controller.activeThread?.id, isNot(src));
      expect(_texts(s), ['Where to?', 'Lisbon.', 'And then?', 'Porto.']);
      expect(s.controller.toastKey, L10nKey.toastBranched);

      await s.controller.rewindLastTurn();
      await _settle(t);
      expect(_texts(s), ['Where to?', 'Lisbon.']);
      await s.controller.clearActiveMessages();
      await _settle(t);
      expect(_texts(s), isEmpty);
      expect(
        (s.controller.activeThread?.title, s.controller.toastKey),
        ('Trip', L10nKey.toastMessagesCleared),
      );
    });

    final long = List<String>.generate(400, (i) => 'line $i').join('\n');
    await _open(t, seedTripGateway(twoTurns: true, secondQ: long), (s) async {
      final more = _btn(s.t(L10nKey.chatActionShowMore));
      expect(more, findsOne);
      expect(find.textContaining('line 399', findRichText: true), findsOne);
      final text = find.textContaining('line 0', findRichText: true);
      final clip = find
          .ancestor(of: text, matching: find.byType(ClipRect))
          .first;
      expect(
        t.getSize(clip).height,
        lessThanOrEqualTo(kCollapsedMessageHeight + 1),
      );
      await _tap(t, more);
      expect(_btn(s.t(L10nKey.chatActionShowLess)), findsOne);
      expect(t.getSize(text).height, greaterThan(kCollapsedMessageHeight * 4));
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
