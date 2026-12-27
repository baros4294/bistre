import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_toolbar_layout.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart'
    show bootGalleryController, loadBundledFonts;
import '../support/shell_harness.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'FolioBannerMotion uses GPU transitions normally and omits them under reduced motion',
    (tester) async {
      await pumpThemed(
        tester,
        const FolioBannerMotion(
          visible: true,
          child: SizedBox(key: ValueKey('banner_body'), height: 40),
        ),
        withOverlay: false,
      );
      expect(find.byType(FadeTransition), findsOneWidget);
      expect(find.byType(SlideTransition), findsOneWidget);
      expect(find.byKey(const ValueKey('banner_body')), findsOneWidget);

      await pumpThemed(
        tester,
        const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: FolioBannerMotion(
            visible: true,
            child: SizedBox(key: ValueKey('banner_reduced'), height: 40),
          ),
        ),
        withOverlay: false,
      );
      expect(find.byType(FadeTransition), findsNothing);
      expect(find.byType(SlideTransition), findsNothing);
      expect(find.byKey(const ValueKey('banner_reduced')), findsOneWidget);

      await pumpThemed(
        tester,
        const FolioBannerMotion(
          visible: true,
          reduceMotionOverride: true,
          child: SizedBox(key: ValueKey('banner_override'), height: 40),
        ),
        withOverlay: false,
      );
      expect(find.byType(FadeTransition), findsNothing);
      expect(find.byType(SlideTransition), findsNothing);
      expect(find.byKey(const ValueKey('banner_override')), findsOneWidget);
    },
  );

  testWidgets(
    'Spending-limit banner shows shield badge and retry backoff shows countdown bar',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      final l10n = loadShellCatalogs();
      await pumpThemed(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            buildDiagnosticBannerSurface(
              theme,
              l10n,
              dotColor: theme.statusErr,
              message: 'Monthly spending limit reached.',
              reduceMotionOverride: false,
              icon: BistreUiIcon.shield,
              stackActions: true,
              animate: false,
            ),
            ComposerBackoffNotice(
              retryAt: DateTime.now().add(const Duration(seconds: 12)),
              attempt: 2,
              onRetryNow: () {},
            ),
          ],
        ),
        withOverlay: false,
      );
      final icons = tester
          .widgetList<BistreIcon>(find.byType(BistreIcon))
          .map((w) => w.icon)
          .toList();
      expect(icons, contains(BistreUiIcon.shield));
      expect(icons, contains(BistreUiIcon.refresh));
      expect(find.byType(FolioProgressBar), findsOneWidget);
    },
  );

  testWidgets(
    'ComposerTrayWrap hides trailing divider when model selector wraps on 320dp',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      Widget buildTray(double width) => Center(
        child: SizedBox(
          width: width,
          child: ComposerTrayWrap(
            dividerIndex: 1,
            dividerColor: theme.borderHairline,
            children: const [
              SizedBox(width: 140, height: 32),
              SizedBox(width: 160, height: 32),
              SizedBox(width: 90, height: 32),
            ],
          ),
        ),
      );

      await pumpThemed(tester, buildTray(260), withOverlay: false);
      final narrowRender = tester.renderObject<RenderComposerTrayWrap>(
        find.byType(ComposerTrayWrap),
      );
      expect(narrowRender.dividerPainted, isFalse);

      await pumpThemed(tester, buildTray(430), withOverlay: false);
      final wideRender = tester.renderObject<RenderComposerTrayWrap>(
        find.byType(ComposerTrayWrap),
      );
      expect(wideRender.dividerPainted, isTrue);
    },
  );

  testWidgets(
    'ContextBreakdownPanel renders cleanly at 200% scale and Arabic RTL with divider',
    (tester) async {
      const breakdown = EngineContextBreakdown(
        categories: [
          EngineContextCategory(kind: 'system_prompt', tokens: 1200),
          EngineContextCategory(kind: 'tools', tokens: 800),
          EngineContextCategory(kind: 'messages', tokens: 2300),
        ],
        totalSent: 4300,
        limitTokens: 128000,
        reserveTokens: 4096,
        promptCacheHitPct: 82,
      );
      const skills = [
        EngineSkillStateEntry(
          slug: 'release-notes',
          name: 'Release Notes',
          description: 'Draft release notes',
          source: 'workspace',
          enabledGlobal: true,
          effectiveEnabled: true,
          loaded: false,
          notSent: true,
          readOnly: false,
          disableModelInvocation: false,
        ),
      ];

      await pumpThemed(
        tester,
        SizedBox(
          width: 360,
          child: ContextBreakdownPanel(
            breakdown: breakdown,
            limitTokens: 128000,
            sessionSpendMicros: 4600,
            uploadedFilesCount: 0,
            skillsState: skills,
            onClose: () {},
            onOpenPrices: () {},
          ),
        ),
        textScale: 2.0,
        withOverlay: false,
      );
      expect(find.byType(FolioDivider), findsWidgets);
      expect(tester.takeException(), isNull);

      await pumpThemed(
        tester,
        SizedBox(
          width: 340,
          child: ContextBreakdownPanel(
            breakdown: breakdown,
            limitTokens: 128000,
            sessionSpendMicros: 4600,
            uploadedFilesCount: 0,
            skillsState: skills,
            onClose: () {},
            onOpenPrices: () {},
          ),
        ),
        locale: 'ar',
        withOverlay: false,
      );
      expect(find.textContaining('Release Notes'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Appearance swatch has foreground borderControl, OpenAI endpoint pill renders, and Termux CTA is primary',
    (tester) async {
      final preset = BistreThemePreset.presets.first;
      final theme = preset.theme;
      await pumpThemed(
        tester,
        Center(child: appearanceThemeSwatch(preset)),
        theme: theme,
        withOverlay: false,
      );
      final fgDecorated = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .where((d) => d.position == DecorationPosition.foreground)
          .toList();
      expect(fgDecorated, hasLength(1));
      final fgBorder = (fgDecorated.first.decoration as BoxDecoration).border!;
      expect((fgBorder as Border).top.color, theme.borderControl);

      final (ctrl, gw, _) = await bootGalleryController();
      final headersCtrl = TextEditingController();
      final bodyCtrl = TextEditingController();
      final headersFocus = FocusNode();
      final bodyFocus = FocusNode();
      addTearDown(() async {
        headersCtrl.dispose();
        bodyCtrl.dispose();
        headersFocus.dispose();
        bodyFocus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });

      final navKey = GlobalKey<NavigatorState>();
      await pumpThemed(
        tester,
        Navigator(
          key: navKey,
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            pageBuilder: (ctx, _, _) => SingleChildScrollView(
              child: ProviderAdvancedSubpage(
                controller: ctrl,
                provider: ctrl.providers.first,
                initialConfig: const ProviderAdvancedConfig(),
                headersCtrl: headersCtrl,
                headersFocus: headersFocus,
                bodyCtrl: bodyCtrl,
                bodyFocus: bodyFocus,
                onBack: () {},
                onSaved: (_) {},
              ),
            ),
          ),
        ),
        withOverlay: false,
      );
      expect(
        find.byKey(const ValueKey('provider_endpoint_url_pill')),
        findsOne,
      );

      showAndroidTermuxSetupModal(
        navKey.currentContext!,
        controller: ctrl,
      ).ignore();
      await tester.pumpAndSettle();
      final copyBtn = tester.widget<EngravedButton>(
        find.byWidgetPredicate(
          (w) => w is EngravedButton && w.icon == BistreUiIcon.copy,
        ),
      );
      expect(copyBtn.primary, isTrue);
    },
  );
}
