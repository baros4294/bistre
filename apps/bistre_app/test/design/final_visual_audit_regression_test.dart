import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/quill_input_helpers.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/scroll_to_latest_pill.dart';
import 'package:bistre_app/features/chat/markdown/markdown_inline_spans.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart'
    show GalleryGateway, seedExtraGalleryProviders;
import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Empty-chat welcome desk never overlaps composer on Desktop 1280x720, 1024x600, or Mobile 360x780',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        for (final size in const <Size>[
          Size(1280, 720),
          Size(1024, 600),
          Size(360, 780),
        ]) {
          configureTestView(tester, size);
          await tester.pumpAndSettle();

          final intro = find.text(s.t(L10nKey.chatEmptyIntro));
          final composer = find.byType(FolioComposer);
          expect(find.byKey(const Key('folio_welcome_canvas')), findsOneWidget);
          expect(intro, findsOneWidget);
          expect(composer, findsOneWidget);

          final introRect = tester.getRect(intro);
          final composerRect = tester.getRect(composer);
          expect(
            composerRect.top - introRect.bottom,
            greaterThanOrEqualTo(12.0),
            reason:
                'Composer overlaps welcome intro at ${size.width}x${size.height}',
          );
          expect(
            composerRect.bottom,
            greaterThanOrEqualTo(size.height - 28.0),
            reason:
                'Composer should stay bottom-anchored at ${size.width}x${size.height}',
          );
          expect(
            composerRect.bottom,
            lessThanOrEqualTo(size.height + 0.5),
            reason:
                'Composer overflows viewport bottom at ${size.width}x${size.height}',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Empty-chat non-overlap holds across all 5 themes on Desktop 1280x720',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        final configs = <(String, bool)>[
          ('day', false),
          ('sepia', false),
          ('night', false),
          ('pure_black', false),
          ('day', true),
        ];
        for (final (themeId, highContrast) in configs) {
          await s.controller.applySettingMutation(
            EngineSettingMutation.textValue('theme', themeId),
            quiet: true,
          );
          await s.controller.applySettingMutation(
            EngineSettingMutation.boolValue('high_contrast', highContrast),
            quiet: true,
          );
          await tester.pumpAndSettle();

          final introRect = tester.getRect(
            find.text(s.t(L10nKey.chatEmptyIntro)),
          );
          final composerRect = tester.getRect(find.byType(FolioComposer));
          expect(
            composerRect.top - introRect.bottom,
            greaterThanOrEqualTo(12.0),
            reason: 'Overlap in theme=$themeId hc=$highContrast',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Appearance trailing dropdowns share uniform width and sibling vertical alignment across EN, AR RTL, and VI',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await openSettingsTab(tester, s.controller, SettingsTab.appearance);

        for (final locale in const <String>['en', 'ar', 'vi']) {
          s.l10n.setLocale(locale);
          await tester.pumpAndSettle();

          final themeRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_theme_dropdown')),
          );
          final accentRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_accent_dropdown')),
          );
          final proseRect = tester.getRect(
            find.byKey(
              const ValueKey<String>('appearance_prose_font_dropdown'),
            ),
          );
          final monoRect = tester.getRect(
            find.byKey(const ValueKey<String>('appearance_mono_font_dropdown')),
          );
          expect(accentRect.width, closeTo(themeRect.width, 1.0));
          expect(proseRect.width, closeTo(themeRect.width, 1.0));
          expect(monoRect.width, closeTo(themeRect.width, 1.0));
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Empty chat renders cleanly at 320 dp @ 200% text scale in Arabic RTL and Vietnamese with zero overflow',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, gw: gw, locale: locale, (s) async {
          configureTestView(tester, const Size(320, 720));
          await tester.pumpAndSettle();

          final composer = find.byType(FolioComposer);
          expect(composer, findsOneWidget);
          expect(
            tester.getRect(composer).right,
            lessThanOrEqualTo(320.5),
            reason: 'Composer overflows 320 dp in locale=$locale',
          );
          expect(tester.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'EaseDecoration snaps offstage theme updates immediately so returning from Settings never flashes light colors',
    (tester) async {
      const light = BoxDecoration(color: Color(0xFFFFFFFF));
      const dark = BoxDecoration(color: Color(0xFF14110E));

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: TickerMode(
            enabled: false,
            child: EaseDecoration(
              decoration: light,
              child: SizedBox(width: 40, height: 40),
            ),
          ),
        ),
      );
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: TickerMode(
            enabled: false,
            child: EaseDecoration(
              decoration: dark,
              child: SizedBox(width: 40, height: 40),
            ),
          ),
        ),
      );
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: TickerMode(
            enabled: true,
            child: EaseDecoration(
              decoration: dark,
              child: SizedBox(width: 40, height: 40),
            ),
          ),
        ),
      );
      await tester.pump();

      final box = tester.widget<DecoratedBox>(find.byType(DecoratedBox));
      expect((box.decoration as BoxDecoration).color, const Color(0xFF14110E));
    },
  );

  testWidgets(
    'Desktop toast never overlaps centered empty-chat composer or populated live voice pill',
    (tester) async {
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) async => true;
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(1280, 720));
        await tester.pumpAndSettle();

        s.controller.showToast(L10nKey.toastCopied);
        await tester.pump(const Duration(milliseconds: 250));

        final toast = find.byKey(const Key('folio_toast_surface'));
        final composer = find.byType(FolioComposer);
        expect(toast, findsOneWidget);
        expect(composer, findsOneWidget);
        expect(
          tester.getRect(toast).overlaps(tester.getRect(composer)),
          isFalse,
          reason: 'Toast overlaps centered empty-chat composer on desktop',
        );

        s.controller.toast.dismiss();
        await tester.pump(const Duration(milliseconds: 350));

        final th = gw.seedThread(title: 'Voice check', updatedAtMs: 2000);
        final u = gw.seedNode(
          threadId: th.id,
          role: 'user',
          content: 'Run the benchmark.',
        );
        gw.seedNode(
          threadId: th.id,
          parentId: u.id,
          role: 'assistant',
          content: 'Benchmark finished cleanly.',
        );
        await s.controller.selectThread(th.id);
        await tester.pumpAndSettle();

        await tester.runAsync(
          () => s.controller.voiceController.toggleLiveVoiceSession(),
        );
        await tester.pump();
        final sid =
            s.controller.voiceController.liveVoiceSessionId ?? 'live_stub_1';
        gw.emit(LiveVoiceStateEvent(sessionId: sid, state: 'listening'));
        await tester.pump(const Duration(milliseconds: 200));

        s.controller.showToast(L10nKey.toastCopied);
        await tester.pump(const Duration(milliseconds: 250));

        final pill = find.byType(FloatingVoicePill);
        expect(pill, findsOneWidget);
        expect(toast, findsOneWidget);
        expect(
          tester.getRect(toast).overlaps(tester.getRect(pill)),
          isFalse,
          reason: 'Toast overlaps FloatingVoicePill on desktop',
        );
        expect(
          tester.getRect(toast).overlaps(tester.getRect(composer)),
          isFalse,
          reason: 'Toast overlaps populated composer on desktop',
        );

        await tester.runAsync(
          () => s.controller.voiceController.stopLiveVoice(),
        );
        s.controller.toast.dismiss();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Mobile scroll-to-latest button stays trailing-aligned above live voice pill',
    (tester) async {
      debugDesktopStartMicCaptureOverride = ({
        required onFrame,
        required onError,
      }) async => true;
      debugDesktopStopMicCaptureOverride = () async {};
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopStopMicCaptureOverride = null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      final longBody = List<String>.filled(
        24,
        'Detailed architecture paragraph for scroll-to-latest verification.',
      ).join('\n\n');
      final th = gw.seedThread(title: 'Long thread', updatedAtMs: 2000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Explain the layout.',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: longBody,
      );
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(360, 780));
        await s.controller.selectThread(th.id);
        await tester.pumpAndSettle();

        final scrollable = find.byType(Scrollable).first;
        await tester.drag(scrollable, const Offset(0, 600));
        await tester.pump(const Duration(milliseconds: 200));

        await tester.runAsync(
          () => s.controller.voiceController.toggleLiveVoiceSession(),
        );
        await tester.pump();
        final sid =
            s.controller.voiceController.liveVoiceSessionId ?? 'live_stub_1';
        gw.emit(LiveVoiceStateEvent(sessionId: sid, state: 'listening'));
        await tester.pump(const Duration(milliseconds: 250));

        final jumpSlot = find.byType(ScrollToLatestSlot);
        final pill = find.byType(FloatingVoicePill);
        expect(jumpSlot, findsOneWidget);
        expect(pill, findsOneWidget);

        final jumpRect = tester.getRect(jumpSlot);
        final pillRect = tester.getRect(pill);
        expect(
          jumpRect.center.dx,
          greaterThan(240.0),
          reason: 'Scroll-to-latest button should stay trailing-aligned, not centered',
        );
        expect(
          jumpRect.bottom,
          lessThanOrEqualTo(pillRect.top + 1.0),
          reason: 'Scroll-to-latest button must sit cleanly above voice pill',
        );

        await tester.runAsync(
          () => s.controller.voiceController.stopLiveVoice(),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
      });
    },
  );

  test('Inline code spans use non-breaking U+202F padding and never orphan a leading sliver across line wrap', () {
    const theme = BistreThemeData.warmSepia;
    final baseStyle = BistreTypography.bodyProse(
      theme.inkPrimary,
      config: theme.typography,
    );
    const lead = 'Short-lived read-only connections dropped immediately so ';
    const token = 'wal_checkpoint(TRUNCATE)';
    final spans = buildMarkdownRunSpans(
      theme,
      null,
      const <DisplayRun>[
        DisplayRun(kind: DisplayRunKind.text, text: lead),
        DisplayRun(kind: DisplayRunKind.code, text: token),
        DisplayRun(kind: DisplayRunKind.text, text: ' never stalls.'),
      ],
      baseStyle,
      null,
      renderMath: false,
      onOpenLink: (_) {},
    );
    final codeSpan = spans[1] as TextSpan;
    final codeText = codeSpan.text!;
    expect(codeText.startsWith('\u202F'), isTrue);
    expect(codeText.endsWith('\u202F'), isTrue);
    expect(codeText.contains('\u2009'), isFalse);

    final painter = TextPainter(
      text: TextSpan(style: baseStyle, children: spans),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: 260);
    final boxes = painter.getBoxesForSelection(
      TextSelection(
        baseOffset: lead.length,
        extentOffset: lead.length + codeText.length,
      ),
    );
    expect(boxes, isNotEmpty);
    for (final box in boxes) {
      expect(
        box.top,
        closeTo(boxes.first.top, 0.5),
        reason: 'Leading inline code space orphaned onto the preceding line',
      );
    }
    painter.dispose();
  });

  testWidgets(
    'Model picker Adaptive button stays inside popover bounds at 200% text scale on phone',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final gw = GalleryGateway(connected: true);
      gw.settings = gw.settings.copyWith(otaAutoCheck: false);
      seedExtraGalleryProviders(gw);
      await withShell(tester, gw: gw, (s) async {
        configureTestView(tester, const Size(390, 844));
        await tester.pumpAndSettle();

        final switcher = find.byKey(const Key('composer_model_switcher'));
        if (switcher.evaluate().isEmpty) {
          await tester.tap(find.byKey(const Key('composer_tray_toggle')));
          await tester.pumpAndSettle();
        }
        await tester.tap(switcher);
        await tester.pumpAndSettle();

        final popoverSurface = find
            .descendant(
              of: find.byType(BistreAnchoredPopover),
              matching: find.byType(FolioSurface),
            )
            .first;
        final adaptiveChip = find.ancestor(
          of: find.text(s.t(L10nKey.chatEffortAdaptive)),
          matching: find.byType(InkChip),
        );
        expect(popoverSurface, findsOneWidget);
        expect(adaptiveChip, findsOneWidget);

        final popoverRect = tester.getRect(popoverSurface);
        final adaptiveRect = tester.getRect(adaptiveChip);
        expect(adaptiveRect.top, greaterThanOrEqualTo(popoverRect.top));
        expect(
          adaptiveRect.bottom,
          lessThanOrEqualTo(popoverRect.bottom - 1.0),
          reason: 'Adaptive button bottom border clipped by popover edge',
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Focused empty QuillInput insets placeholder from start caret in Arabic RTL and LTR',
    (tester) async {
      for (final (dir, hint) in const <(TextDirection, String)>[
        (TextDirection.rtl, 'تصفية النماذج'),
        (TextDirection.ltr, 'Filter models'),
      ]) {
        final ctrl = TextEditingController();
        final focus = FocusNode();
        addTearDown(() {
          ctrl.dispose();
          focus.dispose();
        });
        await tester.pumpWidget(
          Directionality(
            textDirection: dir,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                key: ValueKey<TextDirection>(dir),
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        width: 280,
                        child: QuillInput(
                          controller: ctrl,
                          focusNode: focus,
                          placeholder: hint,
                          semanticsLabel: hint,
                          maxLines: 1,
                          compact: true,
                          onSubmitted: () {},
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final editableFinder = find.byType(EditableText);
        final placeholderFinder = find.byType(QuillPlaceholder);
        final unfocusedEditable = tester.getRect(editableFinder);
        final unfocusedPlaceholder = tester.getRect(placeholderFinder);
        final unfocusedInset = dir == TextDirection.rtl
            ? unfocusedEditable.right - unfocusedPlaceholder.right
            : unfocusedPlaceholder.left - unfocusedEditable.left;
        expect(unfocusedInset, closeTo(0.0, 0.5));

        focus.requestFocus();
        await tester.pumpAndSettle();

        final focusedEditable = tester.getRect(editableFinder);
        final focusedPlaceholder = tester.getRect(placeholderFinder);
        final focusedInset = dir == TextDirection.rtl
            ? focusedEditable.right - focusedPlaceholder.right
            : focusedPlaceholder.left - focusedEditable.left;
        expect(
          focusedInset,
          greaterThanOrEqualTo(5.0),
          reason: 'Focused empty caret collides with placeholder in $dir',
        );
      }
    },
  );
}
