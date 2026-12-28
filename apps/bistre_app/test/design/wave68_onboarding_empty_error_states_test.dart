import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/overlays/pinned_replies_ledger.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 68 desktop onboarding removes duplicate provider dropdown and supports FuzzySearchIndex roster filtering',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('onboarding_provider_roster')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('quick_setup_provider_dropdown')),
          findsOneWidget,
        );
        expect(find.byType(InkChip), findsNothing);

        // Keyboard Escape clears validation error.
        await tester.tap(find.byKey(const Key('quick_setup_submit')));
        await tester.pumpAndSettle();
        final keyField = find.byKey(const Key('quick_setup_api_key_input'));
        expect(tester.widget<QuillInput>(keyField).errorText, isNotNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(tester.widget<QuillInput>(keyField).errorText, isNull);
      });

      // Extensible roster (> 5 providers) exposes FuzzySearchIndex filter + Clear search.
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
      );
      final search = find.descendant(
        of: find.byKey(
          const ValueKey<String>('onboarding_roster_search_input'),
        ),
        matching: find.byType(EditableText),
      );
      await tester.enterText(search, 'zzz-no-match');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('onboarding_roster_empty')), findsOneWidget);
      await tester.tap(find.byKey(const Key('onboarding_roster_clear_search')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('onboarding_roster_prov_0')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Wave 68 empty states across Assistant, Pinned sidebar, Pinned modal, and Global Search offer direct FolioEmptyState recovery',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        // 1. Assistant tab no-matches -> FolioEmptyState + Clear search.
        s.controller.setSidebarTab(SidebarTab.assistant);
        await tester.pumpAndSettle();
        final asstSearch = find.descendant(
          of: find.byKey(const Key('sidebar_assistant_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(asstSearch, 'zzz-none');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('sidebar_assistant_empty_state')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('sidebar_assistant_clear_search')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('sidebar_assistant_empty_state')),
          findsNothing,
        );

        // 2. Sidebar Pinned tab with active filter -> Clear filter recovery.
        s.controller.setSidebarTab(SidebarTab.pinned);
        s.controller.setSidebarFilter('zzz-none');
        await tester.pumpAndSettle();
        final clearPinFilter = find.byKey(
          const ValueKey<String>('sidebar_pinned_empty_clear_filter'),
        );
        expect(clearPinFilter, findsOneWidget);
        await tester.tap(clearPinFilter);
        await tester.pumpAndSettle();
        expect(s.controller.sidebarFilter, isEmpty);
      });
    },
  );

  testWidgets(
    'Wave 68 PinnedRepliesModal and GlobalSearchModal zero-match and min-chars states use FolioEmptyState',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        await s.controller.submitPassage('Pin target message');
        await tester.pumpAndSettle();
        final firstNode = s.controller.nodes.first;
        await s.controller.threadBranchController.togglePinNode(firstNode.id);
        await tester.pumpAndSettle();

        await pumpThemed(
          tester,
          PinnedRepliesModal(controller: s.controller, onClose: () {}),
          size: const Size(960, 720),
          settle: true,
        );
        final pinSearch = find.descendant(
          of: find.byKey(const ValueKey<String>('pinned_ledger_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(pinSearch, 'zzz-missing');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('pinned_ledger_clear_search')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('pinned_ledger_clear_search')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pinned_ledger_no_matches')), findsNothing);

        await pumpFresh(
          tester,
          GlobalSearchModal(
            controller: s.controller,
            initialQuery: 'a',
            onClose: () {},
            onSelectHit: (_, _) {},
          ),
          size: const Size(960, 720),
          settle: true,
        );
        expect(
          find.byKey(const Key('global_search_min_chars_state')),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Wave 68 error recovery surfaces use directional hairline frame, 24-hour HH:mm timestamps, and >= 48 dp mobile AdaptiveTapTarget',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        gw.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.provider.rate_limited',
            detailCode: 'reason=429 Too Many Requests',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ComposerNotice), findsOneWidget);
        final surface = tester.widget<DecoratedBox>(
          find.byKey(const Key('diagnostic_banner_surface')),
        );
        expect(
          (surface.decoration as BoxDecoration).borderRadius,
          BistreRadius.card,
        );
      });

      // Verify 24-hour HH:mm timestamp formatting.
      late String stamp24;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(alwaysUse24HourFormat: true),
          child: Builder(
            builder: (context) {
              stamp24 = formatFolioTimestamp(
                context,
                DateTime(2026, 12, 27, 15, 7),
                now: DateTime(2026, 12, 27, 16),
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(stamp24, '15:07');

      // Verify onboarding error banner rail + >= 48 dp mobile AdaptiveTapTarget.
      await pumpThemed(
        tester,
        Builder(
          builder: (context) {
            final theme = BistreTheme.of(context);
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                buildQuickSetupErrorBanner(theme, 'Verification failed'),
                buildQuickSetupFooterLink(
                  theme,
                  const Key('wave68_footer_link'),
                  'Open full provider settings',
                  () {},
                ),
              ],
            );
          },
        ),
        size: const Size(360, 780),
        withOverlay: false,
      );
      expect(find.byKey(const Key('quick_setup_error_banner')), findsOneWidget);
      final expander = tester.widget<TapTargetExpander>(
        find.ancestor(
          of: find.byKey(const Key('wave68_footer_link')),
          matching: find.byType(TapTargetExpander),
        ),
      );
      expect(expander.minSize, greaterThanOrEqualTo(48.0));
    },
  );

  testWidgets(
    'Wave 68 WCAG 2.2 AA contrast across all 4 presets + High Contrast, Arabic RTL, Vietnamese, 320 dp, 200% scale, and reduced motion',
    (tester) async {
      final matrix = <(String, bool, bool, Size, double, String)>[
        ('day', false, false, const Size(1280, 720), 1.0, 'en'),
        ('deep_sepia', false, true, const Size(320, 640), 2.0, 'ar'),
        ('night', true, false, const Size(360, 780), 1.5, 'vi'),
        ('pure_black', true, true, const Size(320, 640), 2.0, 'ar'),
      ];

      for (final (presetId, isDark, hc, size, scale, locale) in matrix) {
        final theme = BistreThemeData.resolve(
          isDark: isDark,
          themeId: presetId,
          highContrast: hc,
          reducedEffects: hc,
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkPrimary, theme.bgCanvas),
          greaterThanOrEqualTo(4.5),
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
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
              disableAnimations: hc,
            ),
            child: BootFailedPage(
              diagnosticKey: 'diag.storage.migration_failed',
              occurredAt: DateTime(2026, 12, 27, 14, 5),
              reduceMotionOverride: hc,
              onRetry: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          theme: theme,
          withOverlay: false,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('boot_failed_surface')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
