import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart'
    show FolioProgressBar;
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_overlays.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

bool _hasAllFourBorders(BoxBorder? border) {
  bool vis(BorderSide s) =>
      s.style != BorderStyle.none && s.width > 0 && s.color.a > 0;
  if (border is Border) {
    return vis(border.top) &&
        vis(border.bottom) &&
        vis(border.left) &&
        vis(border.right);
  }
  if (border is BorderDirectional) {
    return vis(border.top) &&
        vis(border.bottom) &&
        vis(border.start) &&
        vis(border.end);
  }
  return false;
}

int _maxNestedBorderedCardDepth(WidgetTester tester, Finder root) {
  var maxDepth = 0;
  void visit(Element el, int depth, bool inCtrl) {
    final w = el.widget;
    final ctrl =
        inCtrl ||
        w is QuillInput ||
        w is EditableText ||
        w is BistreDropdown ||
        w is BistreInteractive ||
        w is EngravedButton ||
        w is FolioProgressBar;
    var next = depth;
    if (!ctrl && w is DecoratedBox && w.decoration is BoxDecoration) {
      final box = w.decoration as BoxDecoration;
      if (box.shape != BoxShape.circle && _hasAllFourBorders(box.border)) {
        next = depth + 1;
        if (next > maxDepth) maxDepth = next;
      }
    }
    el.visitChildren((c) => visit(c, next, ctrl));
  }

  visit(tester.element(root.first), 0, false);
  return maxDepth;
}

void main() {
  testWidgets(
    'Wave 45 desktop onboarding uses SlidingRubricSelectionRail, keyboard arrow traversal, and Escape error clear',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.byKey(const Key('onboarding_provider_roster')),
            matching: find.byType(SlidingRubricSelectionRail<String>),
          ),
          findsOneWidget,
        );

        // Trigger validation error then clear with Escape.
        await tester.tap(find.byKey(const Key('quick_setup_submit')));
        await tester.pumpAndSettle();
        final keyField = find.byKey(const Key('quick_setup_api_key_input'));
        expect(tester.widget<QuillInput>(keyField).errorText, isNotNull);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(tester.widget<QuillInput>(keyField).errorText, isNull);

        // Focus first roster item and step with Down arrow to next provider.
        final firstRosterInner = find.descendant(
          of: find.byKey(const ValueKey<String>('onboarding_roster_openai')),
          matching: find.byType(Row),
        );
        Focus.of(tester.element(firstRosterInner.first)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 32));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('onboarding_provider_roster')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<SlidingRubricSelectionRail<String>>(
                find.byType(SlidingRubricSelectionRail<String>),
              )
              .selected,
          isNot('openai'),
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 45 empty workspace welcome renders 2x2 starter index on 1080p desktop and inserts draft on tap',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('folio_welcome_canvas')), findsOneWidget);
        expect(find.byKey(const Key('welcome_starter_index')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('welcome_starter_0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('welcome_starter_3')),
          findsOneWidget,
        );
        expect(find.text('01'), findsOneWidget);
        expect(find.text('04'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('welcome_starter_0')),
        );
        await tester.pumpAndSettle();
        final composerEditable = tester.widget<EditableText>(
          find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(EditableText),
          ),
        );
        expect(composerEditable.controller.text.trim(), isNotEmpty);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 45 BootFailedPage eliminates nested 4-sided bordered boxes and renders cleanly across 4 presets, High Contrast, 320dp, 200%, AR, VI',
    (tester) async {
      final matrix = <(String, bool, bool, Size, double, String)>[
        ('day', false, false, const Size(1280, 720), 1.0, 'en'),
        ('deep_sepia', false, true, const Size(320, 640), 2.0, 'ar'),
        ('night', true, false, const Size(360, 780), 1.5, 'vi'),
        ('pure_black', true, true, const Size(320, 640), 2.0, 'en'),
      ];

      for (final (presetId, isDark, hc, size, scale, locale) in matrix) {
        final theme = BistreThemeData.resolve(
          isDark: isDark,
          themeId: presetId,
          highContrast: hc,
          reducedEffects: hc,
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkPrimary, theme.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkSecondary, theme.bgSurface),
          greaterThanOrEqualTo(4.5),
        );

        await pumpThemed(
          tester,
          BootFailedPage(
            diagnosticKey: 'diag.storage.migration_failed',
            diagnosticDetail: 'schema_v18',
            bootDataDir: '/tmp/bistre_data',
            isDesktopOverride: size.width >= 720,
            reduceMotionOverride: hc,
            onRetry: () {},
          ),
          size: size,
          textScale: scale,
          locale: locale,
          theme: theme,
          withOverlay: false,
        );
        await tester.pumpAndSettle();

        final surface = find.byKey(const Key('boot_failed_surface'));
        expect(surface, findsOneWidget);
        expect(
          _maxNestedBorderedCardDepth(tester, surface),
          lessThanOrEqualTo(1),
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 45 boot state gate renders single-frame canvas while loading and honors reducedEffects',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      final theme = BistreThemeData.resolve(
        isDark: false,
        themeId: 'day',
        highContrast: true,
        reducedEffects: true,
      );
      await pumpThemed(
        tester,
        buildBootStateGate(ctrl, readyBuilder: (_) => const SizedBox.shrink()),
        theme: theme,
        withOverlay: false,
      );
      await tester.pump();

      final box = tester.widget<ColoredBox>(find.byType(ColoredBox).first);
      expect(box.color, theme.bgCanvas);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 45 onboarding and welcome honor MediaQuery.disableAnimations and reducedEffects with zero nested borders',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        await pumpThemed(
          tester,
          MediaQuery(
            data: const MediaQueryData(
              size: Size(1280, 720),
              disableAnimations: true,
            ),
            child: SingleChildScrollView(
              child: ProviderQuickSetupCard(
                controller: s.controller,
                onOpenProviders: () {},
              ),
            ),
          ),
          size: const Size(1280, 720),
          theme: BistreThemeData.resolve(
            isDark: true,
            themeId: 'warm_dark',
            highContrast: true,
            reducedEffects: true,
          ),
          withOverlay: false,
        );
        await tester.pump();

        final card = find.byKey(const Key('quick_setup_card_surface'));
        expect(card, findsOneWidget);
        expect(find.byType(OnboardingProgressRail), findsOneWidget);
        expect(_maxNestedBorderedCardDepth(tester, card), lessThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
      });
    },
  );
}
