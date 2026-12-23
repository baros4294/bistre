import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_chunk_controller.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/timeline/tool_args_cache.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/agent/app_skills_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import 'prompt_library_guards_test_cases.dart';
import 'slash_dispatch_and_fork_test_cases.dart';

const EngineSkillStateEntry _enabledSkill = EngineSkillStateEntry(
  slug: 'code-review',
  name: 'Code Review',
  description: 'Reviews pull requests carefully',
  source: 'app',
  enabledGlobal: true,
  effectiveEnabled: true,
  loaded: true,
  notSent: false,
  readOnly: false,
  disableModelInvocation: false,
);

const EngineSkillStateEntry _notSentSkill = EngineSkillStateEntry(
  slug: 'release-notes',
  name: 'Release Notes',
  description: 'Manual release summary',
  source: 'app',
  enabledGlobal: true,
  effectiveEnabled: true,
  loaded: false,
  notSent: true,
  readOnly: false,
  disableModelInvocation: true,
);

const EngineSkillStateEntry _disabledSkill = EngineSkillStateEntry(
  slug: 'sql-tune',
  name: 'SQL Tune',
  description: 'Disabled skill',
  source: 'app',
  enabledGlobal: false,
  effectiveEnabled: false,
  loaded: false,
  notSent: false,
  readOnly: false,
  disableModelInvocation: false,
);

