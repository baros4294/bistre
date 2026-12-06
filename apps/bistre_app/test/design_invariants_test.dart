import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/bistre_controls.dart';
import 'package:bistre_app/design/bistre_icons.dart';
import 'package:bistre_app/design/bistre_theme.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/features/shell/model_picker_popover.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

void main() {
  testWidgets(
    'deleting a chat preserves Settings > Default Models instead of falling back to provider name',
    (tester) async {
      final gw = FakeEngineGateway();
      gw.replaceSeeds(
        providers: const <EngineProvider>[
          EngineProvider(
            id: 'zai',
            name: 'zAI',
            dialect: 'openai',
            baseUrl: 'https://api.example.invalid/v1',
            defaultModel: '',
            keyHint: '••••1234',
            hasApiKey: true,
            isEnabled: true,
            isBuiltin: false,
            useServerStateCache: false,
            iconSlug: 'gemini',
            createdAtMs: 1,
            updatedAtMs: 1,
          ),
        ],
        assistants: const <EngineAssistant>[
          EngineAssistant(
            id: 'default_assistant',
            name: 'Default',
            roleSubtitle: '',
            systemPrompt: '',
            defaultMode: 'chat',
            badgeCode: 'DF',
            isBuiltin: true,
            createdAtMs: 1,
          ),
        ],
        threads: const <EngineThread>[],
        nodes: const <EngineNode>[],
        settings: const EngineSettings(activeProviderId: 'zai'),
      );
      await gw.setKvMeta(
        'settings.default_models',
        jsonEncode(<String, Object?>{
          'globalProviderId': 'zai',
          'globalModelId': 'alpha-pro',
        }),
      );

      final app = await ShellHarness.pump(tester, gateway: gw);
      // Wait for post-boot KV prefs hydration to apply Default Models.
      await tester.pumpAndSettle();

      expect(app.controller.activeProvider?.id, 'zai');
      expect(app.controller.activeModelId, 'alpha-pro');
      expect(app.controller.activeProviderModelDisplay, 'alpha-pro');

      final firstId = app.controller.activeThread!.id;
      await app.controller.deleteThread(firstId);
      await tester.pumpAndSettle();

      expect(app.controller.activeProvider?.id, 'zai');
      expect(app.controller.activeModelId, 'alpha-pro');
      expect(app.controller.activeProviderModelDisplay, 'alpha-pro');
      // Drain the 8 s undo-delete toast and delete commit timers cleanly.
      await tester.pump(const Duration(seconds: 9));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'ModelPickerPopover vertically centers single-line model label with LabIcon within 1.5 px',
    (tester) async {
      final app = await ShellHarness.pump(tester);
      final link = LayerLink();

      await tester.pumpWidget(
        BistreLocalizations(
          controller: app.l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (context) => Stack(
                      children: [
                        CompositedTransformTarget(
                          link: link,
                          child: const SizedBox(width: 240, height: 40),
                        ),
                        ModelPickerPopover(
                          controller: app.controller,
                          link: link,
                          onDismiss: () {},
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final modelText = find.text('gpt-4.1').first;
      expect(modelText, findsOneWidget);
      final rowFinder = find.ancestor(
        of: modelText,
        matching: find.byType(Row),
      );
      final iconFinder = find.descendant(
        of: rowFinder.first,
        matching: find.byType(LabIcon),
      );
      expect(iconFinder, findsOneWidget);

      final iconCenterY = tester.getCenter(iconFinder).dy;
      final textCenterY = tester.getCenter(modelText).dy;
      expect(
        (iconCenterY - textCenterY).abs(),
        lessThanOrEqualTo(1.5),
        reason:
            'LabIcon ($iconCenterY) and model label ($textCenterY) must be optically aligned',
      );
    },
  );

  testWidgets(
    'Studio Overview renders Goals, Background Tasks (with See all + Stop), and Subagents live',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final app = await ShellHarness.pump(tester, gateway: gw);
      final tid = app.controller.activeThread!.id;

      // Seed 4 background tasks (3 older completed, then 1 newest running) and 2 subagents.
      for (var i = 4; i >= 2; i--) {
        gw.seedBackgroundTask(
          EngineBackgroundTask(
            id: 'bg-$i',
            threadId: tid,
            label: 'Completed check $i',
            command: 'echo ok $i',
            status: 'completed',
            exitCode: 0,
            startedAtMs: 90 - i,
            finishedAtMs: 95 - i,
          ),
        );
      }
      gw.seedBackgroundTask(
        EngineBackgroundTask(
          id: 'bg-1',
          threadId: tid,
          label: 'Run verification suite',
          command: 'cargo nextest run',
          status: 'running',
          outputTail: 'Running 42 tests...',
          startedAtMs: 100,
        ),
      );
      gw.seedAgentRun(
        threadId: tid,
        status: 'running',
        parentRunId: 'run-parent',
        partialThinkingBuffer: 'Audit storage layer',
        partialTextBuffer: 'Checked WAL pool concurrency',
      );
      gw.seedAgentRun(
        threadId: tid,
        status: 'completed',
        parentRunId: 'run-parent',
        partialThinkingBuffer: 'Inspect FFI bridge',
        partialTextBuffer: 'Verified DTO mapping',
      );

      await app.controller.setThreadGoal('Ship reactive tasks and studio view');
      await app.controller.refreshBackgroundTasks();
      gw.emit(RunStateChangedEvent(threadId: tid, payloadJson: '{}'));
      app.controller.setStudioTab(StudioTab.runs);
      await tester.pumpAndSettle();

      expect(find.text(app.t(L10nKey.studioSectionGoals)), findsOneWidget);
      expect(find.text(app.t(L10nKey.studioSectionBgTasks)), findsOneWidget);
      expect(find.text(app.t(L10nKey.studioSectionSubagents)), findsOneWidget);
      expect(find.text('Run verification suite'), findsOneWidget);
      expect(find.text('Audit storage layer'), findsOneWidget);

      // Collapsed to top 3 background tasks with See all button.
      expect(find.text('Completed check 4'), findsNothing);
      await tester.tap(find.text(app.t(L10nKey.studioBgTasksSeeAll)));
      await tester.pumpAndSettle();
      expect(find.text('Completed check 4'), findsOneWidget);

      // Live GoalUpdatedEvent flips goal status without waiting for RunFinished.
      gw.emit(
        GoalUpdatedEvent(
          threadId: tid,
          objective: 'Ship reactive tasks and studio view',
          status: 'waiting_tasks',
          completed: false,
          summary: '',
          verification: '',
          checkCount: 1,
          maxChecks: 3,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(app.t(L10nKey.studioGoalStatusWaitingForTasks)),
        findsWidgets,
      );

      // Stop button terminates the running background task through the gateway.
      await tester.tap(find.text(app.t(L10nKey.studioBgTasksStop)));
      await tester.pumpAndSettle();
      expect(gw.callsTo('killBackgroundTask'), hasLength(1));
      expect(
        app.controller.backgroundTasks.firstWhere((t) => t.id == 'bg-1').status,
        'killed',
      );
      // Drain the toast timer created by setThreadGoal.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'BistreIconButton uses direct alpha tinting with zero Opacity saveLayer',
    (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Center(
              child: BistreIconButton(
                icon: BistreUiIcon.settings,
                semanticsLabel: 'Settings',
                onPressed: null,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(BistreIconButton),
          matching: find.byType(Opacity),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'BistreSegmentedControl fits narrow phone, 200% text, and RTL without overflow',
    (tester) async {
      for (final (width, scale, dir) in <(double, double, TextDirection)>[
        (340, 1.0, TextDirection.ltr),
        (340, 2.0, TextDirection.ltr),
        (340, 1.5, TextDirection.rtl),
      ]) {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: Size(width, 600),
              textScaler: TextScaler.linear(scale),
            ),
            child: Directionality(
              textDirection: dir,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Align(
                  alignment: AlignmentDirectional.topStart,
                  child: SizedBox(
                    width: width - 32,
                    child: BistreSegmentedControl<String>(
                      selected: 'balanced',
                      onSelected: (_) {},
                      options: const <BistreSegmentedOption<String>>[
                        BistreSegmentedOption(value: 'none', label: 'No tools'),
                        BistreSegmentedOption(value: 'ask', label: 'Ask'),
                        BistreSegmentedOption(
                          value: 'balanced',
                          label: 'Balanced',
                        ),
                        BistreSegmentedOption(value: 'all', label: 'Allow all'),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    },
  );
}
