import 'dart:io';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_stage.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_helpers.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay_parts.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/features/shell/screen/folio_toast_overlay_host.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final ys = rects.map(_centerY).toList();
  final minY = ys.reduce((a, b) => a < b ? a : b);
  final maxY = ys.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
  });

  testWidgets(
    'BistreModalDialog aligns header elements, honors 0ms reduced motion, and fits 200% Arabic RTL',
    (tester) async {
      final reducedModal = BistreModalRoute<void>(
        pageBuilder: (_) => const SizedBox.shrink(),
        reduceMotion: true,
      );
      final reducedPage = BistrePageRoute<void>(
        pageBuilder: (_) => const SizedBox.shrink(),
        reduceMotion: true,
      );
      expect(reducedModal.transitionDuration, Duration.zero);
      expect(reducedModal.reverseTransitionDuration, Duration.zero);
      expect(reducedPage.transitionDuration, Duration.zero);
      expect(reducedPage.reverseTransitionDuration, Duration.zero);

      await pumpFresh(
        tester,
        BistreModalDialog(
          icon: BistreUiIcon.exportIcon,
          title: 'Export Thread',
          closeLabel: 'Close',
          recessedHeader: true,
          onClose: () {},
          reduceMotionOverride: true,
          footer: bistreWrap(
            [
              EngravedButton(
                key: const Key('modal_cancel_btn'),
                label: 'Cancel',
                compact: true,
                quiet: true,
                onPressed: () {},
              ),
              EngravedButton(
                key: const Key('modal_confirm_btn'),
                label: 'Export',
                compact: true,
                primary: true,
                onPressed: () {},
              ),
            ],
            spacing: BistreSpacing.s8,
            alignment: WrapAlignment.end,
            center: true,
          ),
          child: const InkText('Modal content'),
        ),
        settle: true,
      );
      final iconRect = tester.getRect(find.byType(BistreIcon).first);
      final titleRect = tester.getRect(find.text('Export Thread'));
      final closeRect = tester.getRect(iconButtonByLabel('Close'));
      _expectAlignedY([iconRect, titleRect, closeRect]);
      _expectAlignedY([
        tester.getRect(find.byKey(const Key('modal_cancel_btn'))),
        tester.getRect(find.byKey(const Key('modal_confirm_btn'))),
      ]);
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        BistreModalDialog(
          icon: BistreUiIcon.exportIcon,
          title: 'تصدير المحادثة الكاملة',
          closeLabel: 'إغلاق',
          recessedHeader: true,
          onClose: () {},
          reduceMotionOverride: true,
          child: const InkText('محتوى الحوار باللغة العربية'),
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(390, 844),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ThreadExportSheet aligns format and switch rows and fits 200% Arabic RTL with reduced motion',
    (tester) async {
      final gw = RecordingStubGateway();
      await seedConversation(gw, title: 'Quarterly Review');
      final shell = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(shell.dispose);

      await pumpFresh(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1280, 820),
            disableAnimations: true,
          ),
          child: ThreadExportSheet(
            controller: shell.controller,
            onClose: () {},
          ),
        ),
        settle: true,
      );
      final mdRow = find.byKey(
        const ValueKey<String>('export_format_markdown'),
      );
      final mdIcon = tester.getRect(
        find.descendant(of: mdRow, matching: find.byType(BistreIcon)).first,
      );
      final mdTitle = tester.getRect(
        find.descendant(of: mdRow, matching: find.text('Markdown')),
      );
      _expectAlignedY([mdIcon, mdTitle]);

      final switchRow = find.byKey(
        const ValueKey<String>('export_include_thinking'),
      );
      final switchLabel = tester.getRect(
        find.descendant(of: switchRow, matching: find.byType(InkText)).first,
      );
      final switchCtrl = tester.getRect(
        find.descendant(of: switchRow, matching: find.byType(BistreSwitch)),
      );
      _expectAlignedY([switchLabel, switchCtrl]);
      expect(
        find.byKey(const ValueKey<String>('export_format_preview')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('export_format_json')),
      );
      await tester.pump();
      final previewText = tester.widget<InkText>(
        find.byKey(const ValueKey<String>('export_format_preview')),
      );
      expect(previewText.data, contains('"scope":"active_branch"'));
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        ThreadExportSheet(controller: shell.controller, onClose: () {}),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(390, 844),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ShortcutsOverlayParts uses EaseDecoration on rail, aligns rows, and fits 200% Arabic RTL',
    (tester) async {
      const sampleEntry = ShortcutDirectoryEntry(
        id: 'palette',
        section: ShortcutSection.navigation,
        icon: BistreUiIcon.search,
        label: 'Command Palette',
        combo: 'Ctrl+K',
      );
      Widget buildSurface(BuildContext context) {
        final theme = BistreTheme.of(context);
        return SingleChildScrollView(
          child: bistreColumn([
            ShortcutsSectionRail(
              selected: ShortcutSection.navigation,
              counts: const {
                ShortcutSection.all: 10,
                ShortcutSection.navigation: 4,
                ShortcutSection.composer: 3,
                ShortcutSection.conversation: 2,
                ShortcutSection.window: 1,
              },
              onSelected: (_) {},
            ),
            buildEditorialSectionHeader(
              theme: theme,
              label: 'Navigation',
              count: 4,
              showTopDivider: true,
            ),
            buildShortcutDirectoryRow(
              context: context,
              theme: theme,
              entry: sampleEntry,
              query: '',
              isSelected: true,
              showHeader: false,
              showTopDivider: false,
              sectionLabel: 'Navigation',
              sectionCount: 4,
              itemKey: GlobalKey(),
              tileKey: GlobalKey(),
              onTap: () {},
              onHoverEnter: () {},
              reduceMotionOverride: true,
            ),
          ], spacing: 12),
        );
      }

      await pumpFresh(tester, Builder(builder: buildSurface), settle: true);
      expect(
        find.descendant(
          of: find.byType(ShortcutsSectionRail),
          matching: find.byType(EaseDecoration),
        ),
        findsNWidgets(ShortcutSection.values.length),
      );
      final keycapGroup = tester.widget<BistreKeycapGroup>(
        find.byType(BistreKeycapGroup).first,
      );
      expect(keycapGroup.reduceMotionOverride, isTrue);

      final railRow = find.byKey(
        const ValueKey<String>('shortcuts_rail_navigation'),
      );
      final railTexts = find.descendant(
        of: railRow,
        matching: find.byType(InkText),
      );
      _expectAlignedY([
        tester.getRect(railTexts.first),
        tester.getRect(railTexts.last),
      ]);
      final rowIcon = tester.getRect(find.byType(BistreIcon).first);
      final rowKeycap = tester.getRect(find.byType(BistreKeycapGroup).first);
      _expectAlignedY([rowIcon, rowKeycap]);
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        Builder(builder: buildSurface),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(640, 760),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'LightboxImageStage snaps zoom under reduced motion and LightboxTextStage/Index fit 200% Arabic RTL',
    (tester) async {
      final zoom = LightboxZoomController();
      addTearDown(zoom.dispose);
      final missingPath =
          '${Directory.systemTemp.path}/bistre_nonexistent_stage_test.png';

      await pumpFresh(
        tester,
        SizedBox(
          width: 400,
          height: 300,
          child: LightboxImageStage(
            path: missingPath,
            semanticLabel: 'Preview',
            zoomController: zoom,
            reduceMotionOverride: true,
            errorFallback: const InkText.caption('Unavailable'),
          ),
        ),
        settle: true,
      );
      zoom.zoomIn();
      await tester.pump();
      expect(zoom.percent, 125);
      zoom.reset();
      await tester.pump();
      expect(zoom.percent, 100);

      final items = <ComposerAttachment>[
        const ComposerAttachment(
          id: 'a1',
          name: 'report_analysis.dart',
          mimeType: 'text/x-dart',
          path: '/tmp/report_analysis.dart',
          sizeBytes: 2048,
        ),
        const ComposerAttachment(
          id: 'a2',
          name: 'notes.txt',
          mimeType: 'text/plain',
          path: '/tmp/notes.txt',
          sizeBytes: 512,
        ),
      ];
      await pumpFresh(
        tester,
        Column(
          children: [
            const Expanded(
              child: LightboxTextStage(
                text: 'void main() => print("hello");',
                fileName: 'report_analysis.dart',
                truncated: true,
                truncatedNote: 'تم اقتطاع المعاينة',
              ),
            ),
            Expanded(
              child: LightboxAttachmentIndex(
                items: items,
                activeIndex: 0,
                onSelect: (_) {},
              ),
            ),
          ],
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(640, 760),
        settle: true,
      );
      expect(find.byKey(const Key('lightbox_line_gutter')), findsOneWidget);
      expect(find.text('1 / 2'), findsOneWidget);
      expect(languageHintForAttachment('main.rs'), 'rust');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ToolTimelineRow aligns header elements, honors 0ms reduced motion, guards null onOpenLink, and fits 200% Arabic RTL',
    (tester) async {
      expect(countMatchLines('grep', 'No matches found'), 0);
      expect(countMatchLines('history_search', 'line 1\nline 2'), 2);

      const webEntry = ToolActivityEntry(
        id: 'ws1',
        toolName: 'web_search',
        status: 'completed',
        summary: 'Web search',
        argumentsJson: '{"query":"bistre"}',
        outputText: '1. Bistre Docs\nhttps://example.com/docs\n',
        durationMs: 120,
      );
      const runningEntry = ToolActivityEntry(
        id: 'run1',
        toolName: 'shell',
        status: 'running',
        summary: 'Running tests',
        argumentsJson: '{"command":"cargo test"}',
      );
      const failedEntry = ToolActivityEntry(
        id: 'fail1',
        toolName: 'read',
        status: 'failed',
        summary: 'Read failed',
        argumentsJson: '{"path":"missing.rs"}',
        outputText: 'No such file',
        durationMs: 42,
      );
      await pumpFresh(
        tester,
        const SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ToolTimelineRow(entry: webEntry, reduceMotionOverride: true),
              ToolTimelineRow(entry: runningEntry, reduceMotionOverride: true),
              ToolTimelineRow(entry: failedEntry, reduceMotionOverride: true),
            ],
          ),
        ),
        settle: true,
      );
      final slots = find.byKey(const Key('timeline_row_node_slot'));
      expect(slots, findsNWidgets(3));
      final completedSlot = tester.getRect(slots.at(0));
      final runningSlot = tester.getRect(slots.at(1));
      expect(
        (completedSlot.center.dx - runningSlot.center.dx).abs(),
        lessThanOrEqualTo(1.0),
      );

      final firstRow = find.byType(ToolTimelineRow).first;
      final iconRect = tester.getRect(
        find.descendant(of: firstRow, matching: find.byType(BistreIcon)).first,
      );
      final chevronRect = tester.getRect(
        find.descendant(
          of: firstRow,
          matching: find.byType(VSyncDisclosureChevron),
        ),
      );
      _expectAlignedY([iconRect, chevronRect]);
      expect(chevronRect.left, greaterThan(iconRect.right));

      await tester.tap(
        find.descendant(of: firstRow, matching: find.byType(ActivityRowTap)),
      );
      await tester.pump();
      expect(find.byKey(const Key('tool_ledger_guide_rail')), findsOneWidget);
      expect(find.text('Bistre Docs'), findsOneWidget);
      expect(find.byType(PressableArea), findsNothing);
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        const SizedBox(
          width: 420,
          child: ToolTimelineRow(entry: webEntry, reduceMotionOverride: true),
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(520, 640),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioToastOverlayHost purges exiting toasts immediately under disableAnimations',
    (tester) async {
      final gw = RecordingStubGateway();
      await seedConversation(gw, title: 'Toast Check');
      final shell = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(shell.dispose);

      shell.controller.showToast(L10nKey.toastCopied, detail: '12 lines');
      await pumpFresh(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1280, 720),
            disableAnimations: true,
          ),
          child: Builder(
            builder: (context) => Stack(
              fit: StackFit.expand,
              children: [
                buildFolioToastOverlay(
                  BistreTheme.of(context),
                  BistreLocalizations.of(context),
                  shell.controller,
                ),
              ],
            ),
          ),
        ),
        settle: true,
      );
      expect(find.byKey(const Key('folio_toast_surface')), findsOneWidget);
      final toastId = shell.controller.toast.stack.first.id;
      shell.controller.toast.dismissById(toastId);
      await tester.pump();
      expect(find.byKey(const Key('folio_toast_surface')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
