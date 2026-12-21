import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerDraftCostTests() {
  testWidgets(
    'FolioComposer debounces draft breakdown updates and ignores out-of-order responses',
    (tester) async {
      final first = Completer<EngineContextBreakdown>(),
          second = Completer<EngineContextBreakdown>();
      final seen = <String>[];
      EngineContextBreakdown bd(int sent, [int? cost]) =>
          EngineContextBreakdown(
            totalSent: sent,
            limitTokens: 100000,
            estimatedRequestCostMicros: cost,
          );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineContextBreakdown>('contextBreakdown', (call) {
          final draft = (call.named['draft'] as String?) ?? '';
          if (draft.isEmpty) return bd(500);
          seen.add(draft);
          return draft == 'first'
              ? first.future
              : (draft == 'second' ? second.future : bd(700));
        });
      await seedConversation(gw, title: 'Draft Cost', messages: 1);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final focus = FocusNode();
      addTearDown(() async {
        focus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_composer_debounce');
      await pumpFresh(
        tester,
        FolioComposer(controller: ctrl, focusNode: focus),
        size: const Size(1280, 800),
        settle: true,
      );
      final input = find.byType(EditableText);
      await tester.enterText(input, 'ignored');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(input, 'first');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seen, const <String>['first']);
      await tester.enterText(input, 'second');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seen, const <String>['first', 'second']);
      second.complete(bd(900, 9000));
      await pumpFrames(tester);
      first.complete(bd(600, 1000));
      await pumpFrames(tester);
      expect(ctrl.contextBreakdown.value.totalSent, 900);
      expect(ctrl.contextBreakdown.value.estimatedRequestCostMicros, 9000);
    },
  );
}
