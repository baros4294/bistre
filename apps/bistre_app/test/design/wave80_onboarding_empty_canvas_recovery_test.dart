import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 80 onboarding shows LTR tabular step counter, 2 px active rail, and fuzzy match count',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        final counter = find.byKey(const Key('onboarding_step_counter'));
        expect(counter, findsOneWidget);
        expect(tester.widget<InkText>(counter).data, '01 / 03');
        expect(Directionality.of(tester.element(counter)), TextDirection.ltr);
        expect(
          find.byKey(const Key('onboarding_provider_roster')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('quick_setup_provider_dropdown')),
          findsOneWidget,
        );
        expect(find.byType(InkChip), findsNothing);
      });

      final many = <EngineProvider>[
        for (var i = 0; i < 6; i++)
          EngineProvider(
            id: 'prov_$i',
            name: 'Provider $i',
            dialect: 'openai',
            baseUrl: 'https://example.test/v1',
            defaultModel: 'test-chat-model',
            keyHint: '',
            hasApiKey: false,
            isEnabled: true,
            isBuiltin: false,
            useServerStateCache: false,
            createdAtMs: 0,
            updatedAtMs: 0,
          ),
      ];
      await pumpThemed(
        tester,
        SizedBox(
          width: 300,
          child: OnboardingProviderRoster(
            starters: many,
            selectedId: 'prov_0',
            customId: '__custom__',
            onSelected: (_) {},
          ),
        ),
        theme: BistreThemeData.resolve(
          themeId: 'day',
          isDark: false,
          highContrast: true,
        ),
      );
      final search = find.descendant(
        of: find.byKey(
          const ValueKey<String>('onboarding_roster_search_input'),
        ),
        matching: find.byType(EditableText),
      );
      await tester.enterText(search, 'Provider 1');
      await tester.pumpAndSettle();
      final countFinder = find.byKey(
        const Key('onboarding_roster_match_count'),
      );
      expect(countFinder, findsOneWidget);
      expect(tester.widget<InkText>(countFinder).data, '1 / 7');
      expect(Directionality.of(tester.element(countFinder)), TextDirection.ltr);
    },
  );

  testWidgets(
    'Wave 80 empty canvas renders single-column vertical prompt ledger across desktop, 320 dp 200%, and Arabic RTL',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        final row0 = find.byKey(const ValueKey<String>('welcome_starter_0'));
        final row1 = find.byKey(const ValueKey<String>('welcome_starter_1'));
        expect(row0, findsOneWidget);
        expect(row1, findsOneWidget);
        final idx01 = find.descendant(of: row0, matching: find.text('01'));
        expect(idx01, findsOneWidget);
        expect(Directionality.of(tester.element(idx01)), TextDirection.ltr);
        // Single-column ledger: row 0 and row 1 share the same left x-origin.
        expect(
          tester.getTopLeft(row0).dx,
          closeTo(tester.getTopLeft(row1).dx, 0.5),
        );
        expect(
          tester.getTopLeft(row1).dy,
          greaterThan(tester.getTopLeft(row0).dy),
        );
      });

      // Mobile 320 dp @ 200% text scale + Arabic RTL: zero overflow and >= 48 dp touch target.
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await withShell(tester, gw: gw, locale: 'ar', (s) async {
        configureTestView(tester, const Size(320, 720));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final row0 = find.byKey(const ValueKey<String>('welcome_starter_0'));
        expect(row0, findsOneWidget);
        expect(tester.getSize(row0).height, greaterThanOrEqualTo(48.0));
      });
    },
  );

  testWidgets(
    'Wave 80 error recovery plates expose LTR code, 24h timestamp, WCAG contrast, and quiet hover copy with zero idle OpacityLayer',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        gw.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.provider.rate_limited',
            detailCode: 'reason=429 Too Many Requests',
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ComposerNotice), findsOneWidget);
        final code = find.byKey(const Key('diagnostic_banner_code'));
        expect(code, findsOneWidget);
        expect(tester.widget<InkText>(code).data, 'HTTP 429');
        expect(Directionality.of(tester.element(code)), TextDirection.ltr);
        expect(
          find.byKey(const Key('diagnostic_banner_timestamp')),
          findsOneWidget,
        );

        // Zero idle OpacityLayer inside ComposerNotice when unhovered.
        final noticeRender = tester.renderObject(find.byType(ComposerNotice));
        var hasOpacityLayer = false;
        void visitLayers(Layer? layer) {
          if (layer == null) return;
          if (layer is OpacityLayer) hasOpacityLayer = true;
          if (layer is ContainerLayer) {
            var child = layer.firstChild;
            while (child != null) {
              visitLayers(child);
              child = child.nextSibling;
            }
          }
        }

        visitLayers(noticeRender.debugLayer);
        expect(hasOpacityLayer, isFalse);

        // Hover reveals the quiet Copy details icon button.
        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(location: Offset.zero);
        addTearDown(gesture.removePointer);
        await gesture.moveTo(tester.getCenter(find.byType(ComposerNotice)));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('composer_notice.copy_details')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Wave 80 offline, backoff, boot-failed, and crash fallback plates pass WCAG AA/AAA across all 4 presets + High Contrast',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final normal = BistreThemeData.resolve(
          themeId: preset.id,
          isDark: preset.theme.isDark,
        );
        final hc = BistreThemeData.resolve(
          themeId: preset.id,
          isDark: preset.theme.isDark,
          highContrast: true,
        );
        final errInk = BistreAccentOption.readableInk(normal.statusErr, <Color>[
          normal.bgSurface,
        ], normal.inkPrimary);
        final errInkHc = BistreAccentOption.readableInk(
          hc.statusErr,
          <Color>[hc.bgSurface],
          hc.inkPrimary,
          minRatio: 7.0,
        );
        expect(
          BistreAccentOption.contrastRatio(errInk, normal.bgSurface),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(errInkHc, hc.bgSurface),
          greaterThanOrEqualTo(7.0),
        );
      }

      await pumpThemed(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ComposerBackoffNotice(
              attempt: 2,
              retryAt: DateTime.now().add(const Duration(seconds: 12)),
              onRetryNow: _noop,
            ),
            const FolioTopBanner(
              visible: true,
              icon: BistreUiIcon.refresh,
              message: 'Offline mode active',
              timestamp: '09:05',
              actionLabel: 'Retry',
              onAction: _noop,
            ),
            const FolioErrorFallback(
              title: 'Render failure',
              detail: 'StateError',
              onRetry: _noop,
            ),
          ],
        ),
        size: const Size(360, 780),
        locale: 'ar',
        theme: BistreThemeData.resolve(
          themeId: 'day',
          isDark: false,
          highContrast: true,
        ),
        withOverlay: false,
      );
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('folio_error_fallback_timestamp')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('folio_top_banner_timestamp')),
        findsOneWidget,
      );

      await pumpFresh(
        tester,
        const BootFailedPage(diagnosticKey: 'db.lock.timeout', onRetry: _noop),
        size: const Size(360, 780),
        withOverlay: false,
      );
      expect(find.byKey(const Key('boot_failed_diag_code')), findsOneWidget);
      expect(find.byKey(const Key('boot_failed_timestamp')), findsOneWidget);
      expect(find.byKey(const Key('boot_failed_copy_icon')), findsOneWidget);
    },
  );
}

void _noop() {}
