import 'dart:async';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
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
int _uniq(List<double> v) => v.map((x) => x.round()).toSet().length;
const _do = pumpAct;
Future<void> _navVis(WidgetTester t, ShellHarness s, String v) => _do(
  t,
  () => s.controller.saveUiPrefs(
    s.controller.uiPrefs.copyWith(messageNavVisibility: v),
  ),
);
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
    'sidebar glides monotonically without main reflow, stays mounted, and keeps controls',
    (t) async {
      for (final rtl in const [false, true]) {
        final (gw, _, _) = seedThreadPair('Chat', 'Other', firstMsg: 'hello');
        gw.threads.removeWhere((x) => x.title == 'Other');
        await withShell(t, gw: gw, locale: rtl ? 'ar' : 'en', (s) async {
          expect(s.controller.sidebarOpen, isTrue);
          for (final open in const [false, true]) {
            final (w, c, x, e) = await sampleSidebarToggle(t, s, rtl: rtl);
            expect(w.toSet().length, lessThanOrEqualTo(2));
            expect(_uniq(c), greaterThan(3));
            expect(_uniq(x), greaterThan(3));
            _expectMonotonic(c, up: open ? !rtl : rtl);
            if (!open) continue;
            for (var i = 2; i < x.length; i++) {
              expect(
                x[i],
                rtl
                    ? lessThanOrEqualTo(e[i] + 0.5)
                    : greaterThanOrEqualTo(e[i] - 0.5),
              );
            }
            expect((x[2] - x[1]).abs(), greaterThan(1.0));
          }
        });
      }
      await withShell(t, (s) async {
        final before = t.element(
          find.byType(FolioSidebar, skipOffstage: false),
        );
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
        expect(identical(t.element(find.byType(FolioSidebar)), before), isTrue);
        sem.dispose();
      });
    },
  );

  testWidgets('Studio glides composer without settle pop in LTR and RTL', (
    t,
  ) async {
    for (final rtl in const [false, true]) {
      await withShell(t, locale: rtl ? 'ar' : 'en', (s) async {
        expect(s.controller.studioPaneOpen, isFalse);
        for (final (wantOpen, opening) in const [
          (true, true),
          (false, false),
        ]) {
          final c = await sampleStudioToggle(t, s);
          expect(s.controller.studioPaneOpen, wantOpen);
          expect(_uniq(c), greaterThan(3));
          final shift = (c.last - c.first).abs();
          expect(shift, greaterThan(50));
          var maxStep = 0.0;
          for (var i = 1; i < c.length; i++) {
            final step = (c[i] - c[i - 1]).abs();
            if (step > maxStep) maxStep = step;
          }
          _expectMonotonic(c, up: opening ? rtl : !rtl);
          expect(maxStep, lessThan(shift * 0.6));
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

  testWidgets(
    'phone tab badge, desktop tab strip, and TabSwitcherModal at 200%/RTL',
    (t) async {
      final modal = find.byType(TabSwitcherModal);
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        expect(c.openTabs.length, 1);
        expect(modal, findsNothing);
        await _do(t, () => c.createNewFolio(title: 'Second Tab'));
        final badge = _sem(s.t(L10nKey.shellTabsCount, {'count': 2}));
        expect(c.openTabs.length, 2);
        expect(badge, findsOne);
        await tapSettled(t, badge);
        expect(c.tabSwitcherOpen, isTrue);
        expect(modal, findsOne);
        expect(_txt('Second Tab'), findsWidgets);
        await popRoute(t);
        expect(c.tabSwitcherOpen, isFalse);
        expect(modal, findsNothing);
      });
      await withShell(t, (s) async {
        final c = s.controller, firstId = c.activeThread!.id;
        for (final n in const ['Alpha Notes', 'Beta Draft', 'Gamma Plan'])
          await c.createNewFolio(title: n);
        await t.pumpAndSettle();
        expect(c.openTabs.length, 4);
        await _do(t, () => c.cycleTab(1));
        expect(c.activeThread!.id, firstId);
        final label = s.t(L10nKey.shellTabsCount, {'count': 4});
        expect(_txt(label), findsNothing);
        await tapSettled(t, _sem(label));
        expect(modal, findsOne);
        expect(_txt(s.t(L10nKey.shellTabsFilterPlaceholder)), findsOne);
        c.closeTabSwitcher();
      });
      await withShell(t, layout: ShellLayout.phone, scale: 2.0, (s) async {
        final c = s.controller;
        await c.createNewFolio(title: 'Long conversation title for testing');
        await _do(t, c.openTabSwitcher);
        expect(modal, findsOne);
        expect(t.takeException(), isNull);
        await _do(t, () => s.l10n.setLocale('ar'));
        expect(t.takeException(), isNull);
      });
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
      await c.createNewFolio();
      expect(c.emptyOpenTabs.length, greaterThanOrEqualTo(1));
      final before = c.openTabs.length;
      c.closeEmptyTabs();
      expect(c.openTabs.length, lessThan(before));
      final asst = ensureAssistantNode(s);
      await c.selectThread(c.activeThread!.id);
      await c.togglePinNode(asst.id);
      await c.setActiveChatSpendLimitMicros(2500000);
      expect(
        (c.isNodePinned(asst.id), c.activeChatSpendLimitMicros),
        (true, 2500000),
      );
      expect(
        (c.toolPermissionFor('agent_delegate'), c.toolPermissionFor('shell')),
        ('off', 'ask'),
      );
      await _do(t, () => c.setToolPermission('shell', 'off'));
      expect(c.toolPermissionFor('shell'), 'off');
      await tapSettled(t, find.byType(ComposerToolsControl));
      expect(_txt(s.t(L10nKey.chatToolsTitle)), findsNWidgets(2));
      expect(_txt(s.t(L10nKey.chatToolsPrefillLabel)), findsOne);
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
      expect(_txt('Update v0.2.0 is available'), findsOne);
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
      await ctrl.bootstrap('/tmp/bistre_test');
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
        await c.updateSettings(
          c.settings.copyWith(userDisplayName: 'Ana Lima'),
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
        expect(c.searchQuery, 'hel');
        await c.updateSearch('');
        expect(rootSig, 0);
        c.appearance.removeListener(onAppear);
        c.scheduleDraftSave('a draft');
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
        expect(c.openTabs.map((x) => x.id), [first, second]);
        await c.closeTab(second);
        expect(c.activeThread?.id, first);
        expect(c.openTabs.map((x) => x.id), [first]);
      });
    },
  );

  testWidgets(
    'MessageNavRail popover stays inside viewport, hides tool steps, jumps, and auto-hides',
    (t) async {
      for (final (sz, lc, sc) in const [
        (Size(360, 800), 'en', 1.0),
        (Size(320, 640), 'en', 1.0),
        (Size(360, 800), 'ar', 1.0),
        (Size(360, 800), 'en', 2.0),
      ]) {
        final (gw, _) = seedToolTurnGateway();
        await withShell(
          t,
          layout: ShellLayout.phone,
          locale: lc,
          scale: sc,
          gw: gw,
          (s) async {
            t.view.physicalSize = sz;
            await _navVis(t, s, 'always');
            await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatNavMap)));
            final hdr = '${s.t(L10nKey.chatNavMap)} (2/2)';
            const gh = 'GitHub - baros4294/bistre';
            expect(_txt(hdr), findsOne);
            expect(find.textContaining(gh), findsNothing);
            expect(_txt(s.t(L10nKey.chatEmptyIntro)), findsNothing);
            final box = find.ancestor(
              of: _txt(hdr),
              matching: find.byType(ConstrainedBox),
            );
            final r = t.getRect(box.first);
            expect(r.left, greaterThanOrEqualTo(0));
            expect(r.right, lessThanOrEqualTo(sz.width));
            expect(r.top, greaterThanOrEqualTo(0));
            expect(r.bottom, lessThanOrEqualTo(sz.height));
            expect(t.takeException(), isNull);
          },
        );
      }
      final (_, nodes) = seedToolTurnGateway('t1');
      int? jumped;
      final rail = buildNavRail(nodes, (i) => jumped = i);
      final l10n = await pumpFresh(t, rail, settle: true);
      await tapVisible(t, iconButtonByLabel(l10n.t(L10nKey.chatNavMap)));
      await tapVisible(
        t,
        find.textContaining('Bistre is a local-first AI client.'),
      );
      expect(jumped, 3);
      final gwLong = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(
        gwLong,
        title: 'Long thread',
        messages: 16,
        updatedAtMs: 2000,
        body: (i) =>
            'Turn $i with enough text to fill vertical viewport space.\nSecond line of turn $i.',
      );
      await withShell(t, gw: gwLong, (s) async {
        bool vis() => isNavRailVisible(t);
        Future<void> ms(int d) => t.pump(Duration(milliseconds: d));
        Future<void> drag(double dy) async {
          await t.drag(find.byType(CustomScrollView), Offset(0, dy));
          await t.pump();
          await ms(250);
        }

        await _navVis(t, s, 'while_scrolling');
        expect(vis(), isFalse);
        await drag(260);
        expect(vis(), isTrue);
        await ms(4600);
        expect(vis(), isTrue);
        await ms(800);
        expect(vis(), isFalse);
        await drag(-140);
        expect(vis(), isTrue);
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(t.getCenter(find.byType(MessageNavRail)));
        await ms(6000);
        expect(vis(), isTrue);
        await mouse.moveTo(const Offset(10, 10));
        await ms(4800);
        expect(vis(), isTrue);
        await ms(700);
        expect(vis(), isFalse);
        await _navVis(t, s, 'hidden');
        await t.drag(find.byType(CustomScrollView), const Offset(0, 180));
        await ms(300);
        expect(vis(), isFalse);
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
      final activeB = gw.seedNode(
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
        c.toggleSplitView(secondaryThreadId: b.id);
        await pumpFrames(t);
        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(gw.callsTo('listNodesWindow'), isNotEmpty);
        expect(gw.callsTo('listNodes'), isEmpty);
        expect(find.text('Active branch reply'), findsOneWidget);
        expect(find.text('Old sibling branch'), findsNothing);

        // Live NodeCommittedEvent on Secondary updates SplitSecondaryPane without reopen.
        final liveB = gw.seedNode(
          threadId: b.id,
          parentId: activeB.id,
          role: 'user',
          content: 'Live follow-up on B',
        );
        gw.emit(NodeCommittedEvent(liveB));
        await pumpFrames(t);
        expect(find.text('Live follow-up on B'), findsOneWidget);

        // RunsDockPanel refreshes Next Request automatically across thread switches.
        c.toggleStudioPane();
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.studioTabPrompt)));
        await pumpFrames(t);
        expect(c.inspectedRequest?.bodyJson, '{"thread":"${a.id}"}');
        await c.selectThread(b.id);
        await pumpFrames(t);
        expect(c.inspectedRequest?.bodyJson, '{"thread":"${b.id}"}');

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
    'selected _ChatTab switches from borderHairline to 2px accentBrass border when focused',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic;
      });

      final gw = RecordingStubGateway();
      final t1 = gw.seedThread(title: 'First Chat', updatedAtMs: 2000);
      final t2 = gw.seedThread(title: 'Second Chat', updatedAtMs: 1000);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      await ctrl.selectThread(t2.id);
      await ctrl.selectThread(t1.id);

      await pumpFresh(
        tester,
        SizedBox(width: 600, child: ChatTabStrip(controller: ctrl)),
        settle: true,
      );

      final firstTabText = find.text('First Chat');
      final tabBox = find.ancestor(
        of: firstTabText,
        matching: find.byWidgetPredicate(
          (w) =>
              w is DecoratedBox &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color == theme.bgElevated,
        ),
      );
      final before =
          (tester.widget<DecoratedBox>(tabBox).decoration as BoxDecoration)
                  .border!
              as Border;
      expect(before.top.color, theme.borderHairline);
      expect(before.top.width, 1);

      final tabDetector = find.ancestor(
        of: firstTabText,
        matching: find.byType(FocusableActionDetector),
      );
      final target = find.descendant(
        of: tabDetector.first,
        matching: find.byType(GestureDetector),
      );
      Focus.of(tester.element(target.first)).requestFocus();
      await tester.pump();
      await tester.pump();

      final after =
          (tester.widget<DecoratedBox>(tabBox).decoration as BoxDecoration)
                  .border!
              as Border;
      expect(after.top.color, theme.accentBrass);
      expect(after.top.width, 2);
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

  registerSidebarRowOverflowTests();
}
