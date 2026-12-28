import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerComposerResponsiveCases() {
  testWidgets(
    'FolioComposer stacks streaming controls cleanly on 320x568 and 390x844 at 1.0x and 2.0x',
    (t) async {
      for (final (size, scale, theme) in const [
        (Size(320, 568), 1.0, BistreThemeData.warmSepia),
        (Size(320, 568), 2.0, BistreThemeData.warmDark),
        (Size(390, 844), 1.0, BistreThemeData.warmSepia),
        (Size(390, 844), 2.0, BistreThemeData.warmDark),
      ]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        final focus = FocusNode();
        addTearDown(() async {
          focus.dispose();
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.lifecycleController.bootstrap('memory');
        final tid = ctrl.activeThread!.id;
        gw.emit(RunStartedEvent(threadId: tid, nodeId: 'stream-node'));
        await pumpFresh(
          t,
          Align(
            alignment: AlignmentDirectional.bottomCenter,
            child: FolioComposer(controller: ctrl, focusNode: focus),
          ),
          size: size,
          textScale: scale,
          theme: theme,
        );
        await t.pump(const Duration(milliseconds: 50));

        await t.enterText(
          find.byKey(const Key('composer_input')),
          'Please keep the existing migration intact',
        );
        await t.pump();

        expect(t.takeException(), isNull);
        final fieldRect = t.getRect(find.byKey(const Key('composer_input')));
        final stopRect = t.getRect(find.byKey(const ValueKey('composer_stop')));
        final queueRect = t.getRect(
          find.byKey(const ValueKey('composer_queue')),
        );
        expect(fieldRect.width, greaterThan(size.width * 0.65));
        expect(stopRect.top, greaterThanOrEqualTo(fieldRect.bottom - 1));
        expect(queueRect.top, greaterThanOrEqualTo(fieldRect.bottom - 1));
      }
    },
  );

  testWidgets(
    'SharedTodoLedgerBar caps 25 todo items to viewport bounds and scrolls in ScrollEdgeFade on 500h',
    (t) async {
      final todos = <EngineTodoItemRecord>[
        for (var i = 1; i <= 25; i++)
          EngineTodoItemRecord(
            id: 't$i',
            threadId: 'th-1',
            title: 'Todo item $i for responsive scrolling verification',
            status: i <= 5
                ? 'completed'
                : i == 6
                ? 'in_progress'
                : 'pending',
          ),
      ];
      await pumpFresh(
        t,
        Align(
          alignment: AlignmentDirectional.bottomCenter,
          child: SizedBox(
            width: 360,
            child: SharedTodoLedgerBar(
              todos: todos,
              reduceMotionOverride: true,
            ),
          ),
        ),
        size: const Size(390, 500),
        settle: true,
      );

      await t.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
      await t.pumpAndSettle();

      expect(t.takeException(), isNull);
      final barRect = t.getRect(
        find.byKey(const Key('shared_todo_ledger_bar')),
      );
      expect(barRect.height, lessThan(260));
      expect(find.byType(ScrollEdgeFade), findsOneWidget);
      final scrollFinder = find.descendant(
        of: find.byType(ScrollEdgeFade),
        matching: find.byType(SingleChildScrollView),
      );
      expect(scrollFinder, findsOneWidget);

      await t.drag(scrollFinder, const Offset(0, -600));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'buildComposerSteeringBanner truncates a 120-character filename with ellipsis at 320px',
    (t) async {
      final longName = '${'very_long_attachment_filename_' * 4}.txt';
      final queue = <EngineSteeringMessage>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineSteeringMessage>('enqueueSteering', (c) {
          final msg = EngineSteeringMessage(
            id: 'steer-long-file',
            threadId: c.named['threadId']! as String,
            content: c.named['content']! as String,
            status: 'pending',
            lane: 'steer',
            createdAtMs: 1000,
            attachmentsJson: jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'name': longName,
                'mime_type': 'text/plain',
                'size_bytes': 512,
              },
            ]),
          );
          queue.add(msg);
          return msg;
        })
        ..on<List<EngineSteeringMessage>>(
          'listPendingSteering',
          (c) => queue
              .where((m) => m.threadId == c.arg(0))
              .toList(growable: false),
        );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      gw.emit(
        RunStartedEvent(threadId: ctrl.activeThread!.id, nodeId: 'run-1'),
      );
      await ctrl.sessionOpsController.enqueueSteeringMessage(
        'Check attached file',
      );

      for (final scale in const [1.0, 2.0]) {
        await pumpFresh(
          t,
          SizedBox(
            width: 320,
            child: Builder(
              builder: (ctx) => buildComposerSteeringBanner(ctx, ctrl, (_) {}),
            ),
          ),
          size: const Size(320, 568),
          textScale: scale,
          settle: true,
        );
        expect(t.takeException(), isNull);
        final nameFinder = find.text(longName);
        expect(nameFinder, findsOneWidget);
        expect(t.widget<Text>(nameFinder).overflow, TextOverflow.ellipsis);
        expect(t.getRect(nameFinder).right, lessThanOrEqualTo(320.0));
      }
    },
  );

  testWidgets(
    'ComposerToolsControl stacks rows cleanly at 200% text scale and RTL in 280-320px popover',
    (t) async {
      for (final (locale, theme) in const [
        ('en', BistreThemeData.warmSepia),
        ('ar', BistreThemeData.warmDark),
      ]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.lifecycleController.bootstrap('memory');
        final asst = ctrl.activeAssistant!;
        await ctrl.assistantCatalogController.saveAssistantTools(
          asst.id,
          const AssistantToolConfig(trustPreset: 'strict'),
        );

        final l10n = await pumpFresh(
          t,
          Align(
            alignment: AlignmentDirectional.bottomCenter,
            child: ComposerAddControl(
              controller: ctrl,
              onInsertTrigger: (_) {},
            ),
          ),
          size: const Size(320, 640),
          textScale: 2.0,
          locale: locale,
          theme: theme,
          settle: true,
        );

        await t.tap(find.byType(ComposerAddControl));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_add_tools')));
        await t.pumpAndSettle();

        expect(t.takeException(), isNull);
        expect(find.byType(LabelControlLayout), findsNWidgets(3));
        final dropdownFinder = find.byKey(
          const ValueKey('composer_tool_access_dropdown'),
        );
        expect(dropdownFinder, findsOneWidget);
        final headingRect = t.getRect(
          find.text(l10n.t(L10nKey.settingsTrustPresetHeading)),
        );
        final dropdownRect = t.getRect(dropdownFinder);
        expect(dropdownRect.top, greaterThanOrEqualTo(headingRect.bottom - 1));

        final resetFinder = find.text(l10n.t(L10nKey.chatToolsResetToGlobal));
        expect(resetFinder, findsOneWidget);
      }
    },
  );
}
