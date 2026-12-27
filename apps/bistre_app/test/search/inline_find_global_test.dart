import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/chrome/shortcut_combo.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'global_search_async_panel_cases.dart';
import 'inline_find_perf_cases.dart';
import 'search_unicode_highlight_cases.dart';

Finder _inlineFindEditable(ShellHarness s) => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is QuillInput && w.placeholder == s.t(L10nKey.chatFindPlaceholder),
  ),
  matching: find.byType(EditableText),
);

Finder globalSearchEditable(ShellHarness s) => find.descendant(
  of: find.byWidgetPredicate(
    (w) =>
        w is QuillInput &&
        w.placeholder == s.t(L10nKey.searchGlobalPlaceholder),
  ),
  matching: find.byType(EditableText),
);

bool _hasSpanBackground(WidgetTester t, Color target) {
  for (final rt in t.widgetList<RichText>(find.byType(RichText))) {
    var found = false;
    rt.text.visitChildren((span) {
      if (span is TextSpan && span.style?.backgroundColor == target) {
        found = true;
        return false;
      }
      return true;
    });
    if (found) return true;
  }
  return false;
}

RecordingStubGateway seedFilteredSearchGateway() {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final oldMs = nowMs - const Duration(days: 45).inMilliseconds;
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProject>>(
      'listProjects',
      (_) => const <EngineProject>[
        EngineProject(id: 'proj-alpha', name: 'Alpha', createdAtMs: 100),
        EngineProject(id: 'proj-beta', name: 'Beta', createdAtMs: 200),
      ],
    );
  gw.threads.addAll(<EngineThread>[
    EngineThread(
      id: 't-alpha',
      workspaceId: 'proj-alpha',
      title: 'Release Checklist',
      mode: 'chat',
      createdAtMs: nowMs,
      updatedAtMs: nowMs,
    ),
    EngineThread(
      id: 't-beta',
      workspaceId: 'proj-beta',
      title: 'Infra Migration',
      mode: 'chat',
      createdAtMs: nowMs + 1000,
      updatedAtMs: nowMs + 1000,
    ),
  ]);
  gw.nodes.addAll(<EngineNode>[
    EngineNode(
      id: 'n-alpha-user',
      threadId: 't-alpha',
      role: 'user',
      content: 'When should we deploy release candidate?',
      createdAtMs: oldMs,
    ),
    EngineNode(
      id: 'n-alpha-ast',
      threadId: 't-alpha',
      parentId: 'n-alpha-user',
      role: 'assistant',
      content: 'We can deploy the signed build tonight.',
      createdAtMs: nowMs - 60000,
    ),
    EngineNode(
      id: 'n-beta-ast',
      threadId: 't-beta',
      role: 'assistant',
      content: 'Staging deploy completed without regressions.',
      createdAtMs: nowMs - 30000,
    ),
  ]);
  return gw;
}

Future<void> pickGlobalSearchDropdownOption(
  WidgetTester t,
  String dropdownKey,
  String optionLabel,
) async {
  await t.tap(find.byKey(ValueKey<String>(dropdownKey)));
  await pumpFrames(t, 4);
  await t.tap(
    find.descendant(
      of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
      matching: find.text(optionLabel),
    ),
  );
  await pumpFrames(t, 4);
}

