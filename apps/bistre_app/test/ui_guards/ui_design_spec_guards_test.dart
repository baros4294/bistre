import 'dart:io';
import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/settings/providers/provider_presets.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/provider_presets_fixture.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

File _resolvePresetsRs() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final file = File('${dir.path}/crates/bistre-protocol/src/presets.rs');
    if (file.existsSync()) return file;
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError(
    'Could not locate crates/bistre-protocol/src/presets.rs from ${Directory.current.path}',
  );
}

List<({String name, bool requiresApiKey, String iconSlug})>
_parseCanonicalRustPresets(String source) {
  final blockMatch = RegExp(
    r'pub const PROVIDER_PRESETS:\s*\[ProviderPresetDescriptor;\s*\d+\]\s*=\s*\[(.*?)\];',
    dotAll: true,
  ).firstMatch(source);
  if (blockMatch == null) {
    throw StateError('PROVIDER_PRESETS block not found in presets.rs');
  }
  final entryRe = RegExp(r'ProviderPresetDescriptor\s*\{(.*?)\}', dotAll: true);
  final nameRe = RegExp(r'name:\s*"([^"]+)"');
  final keyRe = RegExp(r'requires_api_key:\s*(true|false)');
  final slugRe = RegExp(r'icon_slug:\s*"([^"]+)"');
  return <({String name, bool requiresApiKey, String iconSlug})>[
    for (final m in entryRe.allMatches(blockMatch.group(1)!))
      (
        name: nameRe.firstMatch(m.group(1)!)!.group(1)!,
        requiresApiKey: keyRe.firstMatch(m.group(1)!)!.group(1)! == 'true',
        iconSlug: slugRe.firstMatch(m.group(1)!)!.group(1)!,
      ),
  ];
}

void main() {
  testWidgets(
    'Guard 1: action bar siblings share horizontal center alignment within 1.5 dp',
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
    },
  );

  testWidgets(
    'Guard 2: stacked column dropdown controls share <= 0.5 dp width/right-edge delta and trailing chevrons',
    (tester) async {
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
          find.descendant(
            of: dd1,
            matching: find.byType(VSyncDisclosureChevron),
          ),
          find.descendant(
            of: dd2,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        ],
      );
    },
  );

  testWidgets(
    'Guard 3: idle sidebar row has zero invisible hover-only trailing gap for 80-char titles',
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
    'Guard 4: prose_column <= 720 dp at 1440x900 and interactive touch targets >= 44x44 at 390x844',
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

  test('Guard 5: static APCA Lc floors across bgCanvas/bgSurface/bgElevated and critical-red ban hold for all presets', () {
    var minPrimaryLc = 108.0;
    var minSecondaryLc = 108.0;
    var minMutedLc = 108.0;
    var minErrorLc = 108.0;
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
        final errorLc = BistreContrast.apcaAbsLc(t.statusErr.toARGB32(), bg);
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
        if (errorLc < minErrorLc) minErrorLc = errorLc;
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
    expect(minErrorLc, greaterThanOrEqualTo(60.0));
    expect(minBorderControlLc, greaterThanOrEqualTo(15.0));
    expect(minHairlineLc, greaterThanOrEqualTo(15.0));
    expect(nonCriticalRedCount, 0);
  });

  testWidgets(
    'Guard 6: allows colorized left-border blockquotes paired with rounded-rectangle corners while rejecting standalone colorized left-border bars',
    (tester) async {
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
    },
  );

  testWidgets(
    'Guard 7: motion springs are critically damped and DisclosureReveal animates smoothly with 0 ms reduced-motion snap',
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

  testWidgets(
    'Guard 8: BistreScrollBehavior is active and resolves zero-bounce ScrollPhysics',
    (tester) async {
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
    },
  );

  testWidgets(
    'Guard 9: canonical provider preset catalog and picker expose exactly 4 built-in cloud providers plus Custom',
    (tester) async {
      final rustPresets = _parseCanonicalRustPresets(
        _resolvePresetsRs().readAsStringSync(),
      );
      final keyedRust = rustPresets.where((p) => p.requiresApiKey).toList();
      final keylessRust = rustPresets.where((p) => !p.requiresApiKey).toList();
      expect(keyedRust.map((p) => p.name).toSet(), <String>{
        'OpenAI',
        'Google Gemini',
        'Anthropic',
        'OpenRouter',
      });
      expect(keylessRust.map((p) => p.name).toList(), <String>['Custom']);

      expect(
        kTestProviderPresets
            .map(
              (p) => (
                name: p.name,
                requiresApiKey: p.requiresApiKey,
                iconSlug: p.iconSlug,
              ),
            )
            .toList(),
        rustPresets,
      );

      final l10n = BistreLocalizationController();
      EngineProviderPreset? picked;
      await pumpFresh(
        tester,
        SizedBox(
          width: 360,
          child: buildProviderPresetPicker(
            l10n,
            kTestProviderPresets,
            selectedDialect: kTestProviderPresets.first.dialect,
            selectedIconSlug: kTestProviderPresets.first.iconSlug,
            onSelected: (preset) => picked = preset,
          ),
        ),
        size: const Size(600, 360),
        settle: true,
      );
      for (final preset in rustPresets) {
        expect(find.text(preset.name), findsOneWidget);
      }
      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      expect(picked?.name, 'OpenRouter');
    },
  );
}
