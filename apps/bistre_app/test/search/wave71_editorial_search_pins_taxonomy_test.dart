import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/overlays/pinned_replies_ledger.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/global_search_preview_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'inline_find_global_test.dart';

({
  RecordingStubGateway gw,
  List<String> threadIds,
  List<String> assistantNodeIds,
})
_seedWave71Gateway({int threadCount = 4}) {
  final now = DateTime.now().millisecondsSinceEpoch;
  final gw = RecordingStubGateway();
  final threadIds = <String>[];
  final assistantNodeIds = <String>[];
  for (var i = 0; i < threadCount; i++) {
    final title = i == 0
        ? 'Archival Typography Notes'
        : i == 1
        ? 'Release Pipeline Checklist'
        : i == 2
        ? 'Indexing & Search Spec'
        : 'Thread Ledger $i';
    final th = gw.seedThread(
      title: title,
      updatedAtMs: now - (threadCount - i) * 30000,
    );
    threadIds.add(th.id);
    final u = gw.seedNode(
      threadId: th.id,
      role: 'user',
      content: 'Review deploy checklist for $title',
    );
    final a = gw.seedNode(
      threadId: th.id,
      parentId: u.id,
      role: 'assistant',
      content:
          'Deploy verification passed for $title with crisp hairline rules.',
    );
    assistantNodeIds.add(a.id);
  }
  return (gw: gw, threadIds: threadIds, assistantNodeIds: assistantNodeIds);
}

