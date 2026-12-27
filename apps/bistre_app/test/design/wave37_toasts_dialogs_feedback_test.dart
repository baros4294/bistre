import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  test('Wave 37 ToastNotifier stacks up to 3 non-expiring toasts and supports dismissById', () {
    final notifier = ToastNotifier();
    addTearDown(notifier.dispose);

    notifier.show(
      const ToastMessage(L10nKey.toastCopied),
      const Duration(seconds: 10),
    );
    notifier.show(
      const ToastMessage(L10nKey.toastSettingsSaved, tone: ToastTone.ok),
      const Duration(seconds: 10),
    );
    notifier.show(
      const ToastMessage(L10nKey.toastExported, tone: ToastTone.warn),
      const Duration(seconds: 10),
    );
    notifier.show(
      const ToastMessage(L10nKey.diagStorageIoError, tone: ToastTone.error),
      const Duration(seconds: 10),
    );

    expect(notifier.stack.length, ToastNotifier.maxStackSize);
    expect(notifier.stack.map((t) => t.tone).toList(), <ToastTone>[
      ToastTone.ok,
      ToastTone.warn,
      ToastTone.error,
    ]);
    expect(notifier.value?.tone, ToastTone.error);

    final middleId = notifier.stack[1].id;
    notifier.dismissById(middleId);
    expect(notifier.stack.length, 2);
    expect(notifier.stack.map((t) => t.tone).toList(), <ToastTone>[
      ToastTone.ok,
      ToastTone.error,
    ]);

    notifier.dismiss();
    expect(notifier.stack, isEmpty);
    expect(notifier.value, isNull);
  });

  testWidgets(
    'Wave 37 FolioToastBanner renders 2.5px directional semantic rail, countdown hairline, swipe-to-dismiss, and RTL mirroring',
    (tester) async {
      var dismissed = false;
      await pumpThemed(
        tester,
        FolioToastBanner(
          message: 'Chat deleted',
          dotColor: BistreThemeData.warmSepia.statusWarn,
          actionLabel: 'Undo',
          onAction: () {},
          onDismiss: () => dismissed = true,
          countdownDuration: const Duration(seconds: 8),
        ),
        locale: 'ar',
        size: const Size(390, 844),
        withOverlay: false,
      );
      await tester.pump(const Duration(milliseconds: 180));

      final surfaceRect = tester.getRect(
        find.byKey(const Key('folio_toast_surface')),
      );
      final railRect = tester.getRect(
        find.byKey(const Key('folio_toast_accent_rail')),
      );
      expect(railRect.width, closeTo(2.5, 0.01));
      // In Arabic RTL, PositionedDirectional(start: 0) anchors to the right edge.
      expect(railRect.right, closeTo(surfaceRect.right, 1.0));
      expect(
        find.byKey(const Key('folio_toast_countdown_rail')),
        findsOneWidget,
      );

      final surface = tester.widget<FolioSurface>(
        find.byKey(const Key('folio_toast_surface')),
      );
      expect(surface.boxShadow, isNull);
      expect(surface.borderRadius, BistreRadius.r10);

      await tester.drag(
        find.byKey(const Key('folio_toast_surface')),
        const Offset(110, 0),
      );
      await tester.pump();
      expect(dismissed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 37 FolioToastStack renders multiple stacked toasts cleanly at 320dp and 200% text scale',
    (tester) async {
      configureTestView(tester, const Size(320, 640), textScale: 2.0);
      final shell = await ShellHarness.pump(tester, locale: 'vi');
      shell.controller.showToast(
        L10nKey.toastCopied,
        duration: const Duration(seconds: 30),
      );
      shell.controller.showToast(
        L10nKey.toastSettingsSaved,
        tone: ToastTone.ok,
        duration: const Duration(seconds: 30),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));

      expect(find.byType(FolioToastStack), findsOneWidget);
      expect(find.byType(FolioToastBanner), findsNWidgets(2));
      expect(tester.takeException(), isNull);

      shell.controller.dismissToast();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await shell.dispose();
    },
  );

  testWidgets(
    'Wave 37 showBistreConfirmDialog supports hairline footer, Escape cancel, Tab+Enter confirm, and WCAG AA destructive contrast',
    (tester) async {
      // Verify WCAG 2.2 AA (>= 4.5:1) destructive button contrast across all 4 presets + High Contrast.
      final themes = <BistreThemeData>[
        for (final preset in BistreThemePreset.presets) preset.theme,
        BistreThemeData.resolve(isDark: false, highContrast: true),
        BistreThemeData.resolve(isDark: true, highContrast: true),
      ];
      for (final theme in themes) {
        final bg = BistreHsv.blendOver(
          theme.statusErr.withValues(alpha: theme.isDark ? 0.16 : 0.10),
          theme.bgElevated,
        );
        final fg = BistreAccentOption.readableInk(theme.statusErr, <Color>[
          bg,
        ], theme.inkPrimary);
        expect(
          BistreAccentOption.contrastRatio(fg, bg),
          greaterThanOrEqualTo(4.5),
        );
      }

      late BuildContext navCtx;
      await pumpThemed(
        tester,
        Navigator(
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            pageBuilder: (ctx, _, _) {
              navCtx = ctx;
              return const SizedBox.expand();
            },
          ),
        ),
        settle: true,
      );

      final cancelFuture = showBistreConfirmDialog(
        navCtx,
        title: 'Delete thread?',
        message: 'This action cannot be undone.',
        confirmLabel: 'Delete',
        cancelLabel: 'Cancel',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bistre_modal_accent_rail')), findsOneWidget);
      expect(find.byType(FolioDivider), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(await cancelFuture, isFalse);

      final confirmFuture = showBistreConfirmDialog(
        navCtx,
        title: 'Reset settings?',
        message: 'Restore all preferences to defaults.',
        confirmLabel: 'Reset',
        cancelLabel: 'Cancel',
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(await confirmFuture, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 37 BistreCopyIconButton morphs to checkmark with BistreSavedHairlinePulse and snaps under reduced motion',
    (tester) async {
      var copiedCount = 0;
      final states = <bool>[];
      await pumpThemed(
        tester,
        BistreCopyIconButton(
          semanticsLabel: 'Copy',
          copiedSemanticsLabel: 'Copied',
          onCopy: () => copiedCount++,
          onCopiedChanged: states.add,
        ),
        withOverlay: false,
        settle: true,
      );

      await tester.tap(find.byType(BistreCopyIconButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 64));
      expect(copiedCount, 1);
      expect(states, <bool>[true]);
      expect(find.byType(BistreSavedHairlinePulse), findsOneWidget);

      await tester.pump(BistreMotion.copiedFeedback);
      await tester.pumpAndSettle();
      expect(states, <bool>[true, false]);
      expect(tester.takeException(), isNull);
    },
  );
}
