import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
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

  testWidgets(
    'SpendBreakdownSection renders daily spend strip and exports CSV and JSON ledgers',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_ledger_export_');
      final sep = Platform.pathSeparator;
      final csvPath = '${dir.path}${sep}ledger.csv',
          jsonPath = '${dir.path}${sep}ledger.json';
      addTearDown(() => dir.deleteSync(recursive: true));
      final fmts = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method != 'saveLocalFile') return null;
        final name = '${(call.arguments as Map?)?['defaultName'] ?? ''}';
        return name.endsWith('.json') ? jsonPath : csvPath;
      });
      EngineDailySpendRow day(String d, int r, int c) => EngineDailySpendRow(
        dayUtc: d,
        requests: r,
        inputTokens: 160,
        outputTokens: 90,
        costMicros: c,
      );
      final breakdown = EngineWalletSpendBreakdown(
        totalRequests: 3,
        totalInputTokens: 460,
        totalOutputTokens: 290,
        totalCostMicros: 6500,
        byModel: const <EngineSpendBreakdownRow>[
          EngineSpendBreakdownRow(
            key: 'test-reasoning-model',
            requests: 1,
            inputTokens: 900,
            outputTokens: 300,
            costMicros: 900000,
          ),
        ],
        byDay: [day('2026-01-01', 2, 2000), day('2026-01-02', 1, 4500)],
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
        SpendBreakdownSection(controller: ctrl),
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
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(seconds: 5)) {
          await tester.pump();
          final m = ctrl.toast.value;
          if (m != null && m.id != prevId) break;
          await tester.runAsync(() {
            final tick = Completer<void>();
            Timer(const Duration(milliseconds: 5), tick.complete);
            return tick.future;
          });
        }
        expect(ctrl.toast.value?.id, isNot(prevId));
        expect(ctrl.toast.value?.key, L10nKey.toastLedgerExported);
        await tester.pumpAndSettle();
      }
      expect(fmts, const ['csv', 'json']);
      expect(File(csvPath).readAsStringSync(), 'id,cost_micros\n1,6500\n');
      expect(File(jsonPath).readAsStringSync(), '[{"id":"1"}]');
      expect(tester.takeException(), isNull);
    },
  );
}
