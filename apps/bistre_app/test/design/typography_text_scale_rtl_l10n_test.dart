import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart';
import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';

const int _kNowMs = 1735742100000;

List<String> _findArabicTrackingViolations(WidgetTester tester) {
  final bad = <String>[];
  final arabicRe = RegExp(r'[\u0600-\u06FF]');
  for (final element in find.byType(RichText).evaluate()) {
    final rt = element.widget as RichText;
    final dir = rt.textDirection ?? Directionality.maybeOf(element);
    if (dir != TextDirection.rtl) continue;
    final plain = rt.text.toPlainText();
    if (!arabicRe.hasMatch(plain)) continue;
    void visit(InlineSpan span) {
      if (span is TextSpan) {
        final ls = span.style?.letterSpacing;
        if (ls != null && ls != 0.0 && arabicRe.hasMatch(span.text ?? plain)) {
          bad.add('letterSpacing=$ls on "${(span.text ?? plain).trim()}"');
        }
        span.children?.forEach(visit);
      }
    }

    visit(rt.text);
  }
  return bad;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    '200% text scale on 320dp mobile and desktop stays overflow-free across shell, settings, and overlays',
    (tester) async {
      final overflows = <String>[];
      for (final locale in <String>['en', 'ar', 'vi']) {
        for (final (label, size) in <(String, Size)>[
          ('desktop', const Size(1280, 820)),
          ('mobile320', const Size(320, 780)),
        ]) {
          final h = await ShellHarness.pump(
            tester,
            gateway: GalleryGateway(connected: true),
            textScale: 2.0,
            locale: locale,
            clock: () => DateTime.fromMillisecondsSinceEpoch(_kNowMs),
          );
          configureTestView(tester, size, textScale: 2.0);
          await tester.pumpAndSettle(const Duration(milliseconds: 200));
          void check(String surface) {
            final err = tester.takeException();
            if (err != null) overflows.add('$surface [$locale/$label]: $err');
          }

          check('chat');
          h.controller.openGlobalSearch();
          await tester.pumpAndSettle(const Duration(milliseconds: 180));
          check('global_search');
          h.controller.closeGlobalSearch();
          await tester.pumpAndSettle(const Duration(milliseconds: 120));

          h.controller.openShortcutsOverlay();
          await tester.pumpAndSettle(const Duration(milliseconds: 180));
          check('shortcuts');
          h.controller.closeShortcutsOverlay();
          await tester.pumpAndSettle(const Duration(milliseconds: 120));

          for (final tab in SettingsTab.values) {
            h.controller.openSettings(tab);
            await tester.pumpAndSettle(const Duration(milliseconds: 180));
            check('settings.${tab.name}');
          }
          for (final sub in <String>['mcp', 'memory', 'schedules']) {
            h.controller.openSettingsAt(SettingsTab.agent, sectionKey: sub);
            await tester.pumpAndSettle(const Duration(milliseconds: 180));
            check('settings.agent.$sub');
          }
          h.controller.closeSettings();
          await tester.pumpAndSettle(const Duration(milliseconds: 120));
          await tester.pumpWidget(const SizedBox.shrink());
          await h.dispose();
          await tester.pumpAndSettle();
        }
      }
      expect(overflows, isEmpty);
    },
  );

  testWidgets(
    'Arabic RTL mirrors layout geometry, pins model pill LTR, and zeroes Arabic letterSpacing',
    (tester) async {
      final h = await ShellHarness.pump(
        tester,
        gateway: GalleryGateway(connected: true),
        textScale: 2.0,
        locale: 'ar',
        clock: () => DateTime.fromMillisecondsSinceEpoch(_kNowMs),
      );
      expect(_findArabicTrackingViolations(tester), isEmpty);

      // Desktop sidebar sits on the right side of the chat feed in Arabic RTL.
      final sidebarRect = tester.getRect(find.byType(FolioSidebar));
      final feedRect = tester.getRect(find.byType(FolioMessageFeed));
      expect(sidebarRect.left, greaterThanOrEqualTo(feedRect.right - 1.0));

      // Composer model pill pins the LTR model ID so ellipsis stays at the end.
      final pillFinder = find.byType(ComposerModelPill);
      final pillText = tester.widget<Text>(
        find.descendant(of: pillFinder, matching: find.byType(Text)).first,
      );
      expect(pillText.textDirection, TextDirection.ltr);

      // Settings and overlays also preserve zero letterSpacing on Arabic spans.
      h.controller.openSettings(SettingsTab.appearance);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(_findArabicTrackingViolations(tester), isEmpty);
      await h.dispose();

      // FolioErrorFallback start rail mirrors to the right edge in RTL.
      final arL10n = loadShellCatalogs()..setLocale('ar');
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 780),
            textScaler: TextScaler.linear(2.0),
          ),
          child: BistreLocalizations(
            controller: arL10n,
            child: Directionality(
              textDirection: TextDirection.rtl,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: FolioErrorFallback.fromFlutterError(
                    FlutterErrorDetails(exception: StateError('layout')),
                    onRetry: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final cardRect = tester.getRect(find.byType(FolioErrorFallback));
      final railRect = tester.getRect(
        find.byKey(const Key('folio_error_fallback_rail')),
      );
      expect(railRect.right, greaterThanOrEqualTo(cardRect.right - 2.0));
      expect(find.text(arL10n.t(L10nKey.appErrorViewRenderFailed)), findsOne);
    },
  );

  testWidgets(
    'Vietnamese localization, 24h/12h search timestamps, and Inter typography scale stay complete',
    (tester) async {
      // Inter is used across prose/UI roles and RTL explicitly zeroes tracking.
      const theme = BistreThemeData.warmSepia;
      for (final role in <InkTextRole>[
        InkTextRole.displayHero,
        InkTextRole.titleLarge,
        InkTextRole.titleMedium,
        InkTextRole.bodyProse,
        InkTextRole.bodyCompact,
        InkTextRole.labelStrong,
        InkTextRole.captionMeta,
        InkTextRole.sectionEyebrow,
      ]) {
        final rtlStyle = resolveInkTextStyle(
          role,
          theme,
          color: null,
          boldText: false,
          isRtl: true,
        );
        expect(rtlStyle.fontFamily, BistreTypography.fontProse);
        expect(rtlStyle.letterSpacing, 0.0);
      }

      // GlobalSearchHitCard defaults to 24h HH:mm and localizes 12h periods.
      final dt = DateTime(2025, 1, 1, 14, 35);
      final enL10n = loadShellCatalogs()..setLocale('en');
      final arL10n = loadShellCatalogs()..setLocale('ar');
      final viL10n = loadShellCatalogs()..setLocale('vi');
      expect(GlobalSearchHitCard.formatClock(dt, l10n: viL10n), '14:35');
      expect(
        GlobalSearchHitCard.formatClock(dt, use24Hour: false, l10n: arL10n),
        contains(arL10n.t(L10nKey.appTimePm)),
      );
      expect(
        GlobalSearchHitCard.formatClock(dt, use24Hour: false, l10n: viL10n),
        contains(viL10n.t(L10nKey.appTimePm)),
      );

      // New error fallback key is distinct and non-empty across en, ar, vi.
      final enTitle = enL10n.t(L10nKey.appErrorViewRenderFailed);
      final arTitle = arL10n.t(L10nKey.appErrorViewRenderFailed);
      final viTitle = viL10n.t(L10nKey.appErrorViewRenderFailed);
      expect(enTitle, 'View could not be rendered');
      expect(arTitle, isNot(enTitle));
      expect(viTitle, isNot(enTitle));

      // Vietnamese BootFailedPage + FolioErrorFallback render cleanly at 320dp @ 200%.
      configureTestView(tester, const Size(320, 780), textScale: 2.0);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 780),
            textScaler: TextScaler.linear(2.0),
          ),
          child: BistreLocalizations(
            controller: viL10n,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Column(
                  children: [
                    Expanded(
                      child: BootFailedPage(
                        diagnosticDetail: 'Vault locked',
                        onRetry: () {},
                        occurredAt: DateTime.fromMillisecondsSinceEpoch(
                          _kNowMs,
                        ),
                      ),
                    ),
                    FolioErrorFallback.fromFlutterError(
                      FlutterErrorDetails(exception: StateError('vi-check')),
                      onRetry: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text(viTitle), findsOne);
    },
  );
}
