import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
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
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_composer_debounce');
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

  testWidgets(
    'ContextGaugeRing and ContextBreakdownPanel render pre-send cost when priced',
    (tester) async {
      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 2000, count: 2),
            ],
            totalSent: 2000,
            limitTokens: 100000,
            estimatedRequestCostMicros: 4200,
          ),
        ),
      );
      expect(find.textContaining(r'$0.0042'), findsOneWidget);

      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(totalSent: 2000, limitTokens: 100000),
        ),
      );
      expect(find.textContaining(r'$'), findsNothing);

      final l10n = await pumpFresh(
        tester,
        ContextBreakdownPanel(
          breakdown: const EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 1200, count: 2),
              EngineContextCategory(kind: 'draft', tokens: 300),
            ],
            totalSent: 1500,
            limitTokens: 128000,
            estimatedRequestCostMicros: 3500,
          ),
          limitTokens: 128000,
          sessionSpendMicros: 25000,
          uploadedFilesCount: 0,
          onClose: () {},
        ),
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextEstRequestCost, {'cost': r'$0.0035'}),
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextSessionCost, {'cost': r'$0.02'}),
        ),
        findsOneWidget,
      );
    },
  );
}
