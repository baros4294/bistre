import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/features/studio/chat_inspector_parts.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

bool _hasTabular(TextStyle? style) =>
    style?.fontFeatures?.contains(const FontFeature.tabularFigures()) ?? false;

void _expectTabularText(WidgetTester tester, Finder finder) {
  final text = tester.widget<Text>(finder);
  expect(_hasTabular(text.style), isTrue);
}

void registerTypographyTabularAndScalingTests() {
  testWidgets(
    'BistreTypography, resolveInkTextStyle, and InkText apply tabularFigures only when enabled',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      expect(
        _hasTabular(BistreTypography.captionMeta(theme.inkMuted)),
        isFalse,
      );
      expect(
        _hasTabular(
          BistreTypography.captionMeta(theme.inkMuted, tabularFigures: true),
        ),
        isTrue,
      );
      expect(
        _hasTabular(
          resolveInkTextStyle(
            InkTextRole.labelStrong,
            theme,
            color: null,
            boldText: false,
            tabularFigures: true,
          ),
        ),
        isTrue,
      );

      await pumpThemed(
        tester,
        const Column(
          children: [
            InkText.caption('plain 123'),
            InkText.caption('tab 456', tabularFigures: true),
          ],
        ),
      );
      expect(
        _hasTabular(tester.widget<Text>(find.text('plain 123')).style),
        isFalse,
      );
      _expectTabularText(tester, find.text('tab 456'));
    },
  );

  testWidgets(
    'compact EngravedButton scales vertical padding with textScaleOf(context)',
    (tester) async {
      Future<double> pumpAtScale(double scale) async {
        await pumpFresh(
          tester,
          Center(
            child: EngravedButton(
              label: 'المشاريع',
              compact: true,
              onPressed: () {},
            ),
          ),
          textScale: scale,
        );
        final pad = tester.widget<Padding>(
          find
              .descendant(
                of: find.byType(EngravedButton),
                matching: find.byType(Padding),
              )
              .first,
        );
        return pad.padding.vertical / 2;
      }

      expect(await pumpAtScale(1.0), 6.0);
      expect(await pumpAtScale(2.0), 12.0);
    },
  );

  testWidgets(
    'chat, composer, and timeline numeric surfaces enable tabularFigures',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New',
        translateKey: l10n.t,
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      final tid = ctrl.activeThread!.id;
      gw
        ..emit(RunStartedEvent(threadId: tid, nodeId: 'n1'))
        ..emit(
          DeltaBatchEvent(
            threadId: tid,
            nodeId: 'n1',
            textDelta: 'one two three',
          ),
        );

      const breakdown = EngineContextBreakdown(
        totalSent: 4200,
        limitTokens: 128000,
        reserveTokens: 4000,
        estimatedRequestCostMicros: 12500,
        categories: [
          EngineContextCategory(kind: 'messages', tokens: 4200, count: 3),
        ],
      );
      const usage = NodeUsageMeta(
        modelId: 'test-chat-model',
        inputTokens: 418,
        outputTokens: 246,
        elapsedMs: 1800,
        costMicros: 3100,
      );

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            children: [
              const UsageDetailsPill(
                usage: usage,
                summaryText: '↑418 ↓246 \$0.0031',
              ),
              Builder(builder: (ctx) => buildUsageBreakdownRows(ctx, usage)),
              const ContextGaugeRing(usage: breakdown, limitTokens: 128000),
              ContextBreakdownPanel(
                breakdown: breakdown,
                limitTokens: 128000,
                sessionSpendMicros: 50000,
                uploadedFilesCount: 0,
                onClose: () {},
              ),
              InlineLiveRunStatus(controller: ctrl),
              UnifiedThinkingToolDrawer(
                steps: const [
                  ThoughtTimelineStep(
                    id: 't1',
                    index: 1,
                    text: 'Planning',
                    durationMs: 2400,
                  ),
                ],
                totalDurationMs: 2400,
                onCopyCode: (_) {},
              ),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      ctrl.liveTurn.flush();
      await tester.pump();

      _expectTabularText(tester, find.text('↑418 ↓246 \$0.0031'));
      _expectTabularText(tester, find.text('418'));
      _expectTabularText(
        tester,
        find
            .descendant(
              of: find.byType(ContextGaugeRing),
              matching: find.byType(Text),
            )
            .first,
      );
      _expectTabularText(
        tester,
        find
            .descendant(
              of: find.byType(ContextBreakdownPanel),
              matching: find.textContaining('%'),
            )
            .first,
      );
      _expectTabularText(
        tester,
        find
            .descendant(
              of: find.byType(InlineLiveRunStatus),
              matching: find.byType(Text),
            )
            .first,
      );
      _expectTabularText(
        tester,
        find
            .descendant(
              of: find.byType(UnifiedThinkingToolDrawer),
              matching: find.byType(Text),
            )
            .first,
      );
    },
  );

  testWidgets(
    'inspector and spend breakdown numeric surfaces enable tabularFigures',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New',
        translateKey: l10n.t,
      );
      final limitCtrl = TextEditingController();
      final limitFocus = FocusNode();
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
        limitCtrl.dispose();
        limitFocus.dispose();
      });
      await ctrl.bootstrap('memory');
      await ctrl.updateActiveThreadOverrides(temperatureMilli: 700);

      await pumpThemed(
        tester,
        Builder(
          builder: (context) {
            final theme = BistreTheme.of(context);
            final localizations = BistreLocalizations.of(context);
            return SingleChildScrollView(
              child: Column(
                children: [
                  SizedBox(
                    height: 600,
                    child: ChatInspectorDrawer(controller: ctrl),
                  ),
                  buildInspectorDisclosure(
                    theme,
                    label: 'Generation',
                    badge: '2 custom',
                    open: false,
                    reduceMotionOverride: true,
                    onToggle: () {},
                    child: const SizedBox.shrink(),
                  ),
                  buildInspectorUsageSpend(
                    theme,
                    localizations,
                    (730, 342, 4600),
                    limitCtrl,
                    limitFocus,
                    hasActiveLimit: false,
                    limitInvalid: false,
                    onLimitChanged: () {},
                    onApplyLimit: () {},
                    onRemoveLimit: () {},
                  ),
                  const BudgetTodaySpendCard(
                    spendBadgeLabel: '\$1.42 / \$5.00',
                    isUnlimited: false,
                    ratio: 0.28,
                    reduceMotionOverride: true,
                  ),
                ],
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();

      _expectTabularText(tester, find.text('0.70'));
      _expectTabularText(tester, find.text('2 custom'));
      _expectTabularText(tester, find.textContaining('730'));
      _expectTabularText(tester, find.textContaining('0.0046'));
      _expectTabularText(tester, find.text('\$1.42 / \$5.00'));
    },
  );
}
