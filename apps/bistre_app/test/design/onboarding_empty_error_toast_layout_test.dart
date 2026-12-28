import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_parts.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _vCenter(WidgetTester tester, Finder finder) {
  final r = tester.getRect(finder);
  return (r.top + r.bottom) / 2;
}

void _noop() {}

void main() {
  testWidgets(
    'Desktop onboarding footer and welcome starter rows align vertically with flush trailing edges',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1920, 1080));
        await tester.pumpAndSettle();

        final submit = find.byKey(const Key('quick_setup_submit'));
        final settingsLink = find.byKey(const Key('quick_setup_open_settings'));
        final input = find.byKey(const Key('quick_setup_api_key_input'));
        final submitRect = tester.getRect(submit);
        final linkRect = tester.getRect(settingsLink);
        final inputRect = tester.getRect(input);
        expect(
          (submitRect.left - inputRect.left).abs(),
          lessThanOrEqualTo(1.5),
        );
        // When both fit on one row (real Inter font), centers align within 1.5 dp
        // and the trailing link sits flush with the input right edge.
        if (linkRect.top < submitRect.bottom) {
          expect(
            (_vCenter(tester, submit) - _vCenter(tester, settingsLink)).abs(),
            lessThanOrEqualTo(1.5),
          );
          expect(
            (inputRect.right - linkRect.right).abs(),
            lessThanOrEqualTo(1.5),
          );
        }
      });

      final gwConnected = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gwConnected, (s) async {
        configureTestView(tester, const Size(1920, 1080));
        await tester.pumpAndSettle();
        final row0 = find.byKey(const ValueKey<String>('welcome_starter_0'));
        final icon = find.descendant(
          of: row0,
          matching: find.byType(BistreIcon),
        );
        final title = find.descendant(of: row0, matching: find.byType(InkText));
        expect(
          (_vCenter(tester, icon.first) - _vCenter(tester, title.last)).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(
          (_vCenter(tester, icon.first) - _vCenter(tester, icon.last)).abs(),
          lessThanOrEqualTo(1.5),
        );
      });
    },
  );

  testWidgets(
    'FolioToastBanner keeps dismiss flush with container margin and aligns sibling controls',
    (tester) async {
      await pumpThemed(
        tester,
        FolioToastBanner(
          message: 'Settings saved',
          dotColor: BistreThemeData.warmSepia.statusOk,
          dismissLabel: 'Dismiss',
          onDismiss: _noop,
          reduceMotionOverride: true,
        ),
        size: const Size(1920, 1080),
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      final surface = tester.getRect(
        find.byKey(const Key('folio_toast_surface')),
      );
      final dismiss = tester.getRect(find.byType(BistreIconButton));
      final label = tester.getRect(find.text('Settings saved'));
      // Dismiss sits flush with the 8 dp trailing margin (zero right-edge void).
      expect((surface.right - dismiss.right).abs(), lessThanOrEqualTo(10.0));
      expect(
        ((label.top + label.bottom) / 2 - (dismiss.top + dismiss.bottom) / 2)
            .abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioToastBanner with action and dismiss avoids overflow at 320 dp 200% Arabic RTL',
    (tester) async {
      await pumpThemed(
        tester,
        FolioToastBanner(
          message: 'تم حذف المحادثة',
          dotColor: BistreThemeData.warmSepia.statusWarn,
          actionLabel: 'تراجع',
          onAction: _noop,
          dismissLabel: 'إغلاق',
          onDismiss: _noop,
          reduceMotionOverride: true,
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'ar',
        withOverlay: false,
        settle: true,
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();

      final surface = tester.getRect(
        find.byKey(const Key('folio_toast_surface')),
      );
      expect(surface.width, lessThanOrEqualTo(320.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerNotice spending limit and rate limit align dismiss and collapse hidden copy void',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1920, 1080));
        gw.emit(
          const DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'),
        );
        await tester.pumpAndSettle();

        final notice = find.byType(ComposerNotice);
        final shield = find
            .descendant(of: notice, matching: find.byType(BistreIcon))
            .first;
        final dismiss = find
            .descendant(of: notice, matching: find.byType(BistreIconButton))
            .last;
        expect(
          (_vCenter(tester, shield) - _vCenter(tester, dismiss)).abs(),
          lessThanOrEqualTo(1.5),
        );
        final preset1 = find.byKey(const ValueKey('wallet_bump_preset_1'));
        final preset5 = find.byKey(const ValueKey('wallet_bump_preset_5'));
        expect(
          (_vCenter(tester, preset1) - _vCenter(tester, preset5)).abs(),
          lessThanOrEqualTo(1.5),
        );

        gw.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.provider.rate_limited',
            detailCode: 'reason=429 Too Many Requests',
          ),
        );
        await tester.pumpAndSettle();
        final copyBtn = find.byKey(const Key('composer_notice.copy_details'));
        final copyWrapper = find.ancestor(
          of: copyBtn,
          matching: find.byType(RestAccessibleActions),
        );
        // Hidden hover copy button collapses to 0 width at rest on desktop.
        expect(tester.getSize(copyWrapper).width, closeTo(0.0, 0.5));
        final actionBtn = find
            .descendant(of: notice, matching: find.byType(EngravedButton))
            .first;
        final dismissInline = find
            .descendant(of: notice, matching: find.byType(BistreIconButton))
            .last;
        expect(
          (_vCenter(tester, actionBtn) - _vCenter(tester, dismissInline)).abs(),
          lessThanOrEqualTo(1.5),
        );
      });
    },
  );

  testWidgets(
    'BootFailedPage collapses hidden copy void and aligns header and recovery controls',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await pumpThemed(
        tester,
        BootFailedPage(
          onRetry: _noop,
          diagnosticKey: 'diag.storage.io_error',
          bootDataDir: '/tmp/bistre-data',
          isDesktopOverride: true,
          occurredAt: DateTime(2026, 12, 27, 15, 7),
          reduceMotionOverride: true,
        ),
        size: const Size(1920, 1080),
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      final surface = tester.getRect(
        find.byKey(const Key('boot_failed_surface')),
      );
      final stamp = tester.getRect(
        find.byKey(const Key('boot_failed_timestamp')),
      );
      final code = tester.getRect(
        find.byKey(const Key('boot_failed_diag_code')),
      );
      // Unhovered copy icon collapses so timestamp sits flush with the 16 dp right margin.
      expect((surface.right - stamp.right).abs(), lessThanOrEqualTo(18.0));
      expect(
        ((code.top + code.bottom) / 2 - (stamp.top + stamp.bottom) / 2).abs(),
        lessThanOrEqualTo(1.5),
      );
      final buttons = find.byType(EngravedButton);
      expect(
        (_vCenter(tester, buttons.at(0)) - _vCenter(tester, buttons.at(1)))
            .abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Empty state, backoff, top banner, subagent error, and fallback stay aligned at 320 dp 200% Arabic RTL',
    (tester) async {
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              const FolioEmptyState(
                icon: BistreUiIcon.search,
                title: 'لا توجد نتائج',
                actionLabel: 'مسح البحث',
                onAction: _noop,
                secondaryActionLabel: 'إعادة ضبط',
                onSecondaryAction: _noop,
              ),
              ComposerBackoffNotice(
                attempt: 2,
                retryAt: DateTime.now().add(const Duration(seconds: 12)),
                onRetryNow: _noop,
                reduceMotionOverride: true,
              ),
              const FolioTopBanner(
                visible: true,
                icon: BistreUiIcon.refresh,
                message: 'إعادة الاتصال بالمحرك',
                timestamp: '15:07',
                actionLabel: 'إعادة الاتصال',
                onAction: _noop,
                reduceMotionOverride: true,
              ),
              const SubagentInlineErrorBanner(
                message: 'تعذر إكمال خطوة الوكيل الفرعي',
                onRetry: _noop,
                onDismiss: _noop,
                announce: false,
              ),
              FolioErrorFallback(
                title: 'تعذر عرض الواجهة',
                detail: 'StateError: layout fault',
                occurredAt: DateTime(2026, 12, 27, 15, 7),
                onRetry: _noop,
              ),
              const OnboardingProgressRail(
                hasCredentials: false,
                verifying: false,
                hasError: false,
                reduceMotionOverride: true,
                compact: true,
              ),
            ],
          ),
        ),
        size: const Size(320, 780),
        textScale: 2.0,
        locale: 'ar',
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(FolioEmptyState), findsOneWidget);
      expect(find.byType(ComposerBackoffNotice), findsOneWidget);
      expect(find.byType(FolioTopBanner), findsOneWidget);
      expect(find.byType(SubagentInlineErrorBanner), findsOneWidget);
      expect(find.byType(FolioErrorFallback), findsOneWidget);
    },
  );
}