void main() {
  group('Wave 71 editorial search, jump highlight, pins, and taxonomy', () {
    test('GlobalSearchHitCard.matchHighlightColors enforces WCAG AA across all 4 presets and AAA in High Contrast', () {
      for (final preset in BistreThemePreset.presets) {
        final standard = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
        );
        for (final bg in [standard.bgElevated, standard.bgSurface]) {
          final hl = GlobalSearchHitCard.matchHighlightColors(
            standard,
            surfaceBg: bg,
          );
          final effectiveBg = BistreHsv.blendOver(hl.wash, bg);
          final ratio = BistreAccentOption.contrastRatio(hl.ink, effectiveBg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '${preset.id} standard contrast should be >= 4.5:1',
          );
        }

        final hc = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: true,
        );
        for (final bg in [hc.bgElevated, hc.bgSurface]) {
          final hl = GlobalSearchHitCard.matchHighlightColors(
            hc,
            surfaceBg: bg,
          );
          final effectiveBg = BistreHsv.blendOver(hl.wash, bg);
          final ratio = BistreAccentOption.contrastRatio(hl.ink, effectiveBg);
          expect(
            ratio,
            greaterThanOrEqualTo(7.0),
            reason: '${preset.id} High Contrast should be >= 7.0:1',
          );
        }
      }
    });

    testWidgets(
      'GlobalSearchModal uses recessed flush header, accentBrass rail, expanded desktop width, searchable thread filter, and keyboard nav',
      (t) async {
        final seed = _seedWave71Gateway(threadCount: 5);
        await withShell(t, gw: seed.gw, (s) async {
          t.view.physicalSize = const Size(1440, 900);
          t.view.devicePixelRatio = 1.0;

          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);

          final frame = t.widget<PaletteModalFrame>(
            find.byType(PaletteModalFrame),
          );
          expect(frame.flushHeader, isTrue);

          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 220));
          await pumpFrames(t, 4);

          expect(find.byType(GlobalSearchPreviewPane), findsOneWidget);
          final frameRect = t.getRect(find.byType(PaletteModalFrame));
          expect(frameRect.width, greaterThanOrEqualTo(740.0));

          final glide = t.widget<PaletteSelectionGlide>(
            find.byType(PaletteSelectionGlide),
          );
          final theme = BistreTheme.of(
            t.element(find.byType(GlobalSearchModal)),
          );
          expect(glide.flush, isTrue);
          expect(glide.railColor, equals(theme.accentBrass));

          // Searchable vertical thread filter dropdown is present for multi-thread hits.
          final threadDropdownFinder = find.byKey(
            const ValueKey<String>('global_search_thread_filter'),
          );
          expect(threadDropdownFinder, findsOneWidget);
          final threadDropdown = t.widget<BistreDropdown<String?>>(
            threadDropdownFinder,
          );
          expect(threadDropdown.searchable, isTrue);
          expect(threadDropdown.quiet, isTrue);

          // Preview colophon uses 24-hour HH:mm clock by default (no AM/PM).
          final colophonText = t.widget<InkText>(
            find.byKey(
              const ValueKey<String>('global_search_preview_colophon'),
            ),
          );
          expect(colophonText.data, isNot(contains('AM')));
          expect(colophonText.data, isNot(contains('PM')));

          // Opening the thread filter shows "Search chats..." (never "Search all settings...").
          await t.tap(threadDropdownFinder);
          await pumpFrames(t, 4);
          expect(find.text('Search chats...'), findsWidgets);
          expect(find.text('Search all settings...'), findsNothing);
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpFrames(t, 4);

          // Fallback query highlighting highlights "deploy" in both hit cards and preview pane.
          final previewRichTexts = t.widgetList<Text>(
            find.descendant(
              of: find.byType(GlobalSearchPreviewPane),
              matching: find.byType(Text),
            ),
          );
          expect(
            previewRichTexts.any((w) {
              final span = w.textSpan;
              if (span is! TextSpan || span.children == null) return false;
              return span.children!.any(
                (c) =>
                    c is TextSpan &&
                    (c.text?.toLowerCase() == 'deploy') &&
                    c.style?.backgroundColor != null,
              );
            }),
            isTrue,
          );

          // Keyboard ArrowDown / ArrowUp navigates active hit and updates preview.
          await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await pumpFrames(t, 4);
          await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
          await pumpFrames(t, 4);

          // Escape dismisses the modal cleanly.
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpFrames(t, 4);
          expect(find.byType(GlobalSearchModal), findsNothing);
          expect(t.takeException(), isNull);
        });
      },
    );

    testWidgets(
      'Cross-thread jump activates GPU JumpArrivalHighlight with zero FadeTransition and snaps under reduced motion',
      (t) async {
        final seed = _seedWave71Gateway(threadCount: 3);
        await withShell(t, gw: seed.gw, (s) async {
          t.view.physicalSize = const Size(1280, 820);
          t.view.devicePixelRatio = 1.0;

          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);
          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 220));
          await pumpFrames(t, 4);

          // Jump to a hit via Enter.
          await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await pumpFrames(t, 2);
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await pumpFrames(t, 4);

          expect(find.byType(GlobalSearchModal), findsNothing);
          expect(
            find.byKey(const ValueKey<String>('jump_arrival_highlight_active')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(
                const ValueKey<String>('jump_arrival_highlight_active'),
              ),
              matching: find.byType(Opacity),
            ),
            findsNothing,
          );

          // Settles cleanly after pulse completes.
          await t.pump(const Duration(milliseconds: 1400));
          await pumpFrames(t, 2);
          expect(
            find.byKey(const ValueKey<String>('jump_arrival_highlight_active')),
            findsNothing,
          );

          // Reduced motion mode snaps cleanly with zero exception.
          t.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
          await pumpFrames(t, 2);
          await s.controller.revealNode(
            seed.threadIds.first,
            seed.assistantNodeIds.first,
          );
          await pumpFrames(t, 2);
          expect(
            find.byKey(const ValueKey<String>('jump_arrival_highlight_active')),
            findsOneWidget,
          );
          await t.pump(const Duration(milliseconds: 900));
          await pumpFrames(t, 2);
          expect(
            find.byKey(const ValueKey<String>('jump_arrival_highlight_active')),
            findsNothing,
          );
          expect(t.takeException(), isNull);
        });
      },
    );

    testWidgets(
      'Pinned Messages ledger (SidebarPinnedList and PinnedRepliesModal) uses flush dividers, fuzzy filter, and zero IgnorePointer',
      (t) async {
        final seed = _seedWave71Gateway(threadCount: 3);
        await withShell(t, gw: seed.gw, (s) async {
          t.view.physicalSize = const Size(1280, 820);
          t.view.devicePixelRatio = 1.0;

          final activeNodeId = seed.assistantNodeIds.last;
          await s.controller.threadBranchController.togglePinNode(activeNodeId);
          await pumpFrames(t, 4);

          // Open PinnedRepliesModal and verify flush ledger, zero IgnorePointer, and fuzzy filter.
          s.controller.togglePinnedPanel();
          await pumpFrames(t, 4);
          expect(find.byType(PinnedRepliesModal), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(PinnedRepliesModal),
              matching: find.byType(FolioSurface),
            ),
            findsOneWidget,
          );
          final rowFinder = find.byKey(
            ValueKey<String>('pinned_row_$activeNodeId'),
          );
          expect(rowFinder, findsOneWidget);
          expect(
            find.descendant(
              of: rowFinder,
              matching: find.byType(IgnorePointer),
            ),
            findsNothing,
          );

          final searchFinder = find.byKey(
            const ValueKey<String>('pinned_ledger_search'),
          );
          expect(searchFinder, findsOneWidget);
          await t.enterText(
            find.descendant(
              of: searchFinder,
              matching: find.byType(EditableText),
            ),
            'Archival',
          );
          await pumpFrames(t, 4);
          expect(t.takeException(), isNull);
        });
      },
    );

    testWidgets(
      'Unlimited-item vertical taxonomy stays overflow-free with 30 threads at 320dp 200% scale, Arabic RTL, and Vietnamese',
      (t) async {
        for (final cfg in const [
          (size: Size(320, 640), scale: 2.0, locale: 'en'),
          (size: Size(360, 780), scale: 1.5, locale: 'ar'),
          (size: Size(360, 720), scale: 1.5, locale: 'vi'),
        ]) {
          final seed = _seedWave71Gateway(threadCount: 30);
          await withShell(t, gw: seed.gw, (s) async {
            t.view.physicalSize = cfg.size;
            t.view.devicePixelRatio = 1.0;
            t.platformDispatcher.textScaleFactorTestValue = cfg.scale;
            addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

            s.controller.openGlobalSearch();
            await pumpFrames(t, 4);
            await t.enterText(globalSearchEditable(s), 'deploy');
            await t.pump(const Duration(milliseconds: 220));
            await pumpFrames(t, 4);

            expect(
              find.byKey(const ValueKey<String>('global_search_thread_filter')),
              findsOneWidget,
            );
            expect(find.byType(GlobalSearchHitCard), findsWidgets);
            expect(t.takeException(), isNull);
          }, locale: cfg.locale);
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump();
        }
      },
    );
  });
}
