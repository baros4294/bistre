import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerAsyncPanelTests() {
  test('AsyncPanelState exposes tri-state predicates and dataOrNull', () {
    const loading = AsyncPanelState<int>.loading();
    const refreshing = AsyncPanelState<int>.refreshing(7);
    const ready = AsyncPanelState<int>.ready(42);
    const empty = AsyncPanelState<int>.empty();
    final err = AsyncPanelState<int>.error(StateError('boom'));
    expect(
      (loading.isLoading, loading.isBusy, loading.dataOrNull),
      (true, true, null),
    );
    expect(
      (refreshing.isRefreshing, refreshing.isBusy, refreshing.dataOrNull),
      (true, true, 7),
    );
    expect(
      (ready.dataOrNull, ready.isBusy, empty.dataOrNull),
      (42, false, null),
    );
    expect((err.hasError, err.dataOrNull), (true, null));
  });

  testWidgets(
    'FolioAsyncPanel renders skeleton, refresh bar, error retry, and stops shimmer on reduce motion',
    (tester) async {
      var retried = 0;
      AsyncPanelState<String> state = const AsyncPanelState<String>.loading();
      late StateSetter rebuild;

      final l10n = await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return FolioAsyncPanel<String>(
              state: state,
              reduceMotionOverride: true,
              emptyAnnouncement: 'Nothing here',
              onRetry: () => retried++,
              emptyBuilder: (_) => const InkText('Nothing here'),
              builder: (_, data) => InkText(data),
            );
          },
        ),
        settle: true,
      );

      expect(find.byType(BistreLiveStatus), findsOneWidget);
      expect(find.text('Nothing here'), findsNothing);

      rebuild(() => state = const AsyncPanelState<String>.refreshing('Prior'));
      await tester.pumpAndSettle();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.text('Prior'), findsOneWidget);

      rebuild(() => state = AsyncPanelState<String>.error(StateError('fail')));
      await tester.pumpAndSettle();
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.asyncPanelLoadFailed)), findsOneWidget);
      await tester.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await tester.pump();
      expect(retried, 1);

      rebuild(() => state = const AsyncPanelState<String>.empty());
      await tester.pumpAndSettle();
      expect(find.text('Nothing here'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatFilesTab shows skeletons while pending, empty after both settle, and recovers on Retry',
    (t) async {
      var filesCompleter = Completer<List<EngineChatFile>>()
        ..complete(const []);
      var cpsCompleter = Completer<List<EngineCheckpoint>>()
        ..complete(const []);
      var failFiles = false;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineChatFile>>('listChatFiles', (_) {
          if (failFiles) return Future<List<EngineChatFile>>.error('io_err');
          return filesCompleter.future;
        })
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => cpsCompleter.future,
        );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_studio_files_async',
      );

      filesCompleter = Completer<List<EngineChatFile>>();
      cpsCompleter = Completer<List<EngineCheckpoint>>();
      final l10n = await pumpFresh(
        t,
        SizedBox(
          width: 340,
          height: 520,
          child: ListenableBuilder(
            listenable: ctrl,
            builder: (_, _) => ChatFilesTab(controller: ctrl),
          ),
        ),
      );
      await t.pump();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsNothing);

      cpsCompleter.complete(const <EngineCheckpoint>[]);
      await t.pump();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsNothing);

      filesCompleter.complete(const <EngineChatFile>[]);
      await t.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsOneWidget);

      failFiles = true;
      cpsCompleter = Completer<List<EngineCheckpoint>>()..complete(const []);
      await ctrl.refreshChatFiles();
      await t.pumpAndSettle();
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.commonRetry)), findsOneWidget);

      failFiles = false;
      filesCompleter = Completer<List<EngineChatFile>>()..complete(const []);
      cpsCompleter = Completer<List<EngineCheckpoint>>()..complete(const []);
      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await t.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
}
