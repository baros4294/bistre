@Tags(<String>['ffi'])
library;

import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ffi_journey_harness.dart';

Future<(FrbBistreEngineGateway, FolioController, LoopbackProviderServer)>
_bootJourney2App(WidgetTester tester, {required String prefix}) async {
  final libPath = locateFfiLibrary();
  expect(
    libPath,
    isNotNull,
    reason: 'Build libbistre_ffi with `cargo build -p bistre-ffi` first.',
  );

  final server = LoopbackProviderServer();
  await server.start();

  final gateway = FrbBistreEngineGateway(libraryPath: libPath);
  final tmpDir = openIsolatedFfiDir(gateway, prefix: prefix);
  await gateway.init(tmpDir.path);
  final provider = await gateway.createProvider(
    name: 'Loopback SSE',
    dialect: 'custom_openai',
    baseUrl: server.baseUrl,
    defaultModel: 'loopback-j2-model',
    iconSlug: 'ollama',
    customIconPath: '',
  );
  await gateway.applySettingMutation(
    EngineSettingMutation.textValue('active_provider_id', provider.id),
  );
  await gateway.applySettingMutation(
    const EngineSettingMutation.textValue(
      'active_model_id',
      'loopback-j2-model',
    ),
  );

  final l10n = BistreLocalizationController();
  final controller = FolioController(
    gateway: gateway,
    defaultThreadTitle: 'Journey 2 Chat',
    onLocaleSynced: l10n.setLocale,
    onClockFormatSynced: l10n.setClockFormat,
    isDevEnvironment: true,
  );
  addTearDown(controller.dispose);
  await controller.lifecycleController.bootstrap(tmpDir.path);
  l10n.setLocale('en');

  await tester.pumpWidget(
    BistreApp(l10nController: l10n, folioController: controller),
  );
  await tester.pumpAndSettle();
  return (gateway, controller, server);
}

