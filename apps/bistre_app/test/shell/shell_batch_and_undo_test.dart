import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_projects.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show seedProjectGateway;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';

Finder _txt(String s) => find.text(s);
const _tap = tapVisible, _do = pumpAct;

Finder _sidebarText(String s) =>
    find.descendant(of: find.byType(FolioSidebar), matching: find.text(s));

Finder _headerSem(String label) => find.descendant(
  of: find.byType(ChatHeaderActions),
  matching: find.bySemanticsLabel(label),
);

(RecordingStubGateway, EngineThread, EngineThread) _seedSidebarFixture() {
  final (gw, _) = seedProjectGateway();
  final loose = gw.threads.firstWhere((t) => t.workspaceId != 'p1');
  final extra = gw.seedThread(title: 'Second Loose', updatedAtMs: 3000);
  return (gw, loose, extra);
}

void main() {
  testWidgets(
    'context menu Move to project relocates single chat and clears back',
    (t) async {
      final (gw, loose, _) = _seedSidebarFixture();
      await withShell(t, gw: gw, (s) async {
        final row = _sidebarText(loose.title);
        expect(row, findsOneWidget);

        await t.tap(row, buttons: kSecondaryButton);
        await t.pumpAndSettle();

        final moveEntry = find.text(s.t(L10nKey.threadMoveToProject));
        expect(moveEntry, findsOneWidget);
        await t.tap(moveEntry);
        await t.pumpAndSettle();

        expect(find.byType(SidebarProjectPickerDialog), findsOneWidget);
        await t.tap(
          find.descendant(
            of: find.byType(SidebarProjectPickerDialog),
            matching: find.text('Novel'),
          ),
        );
        await t.pumpAndSettle();
        expect(
          s.controller.threads.firstWhere((x) => x.id == loose.id).workspaceId,
          'p1',
        );

        await t.tap(_sidebarText(loose.title), buttons: kSecondaryButton);
        await t.pumpAndSettle();
        await t.tap(find.text(s.t(L10nKey.threadMoveToProject)));
        await t.pumpAndSettle();
        await t.tap(
          find.descendant(
            of: find.byType(SidebarProjectPickerDialog),
            matching: find.text(s.t(L10nKey.chatInspectorNoProject)),
          ),
        );
        await t.pumpAndSettle();
        expect(
          s.controller.threads.firstWhere((x) => x.id == loose.id).workspaceId,
          'ws-default',
        );
      });
    },
  );

  testWidgets('selection mode supports bulk move, pin/unpin, and select all', (
    t,
  ) async {
    final (gw, t1, t2) = _seedSidebarFixture();
    await withShell(t, gw: gw, (s) async {
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
      await t.pumpAndSettle();
      expect(find.byType(SidebarBulkActionBar), findsOneWidget);

      await t.tap(_sidebarText(t1.title));
      await t.tap(_sidebarText(t2.title));
      await t.pumpAndSettle();

      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkMove)));
      await t.pumpAndSettle();
      await t.tap(
        find.descendant(
          of: find.byType(SidebarProjectPickerDialog),
          matching: find.text('Novel'),
        ),
      );
      await t.pumpAndSettle();

      expect(gw.callsTo('moveThreadsToProjectBatch'), hasLength(1));
      expect(
        s.controller.threads.firstWhere((x) => x.id == t1.id).workspaceId,
        'p1',
      );
      expect(
        s.controller.threads.firstWhere((x) => x.id == t2.id).workspaceId,
        'p1',
      );
      expect(find.byType(SidebarBulkActionBar), findsNothing);

      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkSelectAll)));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkPin)));
      await t.pumpAndSettle();

      expect(gw.callsTo('setThreadsPinnedBatch'), hasLength(1));
      expect(s.controller.threads.every((x) => x.isPinned), isTrue);
    });
  });

  testWidgets(
    'bulk delete supports 8s Undo restore and commits atomically on expiry',
    (t) async {
      final (gw, t1, t2) = _seedSidebarFixture();
      await withShell(t, gw: gw, (s) async {
        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        await t.tap(_sidebarText(t1.title));
        await t.tap(_sidebarText(t2.title));
        await t.pumpAndSettle();

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkDelete)));
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), isEmpty);
        expect(s.controller.threads.any((x) => x.id == t1.id), isFalse);
        expect(s.controller.threads.any((x) => x.id == t2.id), isFalse);

        final undo = find.text(s.t(L10nKey.toastUndo));
        expect(undo, findsOneWidget);
        await t.tap(undo);
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), isEmpty);
        expect(s.controller.threads.any((x) => x.id == t1.id), isTrue);
        expect(s.controller.threads.any((x) => x.id == t2.id), isTrue);

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        await t.tap(_sidebarText(t1.title));
        await t.tap(_sidebarText(t2.title));
        await t.pumpAndSettle();
        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkDelete)));
        await t.pump();

        for (var i = 0; i < 9; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), hasLength(1));
        expect(gw.threads.any((x) => x.id == t1.id), isFalse);
        expect(gw.threads.any((x) => x.id == t2.id), isFalse);
      });
    },
  );

  testWidgets(
    'SidebarChatEntriesCache invalidates on workspace change and RTL renders cleanly',
    (t) async {
      final (gw, loose, _) = _seedSidebarFixture();
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        final cache = SidebarChatEntriesCache();
        final before = cache.resolve(
          ctrl: s.controller,
          threads: s.controller.threads,
          collapsedProjects: const <String>{},
          withProjects: true,
        );
        expect(
          before.whereType<ChatListThread>().any(
            (e) => e.thread.id == loose.id && e.inProject,
          ),
          isFalse,
        );

        await pumpAct(
          t,
          () => s.controller.moveThreadToProject(loose.id, 'p1'),
        );
        final after = cache.resolve(
          ctrl: s.controller,
          threads: s.controller.threads,
          collapsedProjects: const <String>{},
          withProjects: true,
        );
        expect(
          after.whereType<ChatListThread>().any(
            (e) => e.thread.id == loose.id && e.inProject,
          ),
          isTrue,
        );

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        expect(find.byType(SidebarBulkActionBar), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'deleteMessageNode defers delete with Undo toast, reparents middle node, and restores on Undo',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Branch chat');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'First');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Middle reply',
      );
      final u2 = gw.seedNode(
        threadId: th.id,
        parentId: a1.id,
        role: 'user',
        content: 'Follow-up',
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [
          u1.id,
          a1.id,
          u2.id,
        ]);
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id, u2.id]);
        expect(c.visibleBranchNodes.last.parentId, u1.id);
        expect(
          (c.toast.value?.key, c.toastActionKey),
          (L10nKey.toastNodeDeleted, L10nKey.toastUndo),
        );
        final undo = _txt(s.t(L10nKey.toastUndo));
        expect(undo, findsOne);
        await _tap(t, undo);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [
          u1.id,
          a1.id,
          u2.id,
        ]);
        expect(c.toast.value?.key, L10nKey.toastRestored);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(gw.callsTo('deleteNode'), isEmpty);
      });
    },
  );

  testWidgets(
    'deleteMessageNode commits after 8s, tracks independent timers, and recovers on failure',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Timers');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'Keep me');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Drop first',
      );
      final u2 = gw.seedNode(
        threadId: th.id,
        parentId: a1.id,
        role: 'user',
        content: 'Drop second',
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        await _do(t, () => c.deleteMessageNode(u2.id), false);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id]);
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList(),
          [a1.id],
        );
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList(),
          [a1.id, u2.id],
        );
        expect(c.toast.value, isNull);

        gw.on<void>(
          'deleteNode',
          (_) => throw StateError('diag.storage.unavailable'),
        );
        await _do(t, () => c.deleteMessageNode(u1.id), false);
        expect(c.visibleBranchNodes, isEmpty);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(c.lastDiagnosticKey, 'diag.storage.unavailable');
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id]);
      });
    },
  );

  testWidgets(
    'pending node deletes flush on pause and mutations, cancel on deleteThread and clearAllThreads',
    (t) async {
      final (gw, a, b) = seedThreadPair('Chat A', 'Chat B');
      final u1 = gw.seedNode(threadId: a.id, role: 'user', content: 'A1');
      final a1 = gw.seedNode(
        threadId: a.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'A2',
      );
      final u2 = gw.seedNode(
        threadId: a.id,
        parentId: a1.id,
        role: 'user',
        content: 'A3',
      );
      final b1 = gw.seedNode(threadId: b.id, role: 'user', content: 'B1');
      List<Object?> deletedIds() =>
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        expect(deletedIds(), isEmpty);
        await c.flushPendingDeletes();
        expect(deletedIds(), [a1.id]);

        await _do(t, () => c.deleteMessageNode(u2.id), false);
        expect(deletedIds(), [a1.id]);
        await _do(t, () => c.submitPassage('Next turn'));
        expect(deletedIds(), [a1.id, u2.id]);

        await _do(t, () => c.deleteMessageNode(u1.id), false);
        await _do(t, () => c.deleteThread(a.id), false);
        await _do(t, () => c.deleteMessageNode(b1.id), false);
        await _do(t, c.clearAllThreads, false);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(deletedIds(), [a1.id, u2.id]);
      });
    },
  );

  testWidgets(
    'Undo delete toast pauses on hover and focus, extends 10x, restores on Undo, and commits on dismiss',
    (t) async {
      final (gw, a, b) = seedThreadPair('First chat', 'Second chat');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteThread(a.id), false);
        expect((c.toast.value?.extendable, c.toast.isPaused), (true, false));

        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(t.getCenter(_txt(s.t(L10nKey.toastDeleted))));
        await t.pump();
        expect(c.toast.isPaused, isTrue);
        await mouse.moveTo(Offset.zero);
        await t.pump();
        expect(c.toast.isPaused, isFalse);

        final undoText = _txt(s.t(L10nKey.toastUndo));
        final undoFocus = Focus.of(t.element(undoText));
        undoFocus.requestFocus();
        await t.pump();
        expect(c.toast.isPaused, isTrue);
        undoFocus.unfocus();
        await t.pump();
        expect(c.toast.isPaused, isFalse);

        final extendBtn = _txt(s.t(L10nKey.toastExtendTime));
        expect(extendBtn, findsOneWidget);
        for (var i = 0; i < 10; i++) {
          await _tap(t, extendBtn);
        }
        expect((c.toast.value?.extensionsUsed, c.toast.canExtend), (10, false));
        expect(extendBtn, findsNothing);

        await _tap(t, undoText);
        expect(c.threads.any((x) => x.id == a.id), isTrue);
        expect(gw.callsTo('deleteThread'), isEmpty);

        await _do(t, () => c.deleteThread(b.id), false);
        final dismissBtn = find.descendant(
          of: find.byType(FolioToastBanner),
          matching: find.byType(BistreIconButton),
        );
        await _tap(t, dismissBtn);
        expect(
          gw.callsTo('deleteThread').map((call) => call.arg(0)),
          contains(b.id),
        );
      });
    },
  );

  testWidgets(
    'Undo delete toast commits superseded delete on replace, pauses for accessibleNavigation, and fits phone 200%',
    (t) async {
      final (gw, a, b) = seedThreadPair('Alpha', 'Beta');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteThread(a.id), false);
        c.showToast(L10nKey.toastCopied);
        await t.pump();
        expect(
          gw.callsTo('deleteThread').map((call) => call.arg(0)),
          contains(a.id),
        );

        t.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(accessibleNavigation: true);
        addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
        await t.pump();
        await _do(t, () => c.deleteThread(b.id), false);
        expect(c.toast.isPaused, isTrue);
      });
      expect(
        gw.callsTo('deleteThread').map((call) => call.arg(0)),
        contains(b.id),
      );

      final (phoneGw, p1, _) = seedThreadPair('Phone chat', 'Other');
      await withShell(t, layout: ShellLayout.phone, scale: 2.0, gw: phoneGw, (
        s,
      ) async {
        await _do(t, () => s.controller.deleteThread(p1.id), false);
        expect(_txt(s.t(L10nKey.toastUndo)), findsOneWidget);
        expect(_txt(s.t(L10nKey.toastExtendTime)), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Escape and Android Back dismiss overflow popover before underlying panels',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        await tapSettled(t, _headerSem(actionsLabel));
        await tapSettled(t, find.text(s.t(L10nKey.shellHeaderSearchMessages)));
        expect(c.searchPanelOpen, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);

        await popRoute(t);
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsNothing);
        expect(c.searchPanelOpen, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsNothing);
        expect(c.searchPanelOpen, isTrue);

        await popRoute(t);
        expect(c.searchPanelOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Header actions and overflow popover render cleanly at 200% text scale in RTL',
    (t) async {
      for (final layout in const <ShellLayout>[
        ShellLayout.desktop,
        ShellLayout.phone,
      ]) {
        await withShell(t, layout: layout, locale: 'ar', scale: 2.0, (s) async {
          final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
          expect(_headerSem(actionsLabel), findsOneWidget);
          await tapSettled(t, _headerSem(actionsLabel));
          expect(
            find.text(s.t(L10nKey.shellHeaderSearchMessages)),
            findsOneWidget,
          );
          expect(find.text(s.t(L10nKey.chatInspectorTitle)), findsOneWidget);
          expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'header search counter, CommandPalette, and TabSwitcherModal expose live regions',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = t.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        final gw = seedTripGateway();
        for (var i = 0; i < 4; i++) {
          gw.seedThread(title: 'Topic $i', updatedAtMs: 500 + i);
        }
        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.toggleSearchPanel();
          await pumpFrames(t, 4);
          final searchInput = find.descendant(
            of: find.byWidgetPredicate(
              (w) =>
                  w is QuillInput &&
                  w.placeholder == s.t(L10nKey.shellSearchPlaceholder),
            ),
            matching: find.byType(EditableText),
          );
          await t.enterText(searchInput, 'Porto');
          await t.pump(const Duration(milliseconds: 300));
          await pumpFrames(t, 4);
          await t.pump(BistreLiveStatus.defaultDebounce);
          await pumpFrames(t, 2);
          final countText = s.t(L10nKey.shellSearchResults, {
            'count': c.searchHits.length,
          });
          expect(
            liveState(
              find.ancestor(
                of: find.text(countText),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, countText),
          );

          c.toggleCommandPalette();
          await pumpFrames(t, 4);
          await t.enterText(
            find.descendant(
              of: find.byType(CommandPalette),
              matching: find.byType(EditableText),
            ),
            'zzzz_no_match',
          );
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.descendant(
                of: find.byType(CommandPalette),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.paletteEmpty)),
          );
          c.toggleCommandPalette();
          await pumpFrames(t, 2);

          for (var i = 0; i < 3; i++) {
            await c.createNewFolio(title: 'Tab $i');
          }
          c.openTabSwitcher();
          await pumpFrames(t, 4);
          await t.enterText(
            find.descendant(
              of: find.byType(TabSwitcherModal),
              matching: find.byType(EditableText),
            ),
            'zzzz_no_match',
          );
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.descendant(
                of: find.byType(TabSwitcherModal),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.shellTabsNoMatches)),
          );
          c.closeTabSwitcher();
          await pumpFrames(t, 2);
        });
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'SpendBreakdownSection renders daily spend strip and exports CSV and JSON ledgers',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_ledger_export_');
      final csvPath = '${dir.path}${Platform.pathSeparator}ledger.csv';
      final jsonPath = '${dir.path}${Platform.pathSeparator}ledger.json';
      addTearDown(() => dir.deleteSync(recursive: true));
      final fmts = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method != 'saveLocalFile') return null;
        final name =
            ((call.arguments as Map?)?['defaultName'] as String?) ?? '';
        return name.endsWith('.json') ? jsonPath : csvPath;
      });
      const breakdown = EngineWalletSpendBreakdown(
        totalRequests: 3,
        totalInputTokens: 460,
        totalOutputTokens: 290,
        totalCostMicros: 6500,
        byModel: [
          EngineSpendBreakdownRow(
            key: 'test-chat-model',
            requests: 3,
            inputTokens: 460,
            outputTokens: 290,
            costMicros: 6500,
          ),
        ],
        byDay: [
          EngineDailySpendRow(
            dayUtc: '2026-01-01',
            requests: 2,
            inputTokens: 160,
            outputTokens: 90,
            costMicros: 2000,
          ),
          EngineDailySpendRow(
            dayUtc: '2026-01-02',
            requests: 1,
            inputTokens: 300,
            outputTokens: 200,
            costMicros: 4500,
          ),
        ],
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>(
          'getWalletSpendBreakdown',
          (_) => breakdown,
        )
        ..on<String>('exportWalletLedger', (call) {
          final fmt = call.arg(1)! as String;
          fmts.add(fmt);
          return fmt == 'csv' ? 'id,cost_micros\n1,6500\n' : '[{"id":"1"}]';
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_ledger_export_test');
      await pumpFresh(
        tester,
        BudgetSafetySettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(
        find.byKey(const ValueKey<String>('spend_daily_strip')),
        findsOneWidget,
      );
      expect(find.textContaining('2026-01-01'), findsOneWidget);
      for (final keyName in const ['spend_export_csv', 'spend_export_json']) {
        final prevId = ctrl.toast.value?.id;
        await tester.tap(find.byKey(ValueKey<String>(keyName)));
        for (var i = 0; i < 200; i++) {
          await tester.pump();
          final msg = ctrl.toast.value;
          if (msg != null &&
              msg.id != prevId &&
              msg.key == L10nKey.toastExported)
            break;
          await tester.runAsync(() => Future<void>(() {}));
        }
        await tester.pumpAndSettle();
      }
      expect(fmts, const ['csv', 'json']);
      expect(File(csvPath).readAsStringSync(), 'id,cost_micros\n1,6500\n');
      expect(File(jsonPath).readAsStringSync(), '[{"id":"1"}]');
      expect(tester.takeException(), isNull);
    },
  );
}