void main() {
  registerGlobalSearchAsyncPanelTests();
  group('inline find and filtered global search', () {
    testWidgets(
      'Ctrl+F opens InlineFindBar keeping feed visible; Ctrl+Shift+F opens GlobalSearchModal',
      (t) async {
        expect(
          ShortcutActionSpec.defaults.any(
            (e) => e.id == 'find_in_chat' && e.defaultCombo == 'Ctrl+F',
          ),
          isTrue,
        );
        expect(
          ShortcutActionSpec.defaults.any(
            (e) => e.id == 'search' && e.defaultCombo == 'Ctrl+Shift+F',
          ),
          isTrue,
        );

        await withShell(t, gw: seedTripGateway(), (s) async {
          final c = s.controller;
          await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.keyF);
          await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await pumpFrames(t, 2);
          expect(c.searchPanelOpen, isTrue);
          expect(c.threadSearchController.globalSearchOpen, isFalse);
          expect(find.byType(InlineFindBar), findsOneWidget);

          await t.enterText(_inlineFindEditable(s), 'Porto');
          await t.pump(const Duration(milliseconds: 250));
          await pumpFrames(t, 2);
          expect(find.byType(PassageItem), findsWidgets);

          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpFrames(t, 2);
          expect(c.searchPanelOpen, isFalse);
          expect(c.threadSearchController.searchQuery, isEmpty);

          await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.keyF);
          await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await pumpFrames(t, 2);
          expect(c.threadSearchController.globalSearchOpen, isTrue);
          expect(find.byType(GlobalSearchModal), findsOneWidget);

          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpFrames(t, 2);
          expect(c.threadSearchController.globalSearchOpen, isFalse);
        });
      },
    );

    testWidgets(
      'InlineFindBar highlights focused vs regular matches, steps with Enter/Shift+Enter/buttons, and skips non-matching cache keys',
      (t) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(
          title: 'Highlight Check',
          updatedAtMs: 2000,
        );
        final n1 = gw.seedNode(
          threadId: thread.id,
          role: 'user',
          content: 'alpha first and alpha second',
        );
        final n2 = gw.seedNode(
          threadId: thread.id,
          role: 'assistant',
          parentId: n1.id,
          content: 'completely unrelated paragraph',
        );
        gw.seedNode(
          threadId: thread.id,
          role: 'assistant',
          parentId: n2.id,
          content: 'third alpha in markdown **bold**',
        );

        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.toggleSearchPanel();
          await pumpFrames(t, 2);
          await t.enterText(_inlineFindEditable(s), 'alpha');
          await t.pump(const Duration(milliseconds: 250));
          await pumpFrames(t, 2);

          expect(c.threadSearchController.searchMatches.length, 3);
          expect(c.threadSearchController.activeSearchMatchIndex, 0);
          expect(c.search.highlightForNode(n2.id), isNull);
          expect(
            c.search.highlightForNode(n1.id),
            const SearchHighlightSpec(
              query: 'alpha',
              focusedOccurrenceIndex: 0,
            ),
          );

          final theme = BistreTheme.of(t.element(find.byType(InlineFindBar)));
          expect(_hasSpanBackground(t, theme.accentWax), isTrue);
          expect(
            _hasSpanBackground(
              t,
              theme.accentBrass.withValues(alpha: theme.isDark ? 0.30 : 0.24),
            ),
            isTrue,
          );

          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await pumpFrames(t, 2);
          expect(c.threadSearchController.activeSearchMatchIndex, 1);

          await t.tap(find.bySemanticsLabel(s.t(L10nKey.chatFindNext)));
          await pumpFrames(t, 2);
          expect(c.threadSearchController.activeSearchMatchIndex, 2);

          await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await pumpFrames(t, 2);
          expect(c.threadSearchController.activeSearchMatchIndex, 1);

          await t.tap(find.bySemanticsLabel(s.t(L10nKey.chatFindPrev)));
          await pumpFrames(t, 2);
          expect(c.threadSearchController.activeSearchMatchIndex, 0);
        });
      },
    );

    testWidgets(
      'Inline find steps into unloaded earlier history by calling revealNode',
      (t) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Long History', updatedAtMs: 50000);
        String? parent;
        late String oldestMatchId;
        for (var i = 0; i < 65; i++) {
          final content = i == 2
              ? 'early ancient_needle archived note'
              : i == 63
              ? 'latest ancient_needle summary'
              : 'filler message number $i';
          final node = gw.seedNode(
            threadId: thread.id,
            role: i.isEven ? 'user' : 'assistant',
            parentId: parent,
            content: content,
          );
          if (i == 2) oldestMatchId = node.id;
          parent = node.id;
        }

        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          expect(c.hasEarlierNodes, isTrue);
          expect(
            c.visibleBranchNodes.any((n) => n.id == oldestMatchId),
            isFalse,
          );
          c.toggleSearchPanel();
          await pumpFrames(t, 2);
          await t.enterText(_inlineFindEditable(s), 'ancient_needle');
          await t.pump(const Duration(milliseconds: 250));
          await pumpFrames(t, 2);

          expect(c.threadSearchController.searchMatches.length, 2);
          await c.threadSearchController.stepInlineFind(1);
          await pumpFrames(t, 2);
          expect(
            c.visibleBranchNodes.any((n) => n.id == oldestMatchId),
            isTrue,
          );
          expect(c.search.activeMatch?.nodeId, oldestMatchId);
        });
      },
    );

    testWidgets(
      'GlobalSearchModal filters by project, role, and date, shows metadata, and seeds inline find',
      (t) async {
        await withShell(t, gw: seedFilteredSearchGateway(), (s) async {
          final c = s.controller;
          expect(c.activeThread?.id, 't-beta');

          c.openGlobalSearch();
          await pumpFrames(t, 2);
          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 2);

          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
          expect(find.text('Release Checklist'), findsWidgets);
          expect(find.text('Infra Migration'), findsWidgets);

          await pickGlobalSearchDropdownOption(
            t,
            'global_search_role_filter',
            s.t(L10nKey.shellRoleAssistant),
          );
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(2));

          await pickGlobalSearchDropdownOption(
            t,
            'global_search_date_filter',
            s.t(L10nKey.searchFilterLast7Days),
          );
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(2));

          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await t.pump(const Duration(milliseconds: 250));
          await pumpFrames(t, 2);

          expect(c.threadSearchController.globalSearchOpen, isFalse);
          expect(c.searchPanelOpen, isTrue);
          expect(c.threadSearchController.searchQuery, 'deploy');
        });
      },
    );

    testWidgets(
      'GlobalSearchModal guards 1-char non-CJK queries while allowing 1-char CJK, 2+ non-CJK, and 1-char inline find',
      (t) async {
        final gw = seedFilteredSearchGateway();
        gw.nodes.add(
          EngineNode(
            id: 'n-beta-cjk',
            threadId: 't-beta',
            role: 'user',
            content: '重要な設計メモとアーキテクチャ',
            createdAtMs: DateTime.now().millisecondsSinceEpoch - 1000,
          ),
        );

        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.openGlobalSearch();
          await pumpFrames(t, 2);

          final baselineCalls = gw.callsTo('searchNodes').length;
          await t.enterText(globalSearchEditable(s), 'd');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 2);

          expect(find.text(s.t(L10nKey.searchMinCharsPrompt)), findsOneWidget);
          expect(gw.callsTo('searchNodes').length, baselineCalls);
          expect(find.byType(GlobalSearchHitCard), findsNothing);

          // Picking a filter dropdown with a 1-char non-CJK query still dispatches 0 calls.
          await pickGlobalSearchDropdownOption(
            t,
            'global_search_role_filter',
            s.t(L10nKey.shellRoleAssistant),
          );
          expect(gw.callsTo('searchNodes').length, baselineCalls);

          // Reset role filter before testing 1-char CJK query.
          await pickGlobalSearchDropdownOption(
            t,
            'global_search_role_filter',
            s.t(L10nKey.searchFilterAllRoles),
          );

          // 1-character CJK query dispatches immediately and renders results.
          await t.enterText(globalSearchEditable(s), '設');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 2);
          expect(gw.callsTo('searchNodes').length, greaterThan(baselineCalls));
          expect(find.byType(GlobalSearchHitCard), findsOneWidget);

          // 2-character non-CJK query dispatches and renders results.
          final afterCjkCalls = gw.callsTo('searchNodes').length;
          await t.enterText(globalSearchEditable(s), 'de');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 2);
          expect(gw.callsTo('searchNodes').length, greaterThan(afterCjkCalls));
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));

          // Close global search and verify inline thread find still dispatches 1-char non-CJK.
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpFrames(t, 2);
          expect(c.threadSearchController.globalSearchOpen, isFalse);

          final beforeInlineCalls = gw.callsTo('searchNodes').length;
          c.toggleSearchPanel();
          await pumpFrames(t, 2);
          await t.enterText(_inlineFindEditable(s), 'd');
          await t.pump(const Duration(milliseconds: 250));
          await pumpFrames(t, 2);
          expect(
            gw.callsTo('searchNodes').length,
            greaterThan(beforeInlineCalls),
          );
          expect(c.threadSearchController.searchMatches, isNotEmpty);
        });
      },
    );

    testWidgets(
      'InlineFindBar anchors All chats and trailing controls to end edge on wide LTR/RTL layouts and stacks cleanly on 320 dp 200% scale',
      (t) async {
        await withShell(t, gw: seedTripGateway(), (s) async {
          s.controller.toggleSearchPanel();
          await pumpFrames(t, 2);

          final barRect = t.getRect(find.byType(InlineFindBar));
          final allChatsRect = t.getRect(
            find.text(s.t(L10nKey.chatSearchAllScope)),
          );
          final closeRect = t.getRect(
            find.bySemanticsLabel(s.t(L10nKey.shellClose)),
          );
          expect(barRect.width, greaterThanOrEqualTo(400));
          expect(allChatsRect.left, greaterThan(barRect.center.dx));
          expect(barRect.right - closeRect.right, lessThanOrEqualTo(16));
          expect(t.takeException(), isNull);
        });

        await withShell(t, gw: seedTripGateway(), locale: 'ar', (s) async {
          s.controller.toggleSearchPanel();
          await pumpFrames(t, 2);

          final barRect = t.getRect(find.byType(InlineFindBar));
          final allChatsRect = t.getRect(
            find.text(s.t(L10nKey.chatSearchAllScope)),
          );
          final closeRect = t.getRect(
            find.bySemanticsLabel(s.t(L10nKey.shellClose)),
          );
          expect(barRect.width, greaterThanOrEqualTo(400));
          expect(allChatsRect.right, lessThan(barRect.center.dx));
          expect(closeRect.left - barRect.left, lessThanOrEqualTo(16));
          expect(t.takeException(), isNull);
        });

        await withShell(t, gw: seedTripGateway(), layout: ShellLayout.phone, (
          s,
        ) async {
          t.view.physicalSize = const Size(320, 640);
          t.view.devicePixelRatio = 1.0;
          t.platformDispatcher.textScaleFactorTestValue = 2.0;
          addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

          s.controller.toggleSearchPanel();
          await pumpFrames(t, 2);

          final barRect = t.getRect(find.byType(InlineFindBar));
          final inputRect = t.getRect(
            find.descendant(
              of: find.byType(InlineFindBar),
              matching: find.byType(QuillInput),
            ),
          );
          final prevRect = t.getRect(
            find.bySemanticsLabel(s.t(L10nKey.chatFindPrev)),
          );
          final allChatsRect = t.getRect(
            find.text(s.t(L10nKey.chatSearchAllScope)),
          );
          final closeRect = t.getRect(
            find.bySemanticsLabel(s.t(L10nKey.shellClose)),
          );
          expect(barRect.right - closeRect.right, lessThanOrEqualTo(12));
          expect(prevRect.left - barRect.left, lessThanOrEqualTo(12));
          expect(
            (allChatsRect.center.dy - closeRect.center.dy).abs(),
            lessThanOrEqualTo(2.0),
          );
          expect(allChatsRect.right, lessThanOrEqualTo(closeRect.left));
          expect(allChatsRect.top, greaterThan(inputRect.bottom));
          expect(t.takeException(), isNull);
        });
      },
    );
  });
  registerInlineFindPerfTests();
  registerSearchUnicodeHighlightTests();
}