void main() {
  testWidgets(
    'Journey 2: fresh thread blocks blank prompts, switches empty threads',
    (tester) async {
      final (gateway, controller, _) = await _bootJourney2App(
        tester,
        prefix: 'bistre_j2_cold_',
      );
      final firstId = controller.activeThread!.id;
      expect(await gateway.listNodes(firstId), isEmpty);

      expect(
        await controller.composerDraftController.submitPassage('   \n\t  '),
        isFalse,
      );
      expect(controller.isStreaming, isFalse);
      expect(await gateway.listNodes(firstId), isEmpty);

      await controller.threadController.createNewFolio(title: 'Second Empty');
      await tester.pump();
      final secondId = controller.activeThread!.id;
      expect(secondId, isNot(firstId));
      expect(await gateway.listNodes(secondId), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Journey 2: streaming turn, edit/branch switching, multi-thread switching',
    (tester) async {
      final (gateway, controller, server) = await _bootJourney2App(
        tester,
        prefix: 'bistre_j2_happy_',
      );
      final thread1Id = controller.activeThread!.id;

      server.nextChunks = const <String>[
        'First chunk of ',
        'the real FFI streamed reply.',
      ];
      expect(
        await controller.composerDraftController.submitPassage(
          'Hello from Journey 2',
        ),
        isTrue,
      );
      await waitUntil(() => !controller.isStreaming, tester: tester);
      final turn1Nodes = await gateway.listNodes(thread1Id);
      expect(
        turn1Nodes.any(
          (n) =>
              n.role == 'assistant' &&
              n.content.contains('real FFI streamed reply'),
        ),
        isTrue,
      );

      // Edit user message to create a sibling branch and explicitly switch back and forth.
      final firstUser = turn1Nodes.firstWhere((n) => n.role == 'user');
      server.nextChunks = const <String>['Branched reply version two.'];
      final edited = await controller.messageMutationController
          .editUserMessageAndResend(firstUser.id, 'Edited prompt for branch 2');
      expect(edited, isTrue);
      await waitUntil(() => !controller.isStreaming, tester: tester);

      final branchNodes = await gateway.listNodes(thread1Id);
      final rootSiblings = branchNodes
          .where((n) => n.parentId == firstUser.parentId)
          .toList();
      expect(rootSiblings.length, greaterThanOrEqualTo(2));
      final editedUser = rootSiblings.firstWhere((n) => n.id != firstUser.id);

      controller.threadBranchController.focusBranchNode(firstUser.id);
      await waitUntil(
        () => controller.visibleBranchNodes.any((n) => n.id == firstUser.id),
        tester: tester,
      );
      expect(
        controller.visibleBranchNodes.any((n) => n.id == firstUser.id),
        isTrue,
      );
      controller.threadBranchController.focusBranchNode(editedUser.id);
      await waitUntil(
        () => controller.visibleBranchNodes.any((n) => n.id == editedUser.id),
        tester: tester,
      );
      expect(
        controller.visibleBranchNodes.any((n) => n.id == editedUser.id),
        isTrue,
      );

      // Switch to a second thread, stream a turn, and switch back to thread 1.
      await controller.threadController.createNewFolio(title: 'Thread Two');
      await tester.pump();
      final thread2Id = controller.activeThread!.id;
      expect(thread2Id, isNot(thread1Id));
      server.nextChunks = const <String>['Reply on thread two.'];
      expect(
        await controller.composerDraftController.submitPassage(
          'Prompt on thread two',
        ),
        isTrue,
      );
      await waitUntil(() => !controller.isStreaming, tester: tester);
      expect(
        (await gateway.listNodes(thread2Id))
            .any((n) => n.content.contains('Reply on thread two.')),
        isTrue,
      );

      await controller.threadController.selectThread(thread1Id);
      await tester.pump();
      expect(controller.activeThread?.id, thread1Id);
      expect(
        controller.visibleBranchNodes.any(
          (n) => n.content.contains('Branched reply version two.'),
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Journey 2: autoscroll unlock, mid-stream cancel, mid-stream thread',
    (tester) async {
      final (gateway, controller, server) = await _bootJourney2App(
        tester,
        prefix: 'bistre_j2_int_',
      );
      final threadAId = controller.activeThread!.id;

      final holdGate = Completer<void>();
      final sent = Completer<void>();
      server
        ..nextChunks = List<String>.generate(
          24,
          (i) =>
              'Paragraph $i with enough prose to create scrollable overflow.\n\n',
        )
        ..holdAfterFirstChunk = holdGate
        ..firstChunkSent = sent;

      await controller.composerDraftController.submitPassage(
        'Generate long output',
      );
      await waitUntil(
        () => controller.isStreaming && sent.isCompleted,
        tester: tester,
      );

      final scrollFinder = find.byType(Scrollable).first;
      await tester.drag(scrollFinder, const Offset(0, 260));
      await tester.pump();
      await controller.composerDraftController.cancelStreaming();
      if (!holdGate.isCompleted) holdGate.complete();
      await waitUntil(() => !controller.isStreaming, tester: tester);
      expect(controller.isStreaming, isFalse);

      // Start a second gated stream on thread A, switch to thread B mid-stream, and cancel thread A.
      await controller.threadController.createNewFolio(title: 'Thread B');
      final threadBId = controller.activeThread!.id;
      await controller.threadController.selectThread(threadAId);
      await tester.pump();
      final holdGate2 = Completer<void>();
      final sent2 = Completer<void>();
      server
        ..nextChunks = const <String>['Chunk A1 ', 'Chunk A2']
        ..holdAfterFirstChunk = holdGate2
        ..firstChunkSent = sent2;

      await controller.composerDraftController.submitPassage(
        'Stream then switch threads',
      );
      await waitUntil(
        () => controller.isThreadStreaming(threadAId) && sent2.isCompleted,
        tester: tester,
      );
      await controller.threadController.selectThread(threadBId);
      await tester.pump();
      expect(controller.activeThread?.id, threadBId);

      await controller.composerDraftController.cancelStreamingFor(threadAId);
      if (!holdGate2.isCompleted) holdGate2.complete();
      await waitUntil(
        () => !controller.isThreadStreaming(threadAId),
        tester: tester,
      );
      expect(controller.isThreadStreaming(threadAId), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Journey 2: provider HTTP 400 surfaces diagnostic, next turn recovers',
    (tester) async {
      final (gateway, controller, server) = await _bootJourney2App(
        tester,
        prefix: 'bistre_j2_err_',
      );
      final threadId = controller.activeThread!.id;

      server.failNextChatStatus = HttpStatus.badRequest;
      await controller.composerDraftController.submitPassage(
        'Trigger recoverable provider error',
      );
      await waitUntil(
        () =>
            !controller.isStreaming &&
            controller.session.lastDiagnosticKey != null,
        tester: tester,
      );
      expect(controller.session.lastDiagnosticKey, isNotNull);

      server
        ..failNextChatStatus = null
        ..nextChunks = const <String>['Recovered cleanly after HTTP 400.'];
      await controller.composerDraftController.submitPassage('Verify recovery');
      await waitUntil(() => !controller.isStreaming, tester: tester);
      final finalNodes = await gateway.listNodes(threadId);
      expect(
        finalNodes.any(
          (n) => n.content.contains('Recovered cleanly after HTTP 400.'),
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
