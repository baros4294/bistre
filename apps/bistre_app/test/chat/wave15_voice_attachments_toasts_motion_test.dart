import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart'
    show attachmentIconFor;
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

Widget _wrapBox(
  Widget child, {
  double width = 560,
  double textScale = 1.0,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = BistreLocalizationController(
    initialLocale: direction == TextDirection.rtl ? 'ar' : 'en',
  );
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, 640),
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(width: width, child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 15 FloatingVoicePill renders sculpted strip, GPU waveform, tabular timer, and stays overflow-free',
    (tester) async {
      await withShell(tester, (shell) async {
        await tester.runAsync(shell.controller.voiceController.pauseDictation);
        await tester.pumpWidget(
          _wrapBox(FloatingVoicePill(controller: shell.controller)),
        );
        await tester.pump(const Duration(milliseconds: 32));

        expect(find.byKey(const Key('floating_voice_strip')), findsOneWidget);
        expect(find.byKey(const Key('voice_waveform_meter')), findsOneWidget);
        expect(find.byKey(const Key('voice_elapsed_timer')), findsOneWidget);
        expect(find.text('00:00'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          _wrapBox(
            FloatingVoicePill(controller: shell.controller),
            width: 320,
            textScale: 2.0,
            direction: TextDirection.rtl,
            disableAnimations: true,
            theme: BistreThemeData.resolve(isDark: true, highContrast: true),
          ),
        );
        await tester.pump();
        expect(find.byKey(const Key('floating_voice_strip')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 15 attachment icons and SentAttachmentCard stay crisp and overflow-free across 320 dp, 200%, and RTL',
    (tester) async {
      expect(attachmentIconFor('text/plain', 'main.dart'), BistreUiIcon.code);
      expect(attachmentIconFor('text/plain', 'engine.rs'), BistreUiIcon.code);
      expect(attachmentIconFor('text/plain', 'schema.sql'), BistreUiIcon.code);
      expect(attachmentIconFor('text/csv', 'data.csv'), BistreUiIcon.tableGrid);
      expect(
        attachmentIconFor('application/pdf', 'spec.pdf'),
        BistreUiIcon.document,
      );
      expect(attachmentIconFor('image/png', 'shot.png'), BistreUiIcon.eye);

      var opened = false;
      for (final dir in const [TextDirection.ltr, TextDirection.rtl]) {
        await tester.pumpWidget(
          _wrapBox(
            SentAttachmentCard(
              name: 'crates_storage_wal_compaction_v2.rs',
              mimeType: 'text/plain',
              sizeBytes: 18432,
              onOpen: () => opened = true,
            ),
            width: 320,
            textScale: 2.0,
            direction: dir,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SentAttachmentCard), findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      await tester.tap(find.byType(SentAttachmentCard));
      await tester.pump();
      expect(opened, isTrue);
    },
  );

  testWidgets(
    'Wave 15 FolioToastBanner and FolioTopBanner use GPU VSYNC transitions and semantic accents',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      for (final accent in [
        theme.accentBrass,
        theme.statusOk,
        theme.statusErr,
      ]) {
        await tester.pumpWidget(
          _wrapBox(
            FolioToastBanner(
              message: 'Saved changes',
              dotColor: accent,
              onDismiss: () {},
            ),
            width: 320,
            theme: theme,
          ),
        );
        await tester.pump(const Duration(milliseconds: 64));
        expect(find.byKey(const Key('folio_toast_surface')), findsOneWidget);
        expect(find.byType(SlideTransition), findsWidgets);
        expect(find.byType(FadeTransition), findsWidgets);
        expect(find.byType(ScaleTransition), findsWidgets);
        expect(find.byType(Opacity), findsNothing);
        expect(tester.takeException(), isNull);
      }

      await tester.pumpWidget(
        _wrapBox(
          FolioTopBanner(
            visible: true,
            icon: BistreUiIcon.refresh,
            message: 'Update ready to install',
            accentColor: theme.accentBrass,
            actionLabel: 'Restart',
            onAction: () {},
            onDismiss: () {},
          ),
          width: 320,
          disableAnimations: true,
          theme: theme,
        ),
      );
      await tester.pump();
      expect(find.text('Update ready to install'), findsOneWidget);
      expect(find.text('Restart'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 15 SharedTodoLedgerBar animates progress glide, check completion, and rotating chevron cleanly',
    (tester) async {
      const initial = [
        EngineTodoItemRecord(
          id: 't1',
          threadId: 'th-1',
          title: 'Audit WAL',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: 't2',
          threadId: 'th-1',
          title: 'Wire waveform',
          status: 'in_progress',
        ),
        EngineTodoItemRecord(
          id: 't3',
          threadId: 'th-1',
          title: 'Verify goldens',
        ),
      ];
      await pumpFresh(
        tester,
        const SizedBox(width: 320, child: SharedTodoLedgerBar(todos: initial)),
        settle: true,
      );
      expect(find.byKey(const Key('shared_todo_progress_bar')), findsOneWidget);
      expect(find.byType(AnimatedRotation), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('shared_todo_ledger_toggle')),
      );
      await tester.pumpAndSettle();

      const updated = [
        EngineTodoItemRecord(
          id: 't1',
          threadId: 'th-1',
          title: 'Audit WAL',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: 't2',
          threadId: 'th-1',
          title: 'Wire waveform',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: 't3',
          threadId: 'th-1',
          title: 'Verify goldens',
        ),
      ];
      await tester.pumpWidget(
        _wrapBox(
          const SharedTodoLedgerBar(todos: updated),
          width: 320,
          textScale: 2.0,
          direction: TextDirection.rtl,
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('shared_todo_progress_bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SharedTodoLedgerBar progress bar has high contrast across all presets, High Contrast, RTL, and reduced motion',
    (tester) async {
      const inProgress = [
        EngineTodoItemRecord(
          id: 't1',
          threadId: 'th-1',
          title: 'Audit WAL',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: 't2',
          threadId: 'th-1',
          title: 'Wire waveform',
          status: 'in_progress',
        ),
        EngineTodoItemRecord(
          id: 't3',
          threadId: 'th-1',
          title: 'Verify goldens',
        ),
      ];
      const allDone = [
        EngineTodoItemRecord(
          id: 't1',
          threadId: 'th-1',
          title: 'Audit WAL',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: 't2',
          threadId: 'th-1',
          title: 'Wire waveform',
          status: 'completed',
        ),
      ];

      final themes = <(String, BistreThemeData, bool)>[
        for (final preset in BistreThemePreset.presets)
          (preset.id, preset.theme, false),
        (
          'hc_light',
          BistreThemeData.resolve(isDark: false, highContrast: true),
          true,
        ),
        (
          'hc_dark',
          BistreThemeData.resolve(isDark: true, highContrast: true),
          true,
        ),
      ];

      final violations = <String>[];
      for (final (name, theme, isHc) in themes) {
        for (final (label, todos, expectedFill) in [
          ('in_progress', inProgress, theme.accentWax),
          ('all_done', allDone, theme.statusOk),
        ]) {
          await tester.pumpWidget(
            _wrapBox(
              SharedTodoLedgerBar(todos: todos),
              width: 320,
              theme: theme,
            ),
          );
          final barFinder = find.byKey(const Key('shared_todo_progress_bar'));
          final painter =
              tester.widget<CustomPaint>(barFinder).painter!
                  as TodoProgressPainter;
          final size = tester.getSize(barFinder);
          if (size.height != 6.0) {
            violations.add('$name/$label height=${size.height}');
          }
          if (painter.color != expectedFill) {
            violations.add('$name/$label fill mismatch');
          }
          if (painter.trackColor != theme.contextRingTrack ||
              painter.trackColor == theme.bgElevated ||
              painter.trackColor == painter.color) {
            violations.add('$name/$label track mismatch');
          }
          if (isHc && painter.trackBorderColor != theme.borderControl) {
            violations.add('$name/$label missing HC borderControl');
          }
          final fillVsTrack = BistreAccentOption.contrastRatio(
            painter.color,
            painter.trackColor,
          );
          final fillVsCard = BistreAccentOption.contrastRatio(
            painter.color,
            theme.bgElevated,
          );
          if (fillVsTrack < 3.0) {
            violations.add(
              '$name/$label fill/track=${fillVsTrack.toStringAsFixed(2)}',
            );
          }
          if (fillVsCard < 4.5) {
            violations.add(
              '$name/$label fill/card=${fillVsCard.toStringAsFixed(2)}',
            );
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('; '));

      // Verify Arabic RTL alignment at 320 dp + 200% text scale and reduced-motion instant settle.
      await tester.pumpWidget(
        _wrapBox(
          const SharedTodoLedgerBar(todos: inProgress),
          width: 320,
          textScale: 2.0,
          direction: TextDirection.rtl,
          disableAnimations: true,
        ),
      );
      await tester.pumpWidget(
        _wrapBox(
          const SharedTodoLedgerBar(todos: allDone),
          width: 320,
          textScale: 2.0,
          direction: TextDirection.rtl,
          disableAnimations: true,
        ),
      );
      final rtlPainter =
          tester
                  .widget<CustomPaint>(
                    find.byKey(const Key('shared_todo_progress_bar')),
                  )
                  .painter!
              as TodoProgressPainter;
      expect(rtlPainter.isRtl, isTrue);
      expect(rtlPainter.from, 1.0);
      expect(rtlPainter.to, 1.0);
      expect(rtlPainter.animation.value, 1.0);
      expect(tester.takeException(), isNull);
    },
  );
}
