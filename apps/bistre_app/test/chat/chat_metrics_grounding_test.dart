import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/cost_unavailable_button.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/settings/providers/usage_by_purpose_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/design_fixtures.dart';
import '../support/gallery_harness.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'reading_primitives_cases.dart';

Future<(ShellHarness, EngineNode)> _chatWithSources(WidgetTester tester) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final chat = await seedConversation(
    gw,
    title: 'Weather',
    body: (i) => i == 0 ? 'Will it rain?' : 'Yes, from noon.',
  );
  final reply = gw.nodesOf(chat.id).last;
  gw.on<List<EngineGroundingSource>>(
    'listThreadGrounding',
    (c) => c.arg(0) == chat.id
        ? [
            EngineGroundingSource(
              nodeId: reply.id,
              url: 'https://weather.example/today',
              title: 'Hourly forecast',
              citedText: 'Rain from 12:00',
            ),
          ]
        : const [],
  );
  return (await ShellHarness.pump(tester, gateway: gw), reply);
}

List<String> _mockBrowser(WidgetTester tester, {required bool opens}) {
  final links = <String>[];
  mockHostChannel(tester, (call) {
    if (call.method != 'openWebLink') throw MissingPluginException();
    links.add((call.arguments as Map<Object?, Object?>)['url']! as String);
    return opens;
  });
  return links;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadBundledFonts);

  test('NodeUsageMeta, contextPercent, and webLink parse and bound safely', () {
    expect(
      NodeUsageMeta.tryParse(
        '{"model_id":"m","input_tokens":10,"output_tokens":5,"cost_micros":0,"cost_known":false}',
      )?.costKnown,
      isFalse,
    );
    expect(NodeUsageMeta.tryParse('{"cost_micros":12}')?.costKnown, isTrue);
    final d = NodeUsageMeta.tryParse(
      '{"provider_id":"p1","model_id":"m1","input_tokens":500,"output_tokens":120,'
      '"cached_input_tokens":300,"cache_creation_input_tokens":50,'
      '"reasoning_tokens":80,"first_token_ms":420,"elapsed_ms":2000,"cost_micros":1500}',
    )!;
    expect(
      [
        d.cachedInputTokens,
        d.cacheCreationInputTokens,
        d.reasoningTokens,
        d.firstTokenMs,
      ],
      [300, 50, 80, 420],
    );
    expect(d.tokensPerSecond, closeTo(60.0, 0.1));
    double tps(Map<String, Object?> m) =>
        NodeUsageMeta.tryParse(jsonEncode(m))!.tokensPerSecond!;
    expect(
      tps({
        'input_tokens': 200,
        'output_tokens': 45,
        'first_token_ms': 30000,
        'elapsed_ms': 31500,
        'decode_ms': 1500,
        'decode_tokens': 45,
        'generated_output_tokens': 45,
        'output_chunks': 20,
      }),
      closeTo(44 / 1.5, 0.01),
    );
    expect(
      tps({
        'output_tokens': 450,
        'first_token_ms': 30000,
        'elapsed_ms': 31500,
        'decode_ms': 0,
        'decode_tokens': 450,
        'generated_output_tokens': 450,
        'output_chunks': 1,
      }),
      closeTo(450 / 31.5, 0.01),
    );
    expect(
      tps({'output_tokens': 100, 'elapsed_ms': 2000}),
      closeTo(50.0, 0.01),
    );

    for (final (u, lim, want) in const [
      (398, 1000, '40'),
      (500, 1000, '50'),
      (3, 1000, '<1'),
      (0, 1000, '0'),
      (999, 1000, '99'),
      (1000, 1000, '100'),
    ]) {
      expect(contextPercent(u, lim), want);
    }

    expect(
      BistreDesktopHost.webLink(' HTTPS://Weather.example/a?b=1 '),
      'https://weather.example/a?b=1',
    );
    for (final bad in const [
      'javascript:alert(1)',
      'file:///etc/passwd',
      'ftp://weather.example',
      'https://user:pass@weather.example',
      'weather.example',
      '',
    ]) {
      expect(BistreDesktopHost.webLink(bad), isNull, reason: bad);
    }
  });

  testWidgets('CostUnavailableButton and UsageDetailsPill popovers work', (
    tester,
  ) async {
    final l10n = await pumpFresh(
      tester,
      const Center(
        child: CostUnavailableButton(
          usage: NodeUsageMeta(
            modelId: 'unpriced-model',
            inputTokens: 412,
            outputTokens: 198,
            costKnown: false,
          ),
        ),
      ),
    );
    expect(find.text(l10n.t(L10nKey.chatCostUnavailableBody)), findsNothing);
    await tester.tap(find.byType(CostUnavailableButton));
    await pumpFrames(tester);
    expect(find.text(l10n.t(L10nKey.chatCostUnavailableTitle)), findsOneWidget);
    expect(find.text(l10n.t(L10nKey.chatCostUnavailableBody)), findsOneWidget);
    expect(find.textContaining('unpriced-model'), findsOneWidget);

    final summary = TurnUsageSummary.aggregate(const [
      NodeUsageMeta(inputTokens: 400, outputTokens: 80, costMicros: 1500),
      kSampleLastReqUsage,
    ]);
    await pumpFresh(
      tester,
      Center(
        child: UsageDetailsPill(
          usage: kSampleLastReqUsage,
          turnUsage: summary,
          summaryText: '↑ 500 ↓ 120',
          reduceMotionOverride: true,
        ),
      ),
    );
    await tester.tap(find.text('↑ 500 ↓ 120'));
    await pumpFrames(tester);
    for (final text in const [
      'Last request',
      'Whole turn (2)',
      'First response',
      'First word',
      'Estimated locally',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    await tester.tap(find.text('Whole turn (2)'));
    await pumpFrames(tester);
    expect(find.text('~900'), findsOneWidget);

    final l2 = await pumpFresh(
      tester,
      const Center(
        child: UsageDetailsPill(
          usage: NodeUsageMeta(
            providerName: 'OpenAI',
            modelId: 'model-x',
            inputTokens: 1234,
            outputTokens: 200,
            costMicros: 25000,
            elapsedMs: 2500,
          ),
          summaryText: 'model-x',
          reduceMotionOverride: true,
        ),
      ),
    );
    await tester.tap(find.byType(UsageDetailsPill));
    await pumpFrames(tester);
    for (final text in [
      '1234',
      '200',
      l2.t(L10nKey.chatUsageInputTokens),
      l2.t(L10nKey.chatUsageOutputTokens),
      l2.t(L10nKey.chatUsageDurationLabel),
      '2.5s',
      l2.t(L10nKey.chatUsageSpeedLabel),
      '80.0 tok/s',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
  });

  testWidgets(
    'UsageDetailsPill hover preview bridges onto popover without stealing focus and dismisses on Escape',
    (tester) async {
      final siblingFocus = FocusNode(debugLabel: 'sibling_focus');
      addTearDown(siblingFocus.dispose);

      await pumpFresh(
        tester,
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Focus(
              focusNode: siblingFocus,
              child: const SizedBox(width: 24, height: 24),
            ),
            const UsageDetailsPill(
              usage: NodeUsageMeta(
                providerName: 'OpenAI',
                modelId: 'test-chat-model',
                inputTokens: 1234,
                outputTokens: 200,
                costMicros: 25000,
                elapsedMs: 2500,
              ),
              summaryText: '↑ 1.2k ↓ 200',
              reduceMotionOverride: true,
            ),
          ],
        ),
        size: const Size(800, 600),
        settle: true,
      );

      siblingFocus.requestFocus();
      await tester.pump();
      expect(siblingFocus.hasFocus, isTrue);

      final mouse = await createMouseAtOrigin(tester);
      await mouse.moveTo(tester.getCenter(find.byType(UsageDetailsPill)));
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pump();
      expect(find.text('test-chat-model'), findsOneWidget);
      expect(siblingFocus.hasFocus, isTrue);

      await mouse.moveTo(tester.getCenter(find.text('test-chat-model')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('test-chat-model'), findsOneWidget);

      await mouse.moveTo(Offset.zero);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('test-chat-model'), findsNothing);

      await mouse.moveTo(tester.getCenter(find.byType(UsageDetailsPill)));
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pump();
      expect(find.text('test-chat-model'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('test-chat-model'), findsNothing);
      expect(siblingFocus.hasFocus, isTrue);

      await tester.tap(find.byType(UsageDetailsPill));
      await tester.pump();
      expect(find.text('test-chat-model'), findsOneWidget);
      expect(siblingFocus.hasFocus, isFalse);
    },
  );

  testWidgets('ContextGaugeRing shows cost, files, MCP drill-down, Esc fade', (
    tester,
  ) async {
    final l10n = await pumpFresh(
      tester,
      const Align(
        alignment: AlignmentDirectional.bottomCenter,
        child: ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: [
              EngineContextCategory(kind: 'system_prompt', tokens: 120),
              EngineContextCategory(kind: 'messages', tokens: 480, count: 4),
            ],
            totalSent: 600,
          ),
          limitTokens: 128000,
          sessionSpendMicros: 50000,
          uploadedFilesCount: 2,
        ),
      ),
    );
    await tester.tap(find.byType(ContextGaugeRing));
    await pumpFrames(tester);
    expect(
      find.textContaining(
        l10n.t(L10nKey.chatContextSessionCost, {'cost': r'$0.05'}),
      ),
      findsOneWidget,
    );
    expect(
      find.text(l10n.t(L10nKey.chatContextFiles, {'count': 2})),
      findsOneWidget,
    );

    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineContextBreakdown>(
        'contextBreakdown',
        (_) => kSampleContextBreakdown,
      );
    await seedConversation(gw, title: 'Busy', messages: 1);
    await withShell(tester, gw: gw, (shell) async {
      await tester.tap(find.byType(ContextGaugeRing));
      await tester.pumpAndSettle();
      for (final txt in [
        shell.t(L10nKey.chatContextPercentUsed, {'percent': '50'}),
        shell.t(L10nKey.chatContextPercent, {'percent': '40'}),
        shell.t(L10nKey.chatContextCatReserve),
        shell.t(L10nKey.chatContextNotSent),
        shell.t(L10nKey.chatContextCatFree),
      ]) {
        expect(find.text(txt), findsOneWidget);
      }
      await tester.tap(
        find.text(shell.t(L10nKey.chatContextCatMcpTools, {'count': 6})),
      );
      await tester.pumpAndSettle();
      expect(find.text('Files server'), findsOneWidget);
      expect(
        find.text(shell.t(L10nKey.chatContextToolOnDemand, {'name': 'stat'})),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Files server'), findsNothing);
      expect(find.text(shell.t(L10nKey.chatContextNotSent)), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.text(shell.t(L10nKey.chatContextTitle)), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text(shell.t(L10nKey.chatContextTitle)), findsNothing);
    });
  });

  test(
    'conversation gauge tracks core estimate across thread switches',
    () async {
      final (ctrl, gw, _) = await bootGalleryController();
      await pumpEventQueue();
      final tid = ctrl.activeThread!.id;
      final expected = await gw.contextBreakdown(
        tid,
        ctrl.visibleBranchNodes.last.id,
      );
      expect(expected.totalSent, greaterThan(0));
      expect(ctrl.contextBreakdown.value, expected);

      final other = ctrl.threads.firstWhere((t) => t.id != tid).id;
      await ctrl.selectThread(other);
      await pumpEventQueue();
      final leaf = ctrl.visibleBranchNodes.lastOrNull?.id;
      expect(
        ctrl.contextBreakdown.value,
        leaf == null
            ? EngineContextBreakdown.empty
            : await gw.contextBreakdown(other, leaf),
      );
      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets('usage by purpose lists active slots across layouts/RTL', (
    tester,
  ) async {
    for (final (layout, scale, locale) in const [
      (ShellLayout.desktop, 1.0, 'en'),
      (ShellLayout.phone, 2.0, 'en'),
      (ShellLayout.phone, 1.0, 'ar'),
    ]) {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EnginePurposeUsage>>(
          'getWalletUsageByPurpose',
          (_) => kSamplePurposeUsage,
        );
      await withShell(
        tester,
        layout: layout,
        scale: scale,
        locale: locale,
        gw: gw,
        (s) async {
          await s.controller.updateSettings(
            s.controller.settings.copyWith(locale: locale),
            quiet: true,
          );
          if (layout == ShellLayout.phone) {
            s.controller.openSettings();
            await tester.pumpAndSettle();
            await tester.tap(find.text(s.t(L10nKey.settingsTabDefaultModels)));
            await tester.pumpAndSettle();
          } else {
            s.controller.openSettings(SettingsTab.defaultModels);
            await tester.pumpAndSettle();
          }
          final sec = find.byType(UsageByPurposeSection);
          await scrollSettingsTo(tester, sec);
          expect(tester.takeException(), isNull);
          for (final k in const [
            L10nKey.settingsDefaultModelsUsageHeading,
            L10nKey.settingsDefaultModelsUsageChat,
            L10nKey.settingsDefaultModelsUsageTitle,
          ]) {
            expect(
              find.descendant(of: sec, matching: find.text(s.t(k))),
              findsOneWidget,
            );
          }
          expect(
            find.descendant(
              of: sec,
              matching: find.text(s.t(L10nKey.settingsDefaultModelsUsageVoice)),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: sec,
              matching: find.textContaining(r'$0.84', findRichText: true),
            ),
            findsOneWidget,
          );
        },
      );
    }
  });

  testWidgets('empty usage hides; Studio and Turn details show grounding', (
    tester,
  ) async {
    await withShell(tester, (s) async {
      s.controller.openSettings();
      await tester.pumpAndSettle();
      expect(
        find.text(s.t(L10nKey.settingsDefaultModelsUsageHeading)),
        findsNothing,
      );
    });
    final (s, reply) = await _chatWithSources(tester);
    s.controller.toggleStudioPane();
    await tester.pumpAndSettle();
    for (final txt in const [
      'Hourly forecast',
      'weather.example',
      'Rain from 12:00',
    ]) {
      expect(find.text(txt), findsOneWidget);
    }
    expect(find.text(s.t(L10nKey.studioSourcesEmpty)), findsNothing);
    if (Platform.isWindows) {
      final links = _mockBrowser(tester, opens: true);
      await tester.tap(find.bySemanticsLabel(s.t(L10nKey.chatSourceOpen)));
      await tester.pumpAndSettle();
      expect(links, ['https://weather.example/today']);
      expect(find.text(s.t(L10nKey.chatSourceOpenFailed)), findsNothing);
    }
    s.controller.openTurnDetails(reply);
    await tester.pumpAndSettle();
    expect(find.text('Hourly forecast'), findsWidgets);
    if (Platform.isWindows) {
      _mockBrowser(tester, opens: false);
      await tester.tap(find.bySemanticsLabel(s.t(L10nKey.chatSourceOpen)).last);
      await tester.pumpAndSettle();
      expect(find.text(s.t(L10nKey.chatSourceOpenFailed)), findsOneWidget);
    }
    s.gateway.emit(
      const DiagnosticRaisedEvent(
        key: 'diag.provider.request_healed',
        detailCode: 'heal_drop_reasoning',
      ),
    );
    await tester.pump();
    var opened = '';
    await pumpFresh(
      tester,
      buildHealAndSourcesColumn(s.controller, (u) => opened = u),
      withOverlay: false,
      settle: true,
    );
    expect(find.text(s.t(L10nKey.noticeHealDropReasoning)), findsOneWidget);
    await tester.tap(find.text('1 Source'));
    await tester.pumpAndSettle();
    expect(find.text('Protocol Spec'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(s.t(L10nKey.chatSourceOpen)));
    await tester.pump();
    expect(opened, 'https://example.org/spec');
    await s.dispose();
  });

  testWidgets(
    'ComposerNotice renders specific localized text for every user-visible heal code',
    (tester) async {
      final (s, _) = await _chatWithSources(tester);
      final generic = s.l10n.tRawKey('diag.provider.request_healed');
      const expectedByCode = <String, L10nKey>{
        'heal_strip_thought_signatures':
            L10nKey.noticeHealStripThoughtSignatures,
        'heal_strip_reply_prefill': L10nKey.noticeHealStripReplyPrefill,
        'heal_strip_prompt_cache_control':
            L10nKey.noticeHealStripPromptCacheControl,
        'heal_strip_include': L10nKey.noticeHealStripInclude,
        'heal_fallback_input_file': L10nKey.noticeHealInputFileFallback,
        'heal_strip_adaptive_thinking': L10nKey.noticeHealStripAdaptiveThinking,
        'heal_strip_builtin_tools': L10nKey.noticeHealDropTools,
        'heal_strip_sampling_params': L10nKey.noticeHealStripSampling,
        'heal_strip_service_tier': L10nKey.noticeHealStripServiceTier,
        'heal_drop_reasoning': L10nKey.noticeHealDropReasoning,
        'heal_drop_reasoning_once': L10nKey.noticeHealDropReasoning,
        'heal_drop_server_chain': L10nKey.noticeHealDropServerChain,
        'heal_fallback_input_file;provider=openai':
            L10nKey.noticeHealInputFileFallback,
      };
      for (final entry in expectedByCode.entries) {
        s.gateway.emit(
          DiagnosticRaisedEvent(
            key: 'diag.provider.request_healed',
            detailCode: entry.key,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(s.t(entry.value)), findsOneWidget);
        expect(find.text(generic), findsNothing);
      }
      s.gateway.emit(
        const DiagnosticRaisedEvent(
          key: 'diag.provider.request_healed',
          detailCode: 'heal_unknown_future_code',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(generic), findsOneWidget);
      await s.dispose();
    },
  );

  testWidgets(
    'ContextGaugeRing popover scales on desktop 200% and stacks cleanly on 360dp phone 200%',
    (tester) async {
      Future<BistreLocalizationController> openAt(
        Size size,
        double scale,
      ) async {
        final l10n = await pumpFresh(
          tester,
          Align(
            alignment: AlignmentDirectional.bottomEnd,
            child: ContextGaugeRing(
              usage: kSampleContextBreakdown,
              limitTokens: 100000,
              sessionSpendMicros: 4600,
              onOpenPrices: () {},
            ),
          ),
          size: size,
          textScale: scale,
        );
        await tester.tap(find.byType(ContextGaugeRing));
        await tester.pumpAndSettle();
        return l10n;
      }

      // Desktop 100%: keeps 360 px width and single-line tabular rows.
      var l10n = await openAt(const Size(1280, 800), 1.0);
      final surface100 = tester.getRect(find.byType(FolioSurface));
      expect(surface100.width, closeTo(360, 0.5));
      final msg100 = tester.getRect(
        find.text(l10n.t(L10nKey.chatContextCatMessages, {'count': 12})),
      );
      final tok100 = tester.getRect(
        find.text(
          l10n.t(L10nKey.chatContextTokens, {
            'tokens': l10n.compactCount(39800),
          }),
        ),
      );
      expect(tok100.left, greaterThan(msg100.left));
      expect(tok100.top, lessThan(msg100.bottom));

      // Desktop 200%: widens to 1.6x (576 px) and keeps rows inline without clipping.
      l10n = await openAt(const Size(1280, 800), 2.0);
      final surface200 = tester.getRect(find.byType(FolioSurface));
      expect(surface200.width, closeTo(576, 0.5));
      final reserve200 = tester.getRect(
        find.text(l10n.t(L10nKey.chatContextCatReserve)),
      );
      final tok200 = tester.getRect(
        find.text(l10n.t(L10nKey.chatContextTokens, {'tokens': '15k'})),
      );
      expect(tok200.left, greaterThan(reserve200.left));
      expect(tester.takeException(), isNull);

      // Phone 360 dp at 200%: clamps to 336 px, stacks rows uniformly, and drills into MCP cleanly.
      l10n = await openAt(const Size(360, 740), 2.0);
      final surfacePhone = tester.getRect(find.byType(FolioSurface));
      expect(surfacePhone.width, closeTo(336, 0.5));
      final reservePhone = tester.getRect(
        find.text(l10n.t(L10nKey.chatContextCatReserve)),
      );
      final tokPhone = tester.getRect(
        find.text(l10n.t(L10nKey.chatContextTokens, {'tokens': '15k'})),
      );
      expect(tokPhone.top, greaterThanOrEqualTo(reservePhone.bottom - 1));
      await tester.tap(
        find.text(l10n.t(L10nKey.chatContextCatMcpTools, {'count': 6})),
      );
      await tester.pumpAndSettle();
      expect(find.text('Files server'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Files server'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'ContextBreakdownPanel exposes tap and focus semantics on MCP rows only',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final l10n = await pumpFresh(
        tester,
        ContextBreakdownPanel(
          breakdown: kSampleContextBreakdown,
          limitTokens: 100000,
          sessionSpendMicros: 4600,
          uploadedFilesCount: 0,
          onClose: () {},
        ),
      );
      String rowLabel(L10nKey key, int count, int tokens, [String? pct]) =>
          l10n.t(L10nKey.chatContextRowSemantics, {
            'label': l10n.t(key, {'count': count}),
            'tokens': l10n.t(L10nKey.chatContextTokens, {
              'tokens': l10n.compactCount(tokens),
            }),
            'percent': pct == null
                ? l10n.t(L10nKey.chatContextNoPercent)
                : l10n.t(L10nKey.chatContextPercent, {'percent': pct}),
          });
      for (final label in [
        rowLabel(L10nKey.chatContextCatMcpTools, 6, 2000, '2'),
        rowLabel(L10nKey.chatContextCatDeferredMcpTools, 4, 3000),
      ]) {
        expect(
          tester.getSemantics(find.bySemanticsLabel(label)),
          matchesSemantics(
            label: label,
            isButton: true,
            isEnabled: true,
            hasEnabledState: true,
            isFocusable: true,
            hasFocusAction: true,
            hasTapAction: true,
          ),
        );
      }
      final msg = rowLabel(L10nKey.chatContextCatMessages, 12, 39800, '40');
      expect(
        tester.getSemantics(find.bySemanticsLabel(msg)),
        matchesSemantics(label: msg),
      );
      semantics.dispose();
    },
  );

  registerReadingPrimitivesTests();
}
