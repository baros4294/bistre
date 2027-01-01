import 'dart:convert';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/record_bin_harness.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/settings/agent/app_skills_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

WalletSpendBreakdown _richSpendBreakdown() => const WalletSpendBreakdown(
  totalRequests: 5,
  totalInputTokens: 4200,
  totalOutputTokens: 1600,
  totalCostMicros: 125000,
  byModel: <WalletUsageBucket>[
    WalletUsageBucket(
      key: kTestChatModel,
      requests: 5,
      inputTokens: 4200,
      outputTokens: 1600,
      costMicros: 125000,
    ),
  ],
  byProvider: <WalletUsageBucket>[
    WalletUsageBucket(
      key: 'openai',
      requests: 5,
      inputTokens: 4200,
      outputTokens: 1600,
      costMicros: 125000,
    ),
  ],
  byPurpose: <WalletUsageBucket>[
    WalletUsageBucket(
      key: 'chat',
      requests: 3,
      inputTokens: 3000,
      outputTokens: 1200,
      costMicros: 100000,
    ),
    WalletUsageBucket(
      key: 'helper',
      requests: 2,
      inputTokens: 1200,
      outputTokens: 400,
      costMicros: 25000,
    ),
  ],
  byDay: <WalletDailyUsage>[
    WalletDailyUsage(
      dayUtc: '2026-12-30',
      requests: 2,
      inputTokens: 1800,
      outputTokens: 700,
      costMicros: 55000,
    ),
    WalletDailyUsage(
      dayUtc: '2026-12-31',
      requests: 3,
      inputTokens: 2400,
      outputTokens: 900,
      costMicros: 70000,
    ),
  ],
);