void main() {
  testWidgets(
    'ContextBreakdownPanel renders skills, memory, rules, cache hit, and not-sent skills',
    (t) async {
      const breakdown = EngineContextBreakdown(
        categories: [
          EngineContextCategory(kind: 'skills_index', tokens: 320, count: 3),
          EngineContextCategory(kind: 'loaded_skills', tokens: 640, count: 1),
          EngineContextCategory(kind: 'saved_memory', tokens: 210, count: 2),
          EngineContextCategory(kind: 'workspace_rules', tokens: 480, count: 1),
        ],
        totalSent: 1650,
        limitTokens: 128000,
        promptCacheHitPct: 84,
      );

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(
          child: ContextBreakdownPanel(
            breakdown: breakdown,
            limitTokens: 128000,
            sessionSpendMicros: 125000,
            uploadedFilesCount: 0,
            skillsState: const [_enabledSkill, _notSentSkill],
            onClose: () {},
          ),
        ),
        size: const Size(420, 760),
      );
      await pumpFrames(t, 4);

      expect(
        find.text(l10n.t(L10nKey.chatContextCatSkillsIndex, {'count': 3})),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.chatContextCatLoadedSkills, {'count': 1})),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.chatContextCatSavedMemory, {'count': 2})),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.chatContextCatWorkspaceRules, {'count': 1})),
        findsOneWidget,
      );
      expect(find.textContaining('84%'), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.chatContextNotSentSkills, {'count': 1})),
        findsOneWidget,
      );
      expect(find.textContaining('Release Notes'), findsOneWidget);
    },
  );

  testWidgets(
    'AppSkillsSection toggles skill enablement and ContextStateInvalidatedEvent refreshes skills',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Skills', updatedAtMs: 1000);
      var skillsState = <EngineSkillStateEntry>[
        _enabledSkill,
        _notSentSkill,
        _disabledSkill,
      ];
      gw.on<List<EngineSkillIndex>>(
        'listAppSkills',
        (_) => const [
          EngineSkillIndex(
            name: 'Code Review',
            description: 'Reviews pull requests carefully',
            path: '/skills/code-review/SKILL.md',
          ),
          EngineSkillIndex(
            name: 'SQL Tune',
            description: 'Disabled skill',
            path: '/skills/sql-tune/SKILL.md',
          ),
        ],
      );
      gw.on<List<EngineSkillStateEntry>>('listSkillsState', (_) => skillsState);
      gw.on<EngineSkillStateEntry>('setSkillEnabled', (c) {
        final slug = c.named['slug']! as String;
        final enabled = c.named['enabled']! as bool;
        final updated = EngineSkillStateEntry(
          slug: slug,
          name: slug == 'code-review' ? 'Code Review' : slug,
          description: 'Updated',
          source: 'app',
          enabledGlobal: enabled,
          effectiveEnabled: enabled,
          loaded: false,
          notSent: false,
          readOnly: false,
          disableModelInvocation: false,
        );
        skillsState = [
          for (final s in skillsState) s.slug == slug ? updated : s,
        ];
        return updated;
      });

      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      addTearDown(ctrl.dispose);
      await ctrl.bootstrap('memory');
      await ctrl.ensureLibraryLoaded();
      await ctrl.refreshMemorySkillsAndCron();

      expect(ctrl.catalog.isSkillEnabled('Code Review'), isTrue);
      expect(ctrl.catalog.isSkillEnabled('SQL Tune'), isFalse);

      await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) =>
              SingleChildScrollView(child: AppSkillsSection(controller: ctrl)),
        ),
        size: const Size(640, 760),
      );
      await pumpFrames(t, 4);

      final switches = find.byType(BistreSwitch);
      expect(switches, findsWidgets);
      await t.tap(switches.first);
      await pumpFrames(t, 4);

      final toggleCalls = gw.callsTo('setSkillEnabled');
      expect(toggleCalls.length, 1);
      expect(toggleCalls.single.named['slug'], 'code-review');
      expect(toggleCalls.single.named['enabled'], isFalse);

      final beforeCount = gw.callsTo('listSkillsState').length;
      gw.emit(const ContextStateInvalidatedEvent(domain: 'skills'));
      await pumpFrames(t, 6);
      expect(gw.callsTo('listSkillsState').length, greaterThan(beforeCount));
    },
  );

  test('CodeChunkController validates rope identity and bounds on sync', () {
    final longBlockA = List.generate(40, (i) => 'a_line_$i').join('\n') + '\n';
    final longBlockB = List.generate(40, (i) => 'b_line_$i').join('\n') + '\n';
    final ropeA = (ChunkedTextAccumulator()..append(longBlockA)).snapshot();
    final ropeB = (ChunkedTextAccumulator()..append(longBlockB)).snapshot();
    final chunkCtrl = CodeChunkController();

    chunkCtrl.syncFromRope(
      ropeA,
      0,
      ropeA.length,
      BistreThemeData.warmSepia,
      false,
      language: 'dart',
      isOpen: false,
    );
    final ver1 = chunkCtrl.completedVersion;
    expect(chunkCtrl.completedChunks, isNotEmpty);

    chunkCtrl.syncFromRope(
      ropeB,
      0,
      ropeB.length,
      BistreThemeData.warmSepia,
      false,
      language: 'dart',
      isOpen: false,
    );
    expect(chunkCtrl.completedVersion, greaterThan(ver1));
  });

  test('CrashRecorder skips disk I/O for memory dataDir and tool args decode memoizes', () async {
    CrashRecorder.recordSync('memory', StateError('ignored'), null);
    expect(await CrashRecorder.peekCrashReport('memory'), isNull);
    await CrashRecorder.acknowledgeCrashReport('memory');

    final first = decodeToolArgsMapCached('{"path":"lib/main.dart","line":42}');
    final second = decodeToolArgsMapCached(
      '{"path":"lib/main.dart","line":42}',
    );
    expect(identical(first, second), isTrue);
    expect(first['path'], 'lib/main.dart');
  });

  testWidgets(
    'FolioAsyncPanel omits FadeTransition during refresh and keeps child vertical offset stable',
    (t) async {
      AsyncPanelState<String> state = const AsyncPanelState<String>.ready('ok');
      late StateSetter rebuild;
      await pumpThemed(
        t,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return FolioAsyncPanel<String>(
              state: state,
              reduceMotionOverride: true,
              emptyBuilder: (_) => const SizedBox.shrink(),
              builder: (_, data) =>
                  InkText(data, key: const ValueKey<String>('panel_body')),
            );
          },
        ),
        size: const Size(420, 320),
        settle: true,
      );
      final readyTop = t
          .getTopLeft(find.byKey(const ValueKey<String>('panel_body')))
          .dy;
      expect(find.byType(FadeTransition), findsNothing);

      rebuild(() => state = const AsyncPanelState<String>.refreshing('ok'));
      await t.pumpAndSettle();
      final refreshingTop = t
          .getTopLeft(find.byKey(const ValueKey<String>('panel_body')))
          .dy;
      expect(refreshingTop, readyTop);
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.byType(FadeTransition), findsNothing);
    },
  );

  testWidgets(
    'FolioSkeletonRows, FolioProgressBar, and UnifiedThinkingToolDrawer isolate repaints and scale skeleton heights at 200%',
    (t) async {
      await pumpThemed(
        t,
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const FolioSkeletonRows(rowCount: 2, reduceMotionOverride: true),
            const FolioProgressBar(progress: null, reduceMotionOverride: true),
            UnifiedThinkingToolDrawer(
              steps: const [],
              liveThinking: 'Checking layout',
              reduceMotionOverride: true,
              onCopyCode: (_) {},
            ),
          ],
        ),
        size: const Size(420, 480),
        settle: true,
      );
      final height1x = t.getSize(find.byType(FolioSkeletonRows)).height;
      expect(
        find.descendant(
          of: find.byType(FolioSkeletonRows),
          matching: find.byType(RepaintBoundary),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(FolioSkeletonRows),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(FolioProgressBar),
          matching: find.byType(RepaintBoundary),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(FolioProgressBar),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.descendant(
            of: find.byType(UnifiedThinkingToolDrawer),
            matching: find.byType(AnimatedRotation),
          ),
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
      );

      await pumpThemed(
        t,
        const FolioSkeletonRows(rowCount: 2, reduceMotionOverride: true),
        size: const Size(420, 480),
        textScale: 2.0,
        settle: true,
      );
      final height2x = t.getSize(find.byType(FolioSkeletonRows)).height;
      expect(height2x, greaterThan(height1x));
    },
  );

  testWidgets(
    'FolioFadeSlide defaults fade to false and audited callers plus ContextBreakdownPanel emit zero FadeTransition',
    (t) async {
      expect(const FolioFadeSlide(child: SizedBox()).fade, isFalse);
      const breakdown = EngineContextBreakdown(
        categories: [
          EngineContextCategory(kind: 'messages', tokens: 300, count: 1),
        ],
        totalSent: 300,
        limitTokens: 128000,
      );
      await pumpThemed(
        t,
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              JumpToLatestPill(
                visible: true,
                reduceMotionOverride: true,
                onPressed: () {},
              ),
              const FolioToastBanner(
                message: 'Saved',
                reduceMotionOverride: true,
              ),
              const HoverHint(message: 'Hint', child: InkText('Target')),
              ComposerTriggerMenu(
                title: 'Commands',
                items: const [
                  ComposerTriggerItem(
                    token: '/help',
                    label: '/help',
                    description: 'Help',
                    icon: BistreUiIcon.close,
                  ),
                ],
                selectedIndex: 0,
                reduceMotionOverride: true,
                onSelect: (_) {},
                onHoverIndex: (_) {},
              ),
              Builder(
                builder: (ctx) => buildDiagnosticBannerSurface(
                  BistreTheme.of(ctx),
                  BistreLocalizations.of(ctx),
                  dotColor: BistreThemeData.warmSepia.statusWarn,
                  message: 'Notice',
                  reduceMotionOverride: true,
                  onDismiss: () {},
                ),
              ),
              ContextBreakdownPanel(
                breakdown: breakdown,
                limitTokens: 128000,
                sessionSpendMicros: 0,
                uploadedFilesCount: 0,
                onClose: () {},
              ),
            ],
          ),
        ),
        size: const Size(480, 900),
        settle: true,
      );
      expect(find.byType(FadeTransition), findsNothing);
    },
  );

  registerPromptLibraryGuardsTests();
  registerSlashDispatchAndForkTests();
}
