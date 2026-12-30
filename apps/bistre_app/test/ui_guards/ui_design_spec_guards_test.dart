import 'dart:io';
import 'dart:math' as math;

import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_diagnostic_banner.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/provider_presets.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/provider_presets_fixture.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

Directory _resolveRepoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    if (File('${dir.path}/crates/bistre-protocol/src/presets.rs')
        .existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError('Could not locate repo root from ${Directory.current.path}');
}

List<(String, bool, String)> _parseRustProviderPresets(String source) {
  final block = RegExp(
    r'pub const PROVIDER_PRESETS:\s*\[[^\]]+\]\s*=\s*\[(.*?)\];',
    dotAll: true,
  ).firstMatch(source);
  if (block == null) {
    throw StateError('PROVIDER_PRESETS block not found in presets.rs');
  }
  final entryRe = RegExp(
    r'ProviderPresetDescriptor\s*\{[^}]*name:\s*"([^"]+)"[^}]*requires_api_key:\s*(true|false)[^}]*icon_slug:\s*"([^"]+)"',
    dotAll: true,
  );
  return <(String, bool, String)>[
    for (final m in entryRe.allMatches(block.group(1)!))
      (m.group(1)!, m.group(2)! == 'true', m.group(3)!),
  ];
}

void main() {
  testWidgets(
    'Guard 1: action bar siblings share horizontal center alignment',
    (tester) async {
      await pumpFresh(
        tester,
        Center(
          child: bistreRow([
            BistreIconButton(
              key: const Key('guard1_btn_copy'),
              icon: BistreUiIcon.copy,
              semanticsLabel: 'Copy',
              onPressed: () {},
            ),
            EngravedButton(
              key: const Key('guard1_btn_action'),
              label: 'Inspect',
              onPressed: () {},
            ),
            BistreIconButton(
              key: const Key('guard1_btn_more'),
              icon: BistreUiIcon.search,
              semanticsLabel: 'Search',
              onPressed: () {},
            ),
          ], spacing: BistreSpacing.s8),
        ),
        size: const Size(800, 200),
        settle: true,
      );

      expectHorizontalCenterAlignment(tester, <Finder>[
        find.byKey(const Key('guard1_btn_copy')),
        find.byKey(const Key('guard1_btn_action')),
        find.byKey(const Key('guard1_btn_more')),
      ]);

      final harness = await ShellHarness.pump(tester);
      addTearDown(harness.dispose);
      expectHorizontalCenterAlignment(tester, <Finder>[
        find.byKey(const Key('composer_add_button')),
        find.byKey(const Key('composer_model_switcher')),
        find.byKey(const ValueKey('composer_send')),
      ]);

      final phoneHarness = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
      );
      addTearDown(phoneHarness.dispose);
      expectHorizontalCenterAlignment(tester, <Finder>[
        find.byKey(const Key('composer_add_button')),
        find.byKey(const Key('composer_model_switcher')),
        find.byKey(const ValueKey('composer_send')),
      ]);
    },
  );

  testWidgets('Guard 2: stacked column dropdown controls share <= 0.5 dp', (
    tester,
  ) async {
    const options = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(value: 'a', label: 'Alpha'),
      BistreDropdownOption<String>(value: 'b', label: 'Beta'),
    ];
    await pumpFresh(
      tester,
      Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s8,
            children: <Widget>[
              BistreDropdown<String>(
                key: const Key('guard2_dd_1'),
                selected: 'a',
                options: options,
                expand: true,
                semanticsLabel: 'First selector',
                onSelected: (_) {},
              ),
              BistreDropdown<String>(
                key: const Key('guard2_dd_2'),
                selected: 'b',
                options: options,
                expand: true,
                semanticsLabel: 'Second selector',
                onSelected: (_) {},
              ),
            ],
          ),
        ),
      ),
      size: const Size(800, 320),
      settle: true,
    );

    final dd1 = find.byKey(const Key('guard2_dd_1'));
    final dd2 = find.byKey(const Key('guard2_dd_2'));
    expectUniformColumnControls(
      tester,
      <Finder>[dd1, dd2],
      chevrons: <Finder>[
        find.descendant(of: dd1, matching: find.byType(VSyncDisclosureChevron)),
        find.descendant(of: dd2, matching: find.byType(VSyncDisclosureChevron)),
      ],
    );
  });

  testWidgets(
    'Guard 3: idle sidebar row has zero invisible hover-only trailing gap',
    (tester) async {
      const longTitle =
          'Refactor SQLite WAL actor checkpointing for deterministic zero-blocking reads 01';
      const thread = EngineThread(
        id: 't-guard-3',
        workspaceId: 'ws-guard',
        title: longTitle,
        mode: 'chat',
        createdAtMs: 1700000000000,
        updatedAtMs: 1700000000000,
      );

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 260,
            child: ThreadListTile(
              key: const Key('guard3_idle_tile'),
              thread: thread,
              runState: ThreadRunState.idle,
              isSelected: false,
              isConfirmingDelete: false,
              isGeneratingTitle: false,
              subtitle: null,
              onTap: () {},
              onTogglePin: () {},
              onRename: () {},
              onRegenerateTitle: () {},
              onRequestDelete: () {},
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final tileRect = tester.getRect(
        find.byKey(const Key('guard3_idle_tile')),
      );
      final titleRect = tester.getRect(find.text(longTitle));
      final trailingGap = tileRect.right - titleRect.right;
      expect(trailingGap, lessThanOrEqualTo(12.0));
      expect(trailingGap, greaterThanOrEqualTo(4.0));
    },
  );

  testWidgets(
    'Guard 4: prose_column <= 720 dp at 1440x900, interactive touch',
    (tester) async {
      await pumpFresh(
        tester,
        const ReadingColumn(
          child: SizedBox(
            key: Key('guard4_prose_column'),
            width: double.infinity,
            height: 48,
          ),
        ),
        size: const Size(1440, 900),
        settle: true,
      );
      final proseWidth = tester
          .getSize(find.byKey(const Key('guard4_prose_column')))
          .width;
      expect(proseWidth, lessThanOrEqualTo(720.0));

      final harness = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
      );
      addTearDown(harness.dispose);
      final buttons = find.byType(BistreIconButton);
      expect(buttons, findsWidgets);
      var minVisualDim = double.infinity;
      var minHitDim = double.infinity;
      for (final elem in buttons.evaluate()) {
        final box = elem.renderObject as RenderBox?;
        if (box == null || !box.hasSize || box.size.isEmpty) continue;
        final d = box.size.shortestSide;
        if (d < minVisualDim) minVisualDim = d;
        final expander = find.descendant(
          of: find.byElementPredicate((e) => identical(e, elem)),
          matching: find.byType(TapTargetExpander),
        );
        if (expander.evaluate().isNotEmpty) {
          final hitBox = expander.evaluate().first.renderObject as RenderBox?;
          if (hitBox != null && hitBox.hasSize) {
            final hd = hitBox.semanticBounds.shortestSide;
            if (hd < minHitDim) minHitDim = hd;
          }
        }
      }
      expect(minVisualDim, greaterThanOrEqualTo(24.0));
      expect(minHitDim, greaterThanOrEqualTo(44.0));
    },
  );

  test('Guard 5: static APCA Lc floors across all surfaces, critical-red', () {
    var minPrimaryLc = 108.0;
    var minSecondaryLc = 108.0;
    var minMutedLc = 108.0;
    var minStatusErrLc = 108.0;
    var minBorderControlLc = 108.0;
    var minHairlineLc = 108.0;
    var nonCriticalRedCount = 0;

    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final surfaces = <int>[
        t.bgCanvas.toARGB32(),
        t.bgSurface.toARGB32(),
        t.bgElevated.toARGB32(),
      ];
      for (final bg in surfaces) {
        final primaryLc = BistreContrast.apcaAbsLc(t.inkPrimary.toARGB32(), bg);
        final secondaryLc = BistreContrast.apcaAbsLc(
          t.inkSecondary.toARGB32(),
          bg,
        );
        final mutedLc = BistreContrast.apcaAbsLc(t.inkMuted.toARGB32(), bg);
        final statusErrLc = BistreContrast.apcaAbsLc(
          t.statusErr.toARGB32(),
          bg,
        );
        final borderControlLc = BistreContrast.apcaAbsLc(
          t.borderControl.toARGB32(),
          bg,
        );
        final compositedHairline = BistreContrast.alphaBlend(
          t.borderHairline.toARGB32(),
          bg,
        );
        final hairlineLc = BistreContrast.apcaAbsLc(compositedHairline, bg);
        if (primaryLc < minPrimaryLc) minPrimaryLc = primaryLc;
        if (secondaryLc < minSecondaryLc) minSecondaryLc = secondaryLc;
        if (mutedLc < minMutedLc) minMutedLc = mutedLc;
        if (statusErrLc < minStatusErrLc) minStatusErrLc = statusErrLc;
        if (borderControlLc < minBorderControlLc) {
          minBorderControlLc = borderControlLc;
        }
        if (hairlineLc < minHairlineLc) minHairlineLc = hairlineLc;
      }

      for (final color in <Color>[
        t.accentWax,
        t.accentBrass,
        t.bgCanvas,
        t.bgSurface,
        t.bgElevated,
        t.inkPrimary,
        t.inkSecondary,
        t.inkMuted,
        t.statusOk,
        t.statusWarn,
      ]) {
        final oklch = BistreOklch.fromArgb(color.toARGB32());
        if (oklch.h >= 10.0 && oklch.h <= 35.0 && oklch.c > 0.08) {
          nonCriticalRedCount++;
        }
      }
    }

    expect(minPrimaryLc, greaterThanOrEqualTo(75.0));
    expect(minSecondaryLc, greaterThanOrEqualTo(60.0));
    expect(minMutedLc, greaterThanOrEqualTo(45.0));
    expect(minStatusErrLc, greaterThanOrEqualTo(60.0));
    expect(minBorderControlLc, greaterThanOrEqualTo(15.0));
    expect(minHairlineLc, greaterThanOrEqualTo(15.0));
    expect(nonCriticalRedCount, 0);
  });

  testWidgets('Guard 6: allows colorized left-border blockquotes paired with', (
    tester,
  ) async {
    final theme = BistreThemePreset.presets.first.theme;
    await pumpFresh(
      tester,
      Column(
        key: const Key('guard6_bad_tree'),
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ClipRRect(
            borderRadius: BistreRadius.card,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(color: theme.accentBrass, width: 3),
                    ),
                  ),
                  child: const SizedBox(width: 120, height: 24),
                ),
              ],
            ),
          ),
          ClipRRect(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.statusWarn, width: 2.5),
                ),
              ),
              child: const SizedBox(width: 120, height: 24),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: theme.accentWax, width: 1.5),
              ),
            ),
            child: const SizedBox(width: 120, height: 24),
          ),
        ],
      ),
      size: const Size(400, 300),
      settle: true,
    );

    final badViolations = findStandaloneColorizedBlockquoteViolations(
      tester,
      find.byKey(const Key('guard6_bad_tree')),
    );
    expect(badViolations, hasLength(3));

    await pumpFresh(
      tester,
      Column(
        key: const Key('guard6_good_tree'),
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ClipRRect(
            borderRadius: BistreRadius.card,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgSurface,
                border: Border(
                  left: BorderSide(color: theme.accentBrass, width: 3),
                ),
              ),
              child: const SizedBox(width: 120, height: 24),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BistreRadius.card,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.statusWarn, width: 2.5),
                ),
              ),
              child: const SizedBox(width: 120, height: 24),
            ),
          ),
          const FolioSurface.callout(child: SizedBox(width: 120, height: 24)),
          DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: theme.borderHairline, width: 1.5),
              ),
            ),
            child: const SizedBox(width: 120, height: 24),
          ),
        ],
      ),
      size: const Size(400, 300),
      settle: true,
    );

    expectNoStandaloneColorizedBlockquoteBars(
      tester,
      find.byKey(const Key('guard6_good_tree')),
    );
  });

  testWidgets(
    'Guard 7: motion springs are critically damped, DisclosureReveal',
    (tester) async {
      for (final spring in <SpringDescription>[
        BistreMotion.pressScaleSpring,
        BistreMotion.hoverLiftSpring,
        BistreMotion.sliderThumbSpring,
        BistreMotion.segmentedPillSpring,
        BistreMotion.disclosureSpring,
        BistreMotion.toastPopSpring,
        BistreMotion.drawerSettleSpring,
      ]) {
        final criticalDamping = 2.0 * math.sqrt(spring.stiffness * spring.mass);
        expect(
          spring.damping,
          greaterThanOrEqualTo(criticalDamping - 1e-6),
          reason: 'All BistreMotion springs must be critically damped (zero bounce/overshoot).',
        );
      }

      expect(BistreMotion.open, greaterThan(Duration.zero));
      expect(BistreMotion.close, greaterThan(Duration.zero));
      expect(BistreMotion.accordion, greaterThan(Duration.zero));
      expect(BistreMotion.sidebar, greaterThan(Duration.zero));

      final smoothRoute = BistrePageRoute<void>(
        pageBuilder: (_) => const SizedBox.shrink(),
      );
      final reducedRoute = BistrePageRoute<void>(
        reduceMotion: true,
        pageBuilder: (_) => const SizedBox.shrink(),
      );
      expect(smoothRoute.transitionDuration, BistreMotion.open);
      expect(smoothRoute.reverseTransitionDuration, BistreMotion.close);
      expect(reducedRoute.transitionDuration, Duration.zero);
      expect(reducedRoute.reverseTransitionDuration, Duration.zero);

      late Duration openEnabled;
      late Duration openReduced;
      await pumpFresh(
        tester,
        Builder(
          builder: (context) {
            openEnabled = BistreMotion.openDuration(context);
            return MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Builder(
                builder: (reducedContext) {
                  openReduced = BistreMotion.openDuration(reducedContext);
                  return const SizedBox.shrink();
                },
              ),
            );
          },
        ),
        size: const Size(400, 200),
        settle: true,
      );
      expect(openEnabled, BistreMotion.open);
      expect(openReduced, Duration.zero);

      final openNotifier = ValueNotifier<bool>(false);
      addTearDown(openNotifier.dispose);

      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: ValueListenableBuilder<bool>(
            valueListenable: openNotifier,
            builder: (context, open, _) => DisclosureReveal(
              key: const Key('guard7_disclosure'),
              open: open,
              child: const SizedBox(width: 240, height: 120),
            ),
          ),
        ),
        size: const Size(400, 300),
        settle: true,
      );
      expect(
        tester.getSize(find.byKey(const Key('guard7_disclosure'))).height,
        0.0,
      );

      openNotifier.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      final midHeight = tester
          .getSize(find.byKey(const Key('guard7_disclosure')))
          .height;
      expect(midHeight, greaterThan(0.0));
      expect(midHeight, lessThan(120.0));

      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const Key('guard7_disclosure'))).height,
        closeTo(120.0, 0.5),
      );

      openNotifier.value = false;
      await tester.pumpAndSettle();

      await pumpFresh(
        tester,
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: ValueListenableBuilder<bool>(
              valueListenable: openNotifier,
              builder: (context, open, _) => DisclosureReveal(
                key: const Key('guard7_disclosure_reduced'),
                open: open,
                child: const SizedBox(width: 240, height: 120),
              ),
            ),
          ),
        ),
        size: const Size(400, 300),
        settle: true,
      );
      openNotifier.value = true;
      await tester.pump();
      expect(
        tester
            .getSize(find.byKey(const Key('guard7_disclosure_reduced')))
            .height,
        closeTo(120.0, 0.5),
      );
    },
  );

  testWidgets('Guard 8: BistreScrollBehavior is active, resolves zero-bounce', (
    tester,
  ) async {
    late ScrollBehavior activeBehavior;
    late ScrollPhysics activePhysics;

    await pumpFresh(
      tester,
      ScrollConfiguration(
        behavior: const BistreScrollBehavior(),
        child: Builder(
          builder: (context) {
            activeBehavior = ScrollConfiguration.of(context);
            activePhysics = activeBehavior.getScrollPhysics(context);
            return ListView(children: const <Widget>[SizedBox(height: 800)]);
          },
        ),
      ),
      size: const Size(800, 400),
      settle: true,
    );

    expect(activeBehavior, isA<BistreScrollBehavior>());
    expect(activePhysics, isA<BistreSmoothScrollPhysics>());
    expect(activePhysics, isNot(isA<BouncingScrollPhysics>()));
    expect(activePhysics.parent, isNot(isA<BouncingScrollPhysics>()));
  });

  testWidgets(
    'Guard 9: canonical provider preset catalog, picker allow exactly 4',
    (tester) async {
      final repoRoot = _resolveRepoRoot();
      final rustSource = File(
        '${repoRoot.path}/crates/bistre-protocol/src/presets.rs',
      ).readAsStringSync();
      final rustPresets = _parseRustProviderPresets(rustSource);
      final keyedCloud = rustPresets
          .where((p) => p.$2)
          .map((p) => p.$1)
          .toSet();
      final keyless = rustPresets.where((p) => !p.$2).map((p) => p.$1).toList();

      expect(keyedCloud, hasLength(4));
      expect(
        keyedCloud,
        containsAll(<String>[
          'OpenAI',
          'Google Gemini',
          'Anthropic',
          'OpenRouter',
        ]),
      );
      expect(keyless, const <String>['Custom']);

      final fixtureSummary = <(String, bool, String)>[
        for (final p in kTestProviderPresets)
          (p.name, p.requiresApiKey, p.iconSlug),
      ];
      expect(fixtureSummary, rustPresets);

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => SizedBox(
            width: 320,
            child: buildProviderPresetPicker(
              BistreLocalizations.of(context),
              kTestProviderPresets,
              selectedDialect: 'openai',
              selectedIconSlug: 'openai',
              onSelected: (_) {},
            ),
          ),
        ),
        size: const Size(480, 320),
        settle: true,
      );

      final picker = tester.widget<VerticalFuzzyPicker<EngineProviderPreset>>(
        find.byType(VerticalFuzzyPicker<EngineProviderPreset>),
      );
      expect(picker.items, kTestProviderPresets);
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('Custom'), findsOneWidget);
    },
  );

  testWidgets('Guard 10: touch viewport sidebar tile meets 44 dp min height', (
    tester,
  ) async {
    const thread = EngineThread(
      id: 't-guard-10',
      workspaceId: 'ws-guard',
      title: 'Touch viewport thread row',
      mode: 'chat',
      createdAtMs: 1700000000000,
      updatedAtMs: 1700000000000,
    );
    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(
          width: 280,
          child: ThreadListTile(
            key: const Key('guard10_touch_tile'),
            thread: thread,
            runState: ThreadRunState.idle,
            isSelected: true,
            isConfirmingDelete: false,
            isGeneratingTitle: false,
            subtitle: null,
            onTap: () {},
            onTogglePin: () {},
            onRename: () {},
            onRegenerateTitle: () {},
            onRequestDelete: () {},
          ),
        ),
      ),
      size: const Size(390, 844),
      settle: true,
    );
    final rect = tester.getRect(find.byKey(const Key('guard10_touch_tile')));
    expect(rect.height, greaterThanOrEqualTo(44.0));
  });

  testWidgets('Guard 11: branch compare pickers align cleanly', (tester) async {
    const frame = BranchCompareFrame(
      parentKey: 'p-1',
      activeIndex: 0,
      compareIndex: 1,
      siblings: <BranchSiblingSummary>[
        BranchSiblingSummary(
          id: 'n-a',
          index: 0,
          total: 2,
          role: 'assistant',
          modelId: 'gpt-4.1',
          preview: 'Primary WAL implementation',
          createdAtMs: 1700000000000,
          descendantCount: 1,
          tokenCount: 120,
          wordCount: 40,
          isActive: true,
          isCompared: false,
        ),
        BranchSiblingSummary(
          id: 'n-b',
          index: 1,
          total: 2,
          role: 'assistant',
          modelId: 'claude-3-7',
          preview: 'Alternative single-writer actor',
          createdAtMs: 1700000001000,
          descendantCount: 1,
          tokenCount: 135,
          wordCount: 45,
          isActive: false,
          isCompared: true,
        ),
      ],
      addedLines: 4,
      removedLines: 2,
      unchangedLines: 8,
      wordDelta: 5,
    );

    Widget buildHeader({required bool compact}) => BranchCompareHeader(
      frame: frame,
      activeIndex: 0,
      safeBase: 0,
      safeCompare: 1,
      viewMode: BranchCompareViewMode.diffHighlight,
      promoteTarget: 1,
      compact: compact,
      reduceMotionOverride: true,
      swapAnimation: kAlwaysCompleteAnimation,
      swapTurns: 0,
      isSwapTransition: false,
      onSelectBase: (_) {},
      onSelectCompare: (_) {},
      onSwap: () {},
      onSelectMode: (_) {},
      onPromote: (_) {},
      onClose: () {},
    );

    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(width: 390, child: buildHeader(compact: true)),
      ),
      size: const Size(390, 400),
      settle: true,
    );
    expectUniformColumnControls(tester, <Finder>[
      find.byKey(const ValueKey<String>('branch_compare_picker_a')),
      find.byKey(const ValueKey<String>('branch_compare_picker_b')),
    ]);

    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(width: 900, child: buildHeader(compact: false)),
      ),
      size: const Size(960, 240),
      settle: true,
    );
    final rectA = tester.getRect(
      find.byKey(const ValueKey<String>('branch_compare_picker_a')),
    );
    final rectB = tester.getRect(
      find.byKey(const ValueKey<String>('branch_compare_picker_b')),
    );
    expect((rectA.width - rectB.width).abs(), lessThanOrEqualTo(0.5));
    expect((rectA.center.dy - rectB.center.dy).abs(), lessThanOrEqualTo(1.5));
  });

  testWidgets('Guard 12: branch pager aligns siblings, supports arrow keys', (
    tester,
  ) async {
    int? stepped;
    await pumpFresh(
      tester,
      Center(
        child: Builder(
          builder: (context) => buildPassageBranchPager(
            BistreTheme.of(context),
            BistreLocalizations.of(context),
            index: 1,
            total: 3,
            onDelta: (d) => stepped = d,
            onOpenNavigator: () {},
            onToggleCompare: () {},
          ),
        ),
      ),
      size: const Size(480, 160),
      settle: true,
    );

    final counter = find.byKey(
      const ValueKey<String>('passage_branch_counter'),
    );
    final buttons = find.descendant(
      of: find.byKey(const ValueKey<String>('passage_branch_pager')),
      matching: find.byType(BistreIconButton),
    );
    expect(buttons, findsNWidgets(3));
    expectHorizontalCenterAlignment(tester, <Finder>[
      buttons.at(0),
      counter,
      buttons.at(1),
      buttons.at(2),
    ]);

    Focus.of(
      tester.element(
        find.descendant(of: counter, matching: find.byType(DecoratedBox)).first,
      ),
    ).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(stepped, 1);
  });

  testWidgets('Guard 13: disclosure chevrons align to trailing column edge', (
    tester,
  ) async {
    const todo = EngineTodoItemRecord(
      id: 'todo-1',
      threadId: 'thread-1',
      title: 'Inspect WAL checkpoint',
      status: 'in_progress',
      updatedAtMs: 1700000000000,
    );
    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s8,
            children: <Widget>[
              UnifiedThinkingToolDrawer(
                key: const Key('guard13_thinking_drawer'),
                steps: const <TurnTimelineStep>[
                  ThoughtTimelineStep(
                    id: 'th-1',
                    index: 0,
                    text: 'Checking WAL checkpoint invariants.',
                    durationMs: 2100,
                  ),
                ],
                totalDurationMs: 2100,
                reduceMotionOverride: true,
                onCopyCode: (_) {},
              ),
              const SharedTodoLedgerBar(
                key: Key('guard13_todo_ledger'),
                todos: <EngineTodoItemRecord>[todo],
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
      ),
      size: const Size(640, 320),
      settle: true,
    );

    final drawerRect = tester.getRect(
      find.byKey(const Key('guard13_thinking_drawer')),
    );
    final drawerChevron = tester.getRect(
      find.descendant(
        of: find.byKey(const Key('guard13_thinking_drawer')),
        matching: find.byType(VSyncDisclosureChevron),
      ),
    );
    final ledgerChevron = tester.getRect(
      find.byKey(const Key('shared_todo_header_chevron')),
    );
    expect(drawerRect.right - drawerChevron.right, lessThanOrEqualTo(20.0));
    expect(
      (drawerChevron.right - ledgerChevron.right).abs(),
      lessThanOrEqualTo(6.0),
    );
  });

  testWidgets('Guard 14: diagnostic banner tints critical errors, aligns row', (
    tester,
  ) async {
    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(
          width: 560,
          child: Builder(
            builder: (context) {
              final theme = BistreTheme.of(context);
              final l10n = BistreLocalizations.of(context);
              return Column(
                mainAxisSize: MainAxisSize.min,
                spacing: BistreSpacing.s8,
                children: <Widget>[
                  buildDiagnosticBannerSurface(
                    theme,
                    l10n,
                    key: const Key('guard14_error_banner'),
                    dotColor: theme.statusErr,
                    message: 'Spending limit reached.',
                    reduceMotionOverride: true,
                    icon: BistreUiIcon.info,
                    actions: <Widget>[
                      EngravedButton(
                        key: const Key('guard14_btn_raise'),
                        label: '+1.00',
                        primary: true,
                        compact: true,
                        onPressed: () {},
                      ),
                      EngravedButton(
                        key: const Key('guard14_btn_settings'),
                        label: 'Limit',
                        quiet: true,
                        compact: true,
                        onPressed: () {},
                      ),
                    ],
                  ),
                  buildDiagnosticBannerSurface(
                    theme,
                    l10n,
                    key: const Key('guard14_info_banner'),
                    dotColor: theme.accentBrass,
                    message: 'Retrying request.',
                    reduceMotionOverride: true,
                    icon: BistreUiIcon.info,
                  ),
                ],
              );
            },
          ),
        ),
      ),
      size: const Size(640, 320),
      settle: true,
    );

    expectHorizontalCenterAlignment(tester, <Finder>[
      find.byKey(const Key('guard14_btn_raise')),
      find.byKey(const Key('guard14_btn_settings')),
    ]);

    final errBox = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byKey(const Key('guard14_error_banner')),
        matching: find.byKey(const Key('diagnostic_banner_surface')),
      ),
    );
    final infoBox = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byKey(const Key('guard14_info_banner')),
        matching: find.byKey(const Key('diagnostic_banner_surface')),
      ),
    );
    final errDec = errBox.decoration as BoxDecoration;
    final infoDec = infoBox.decoration as BoxDecoration;
    expect(errDec.color, isNot(equals(infoDec.color)));
    expect(errDec.border, isNot(equals(infoDec.border)));
  });
}