Uint8List _encodeSkillStateEntryWire({
  required String slug,
  required String name,
  required String description,
  required String source,
  required bool enabledGlobal,
  required bool? enabledThread,
  required bool effectiveEnabled,
  required bool notSent,
}) {
  final out = BytesBuilder(copy: false);
  void writeStr(String s) {
    final bytes = utf8.encode(s);
    final len = ByteData(4)..setUint32(0, bytes.length, Endian.little);
    out
      ..add(len.buffer.asUint8List())
      ..add(bytes);
  }

  writeStr(slug);
  writeStr(name);
  writeStr(description);
  writeStr(source);
  out
    ..addByte(enabledGlobal ? 1 : 0)
    ..addByte(switch (enabledThread) {
      null => 0,
      false => 1,
      true => 2,
    })
    ..addByte(effectiveEnabled ? 1 : 0)
    ..addByte(notSent ? 1 : 0);
  return out.toBytes();
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.mono.ensureLoaded();
  });

  testWidgets(
    'StudioBackgroundTasksSection loads full overflow log on demand and copies it',
    (tester) async {
      final clipboardWrites = mockClipboard(tester);
      const overflowTask = EngineBackgroundTask(
        id: 'bg-overflow',
        threadId: 't1',
        label: 'Run tests',
        command: 'cargo test',
        status: 'failed',
        exitCode: 1,
        outputTail: 'preview line 1\npreview line 2',
        outputOverflowPath: 'task_logs/bg-overflow.log',
        startedAtMs: 1000,
        finishedAtMs: 4500,
      );
      const shortTask = EngineBackgroundTask(
        id: 'bg-short',
        threadId: 't1',
        label: 'Quick echo',
        command: 'echo ok',
        status: 'completed',
        exitCode: 0,
        outputTail: 'ok',
        startedAtMs: 1000,
        finishedAtMs: 1200,
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineBackgroundTask>>(
          'listBackgroundTasks',
          (_) => const <EngineBackgroundTask>[overflowTask, shortTask],
        )
        ..on<EngineBackgroundTask?>(
          'getBackgroundTaskOutput',
          (_) => const EngineBackgroundTask(
            id: 'bg-overflow',
            threadId: 't1',
            label: 'Run tests',
            command: 'cargo test',
            status: 'failed',
            exitCode: 1,
            outputTail: 'FULL LOG LINE 1\nFULL LOG LINE 99',
            outputOverflowPath: 'task_logs/bg-overflow.log',
            startedAtMs: 1000,
            finishedAtMs: 4500,
          ),
        );
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      h.controller.settingsController.openStudioPane();
      await h.controller.sessionOpsController.refreshBackgroundTasks();
      await tester.pumpAndSettle();
      expect(gw.callsTo('getBackgroundTaskOutput'), isEmpty);

      await tester.tap(find.text('Run tests'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          const ValueKey<String>('studio_bg_task_full_log_bg-overflow'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('studio_bg_task_full_log_bg-short')),
        findsNothing,
      );
      expect(gw.callsTo('getBackgroundTaskOutput'), isEmpty);

      await tester.tap(
        find.byKey(
          const ValueKey<String>('studio_bg_task_full_log_bg-overflow'),
        ),
      );
      await tester.pumpAndSettle();
      expect(gw.callsTo('getBackgroundTaskOutput'), hasLength(1));
      expect(
        find.byKey(const Key('studio_bg_task_log_drawer')),
        findsOneWidget,
      );
      expect(find.text('FULL LOG LINE 1\nFULL LOG LINE 99'), findsOneWidget);

      await tester.tap(find.byKey(const Key('studio_bg_task_log_copy_btn')));
      await tester.pumpAndSettle();
      expect(clipboardWrites.last, 'FULL LOG LINE 1\nFULL LOG LINE 99');
    },
  );

  testWidgets(
    'WalletSpendBreakdownSection renders byPurpose and byDay alongside model and provider',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<WalletSpendBreakdown>(
          'walletSpendBreakdown',
          (_) => _richSpendBreakdown(),
        );
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.trust);
      await tester.pumpAndSettle();
      await scrollSettingsTo(
        tester,
        find.byKey(const Key('safety_spend_breakdown_section')),
      );

      expect(find.byKey(const Key('safety_spend_by_model')), findsOneWidget);
      expect(find.byKey(const Key('safety_spend_by_provider')), findsOneWidget);
      expect(find.byKey(const Key('safety_spend_by_purpose')), findsOneWidget);
      expect(find.byKey(const Key('safety_spend_by_day')), findsOneWidget);
      expect(find.text('Chat'), findsOneWidget);
      expect(find.text('Helper'), findsOneWidget);
      expect(find.text('2026-12-31'), findsOneWidget);
      expect(find.text('2026-12-30'), findsOneWidget);
    },
  );

  testWidgets(
    'Disabling a skill per-thread updates enabledInvokableSkills while keeping Settings global switch on',
    (tester) async {
      var threadEnabled = true;
      List<EngineSkillStateEntry> currentState() => <EngineSkillStateEntry>[
        EngineSkillStateEntry(
          slug: 'code-review',
          name: 'Code Review',
          description: 'Reviews diffs',
          source: 'markdown',
          enabledGlobal: true,
          enabledThread: threadEnabled,
          effectiveEnabled: threadEnabled,
          notSent: !threadEnabled,
        ),
      ];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineSkillStateEntry>>(
          'listSkillsState',
          (_) => currentState(),
        )
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'Code Review',
              description: 'Reviews diffs',
              path: '/skills/code-review/SKILL.md',
            ),
          ],
        )
        ..on<EngineSkillStateEntry>('setSkillEnabled', (c) {
          if (c.named['threadId'] != null) {
            threadEnabled = c.named['enabled']! as bool;
          }
          return currentState().first;
        });

      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.memoryCronController.refreshMemorySkillsAndCron();
      final activeTid = ctrl.activeThread!.id;

      expect(ctrl.catalog.isSkillEnabledGlobal('Code Review'), isTrue);
      expect(ctrl.catalog.isSkillEnabled('Code Review'), isTrue);
      expect(ctrl.catalog.enabledInvokableSkills, hasLength(1));

      await pumpFresh(
        tester,
        AnimatedBuilder(
          animation: ctrl,
          builder: (ctx, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox(
                width: 360,
                child: ContextBreakdownPanel(
                  breakdown: const EngineContextBreakdown(totalSent: 1200),
                  limitTokens: 128000,
                  sessionSpendMicros: 0,
                  uploadedFilesCount: 0,
                  reduceMotionOverride: true,
                  skillsState: ctrl.memoryCronController.skillsState,
                  onToggleSkill: (slug, enabled) =>
                      ctrl.memoryCronController.setSkillEnabled(
                        slug: slug,
                        enabled: enabled,
                        threadId: activeTid,
                      ),
                  onClose: () {},
                ),
              ),
              buildSkillEnableSwitch(
                ctrl,
                BistreLocalizations.of(ctx),
                'Code Review',
              ),
            ],
          ),
        ),
        size: const Size(600, 700),
        settle: true,
      );

      final threadSwitchFinder = find.byKey(
        const ValueKey<String>('context_skill_toggle_code-review'),
      );
      expect(threadSwitchFinder, findsOneWidget);
      await tester.tap(threadSwitchFinder);
      await tester.pumpAndSettle();

      final calls = gw.callsTo('setSkillEnabled');
      expect(calls, hasLength(1));
      expect(calls.first.named['slug'], 'code-review');
      expect(calls.first.named['enabled'], isFalse);
      expect(calls.first.named['threadId'], activeTid);

      expect(ctrl.catalog.isSkillEnabledGlobal('Code Review'), isTrue);
      expect(ctrl.catalog.isSkillEnabled('Code Review'), isFalse);
      expect(ctrl.catalog.enabledInvokableSkills, isEmpty);

      final switches = tester
          .widgetList<BistreSwitch>(find.byType(BistreSwitch))
          .toList();
      expect(switches, hasLength(2));
      expect(switches[0].value, isFalse);
      expect(switches[1].value, isTrue);
    },
  );

  test(
    'decodeSkillStateEntryBin decodes wire format without removed policy bools',
    () {
      final bytes = _encodeSkillStateEntryWire(
        slug: 'code-review',
        name: 'Code Review',
        description: 'Checks diffs',
        source: 'markdown',
        enabledGlobal: true,
        enabledThread: false,
        effectiveEnabled: false,
        notSent: true,
      );
      final decoded = decodeSkillStateEntryBin(bytes);
      expect(decoded.slug, 'code-review');
      expect(decoded.name, 'Code Review');
      expect(decoded.description, 'Checks diffs');
      expect(decoded.source, 'markdown');
      expect(decoded.enabledGlobal, isTrue);
      expect(decoded.enabledThread, isFalse);
      expect(decoded.effectiveEnabled, isFalse);
      expect(decoded.notSent, isTrue);
    },
  );
}
