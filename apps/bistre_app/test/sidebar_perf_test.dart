import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

void main() {
  testWidgets(
    'FolioSidebar skips recomputes on active-thread updates and runs on list mutations',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Alpha', updatedAtMs: 1000);
      final t2 = gw.seedThread(title: 'Beta', updatedAtMs: 900);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      var recomputes = 0;
      await pumpFresh(
        tester,
        FolioSidebar(
          controller: ctrl,
          onSelectThreadComplete: () {},
          debugOnRecompute: () => recomputes++,
        ),
      );
      expect(recomputes, 1);

      // Active-thread-only updates must not trigger _recomputeSidebarState.
      ctrl.threadStore.restoredDraft = 'draft edit';
      ctrl.threadStore.draftSavedState.value = true;
      ctrl.notify(StoreMask.thread);
      await tester.pump();

      ctrl.threadStore.selectedChildIndex['root'] = 1;
      ctrl.threadStore.branchSelectionVersion++;
      ctrl.notify(StoreMask.thread);
      await tester.pump();

      ctrl.threadStore.renderProjection = EngineRenderProjection(
        threadId: t1.id,
      );
      ctrl.threadStore.bumpThreadRevision(t1.id);
      ctrl.notify(StoreMask.thread);
      await tester.pump();
      expect(recomputes, 1);

      // Adding a thread recomputes sidebar state.
      final t3 = gw.seedThread(title: 'Gamma', updatedAtMs: 1100);
      ctrl.threadStore.upsertThread(t3, reorder: true);
      await tester.pump();
      expect(recomputes, 2);

      // Renaming a thread recomputes sidebar state.
      ctrl.threadStore.upsertThread(
        EngineThread(
          id: t1.id,
          workspaceId: t1.workspaceId,
          title: 'Alpha Renamed',
          mode: t1.mode,
          createdAtMs: t1.createdAtMs,
          updatedAtMs: t1.updatedAtMs,
          isPinned: t1.isPinned,
        ),
      );
      await tester.pump();
      expect(recomputes, 3);

      // Pinning a thread recomputes sidebar state.
      ctrl.threadStore.upsertThread(t2.copyWith(isPinned: true), reorder: true);
      await tester.pump();
      expect(recomputes, 4);

      // Archiving a thread recomputes sidebar state.
      ctrl.threadStore.archivedThreadIds = <String>{t2.id};
      await tester.pump();
      expect(recomputes, 5);

      // Reordering threads recomputes sidebar state.
      ctrl.threadStore.threads = ctrl.threadStore.threads.reversed.toList(
        growable: false,
      );
      await tester.pump();
      expect(recomputes, 6);
    },
  );
}
