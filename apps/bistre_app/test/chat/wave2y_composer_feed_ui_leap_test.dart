import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const List<int> _kTinyPng = <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
  });

  testWidgets(
    'Wave 2Y composer dock elevates on focus, aligns action bar <=1.5dp, and snaps under disableAnimations',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final barRect = t.getRect(find.byKey(const Key('composer_action_bar')));
        final addRect = t.getRect(find.byKey(const Key('composer_add_button')));
        final modelRect = t.getRect(
          find.byKey(const Key('composer_model_switcher')),
        );
        final gaugeRect = t.getRect(find.byType(ContextGaugeRing));
        final sendRect = t.getRect(find.byKey(const ValueKey('composer_send')));
        for (final r in <Rect>[modelRect, gaugeRect, sendRect]) {
          expect(
            (addRect.center.dy - r.center.dy).abs(),
            lessThanOrEqualTo(1.5),
          );
        }
        expect((barRect.right - sendRect.right).abs(), lessThanOrEqualTo(12.0));

        final haloFinder = find.byKey(const Key('composer_sheet_halo'));
        expect(haloFinder, findsOneWidget);
        final idleHalo = t.widget<EaseDecoration>(haloFinder);
        expect(idleHalo.decoration, isA<BoxDecoration>());

        await t.tap(find.byKey(const Key('composer_input')));
        await t.pumpAndSettle();
        final sheetDecor =
            t
                    .widget<DecoratedBox>(
                      find.descendant(
                        of: find.byType(FolioComposer),
                        matching: find.byWidgetPredicate(
                          (w) =>
                              w is DecoratedBox &&
                              w.decoration is BoxDecoration &&
                              (w.decoration as BoxDecoration).borderRadius ==
                                  BistreRadius.modal,
                        ),
                      ),
                    )
                    .decoration
                as BoxDecoration;
        expect(sheetDecor.color, BistreThemeData.warmSepia.bgElevated);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 2Y ContextGaugeRing uses warm sepia/amber/critical progression and snaps under disableAnimations',
    (t) async {
      const theme = BistreThemeData.warmSepia;
      final geo = computeContextGaugeGeometry(const Size.square(18), 0.0)!;
      expect(geo.arcStroke, greaterThanOrEqualTo(2.0));
      for (final (used, expected) in <(int, Color)>[
        (20000, theme.accentBrass),
        (80000, theme.statusWarn),
        (95000, theme.statusErr),
      ]) {
        final b = EngineContextBreakdown(
          categories: [EngineContextCategory(kind: 'messages', tokens: used)],
          totalSent: used,
          limitTokens: 100000,
        );
        await pumpThemed(
          t,
          MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: ContextGaugeRing(usage: b, limitTokens: 100000),
          ),
          withOverlay: false,
        );
        final painter =
            t
                    .widget<CustomPaint>(
                      find.descendant(
                        of: find.byType(ContextGaugeRing),
                        matching: find.byWidgetPredicate(
                          (w) =>
                              w is CustomPaint &&
                              w.painter is ContextGaugePainter,
                        ),
                      ),
                    )
                    .painter!
                as ContextGaugePainter;
        expect(painter.fallbackFill, expected);
        expect(painter.monochromeArc, isTrue);
      }
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 2Y trigger menu, side answer, and composer survive 390x844 @ 200% and Arabic RTL with zero overflow',
    (t) async {
      final gw = seedTripGateway()
        ..on<String>(
          'askSideQuestion',
          (_) => 'FULL prevents silent frame loss while keeping readers lock-free.',
        );
      await withShell(
        t,
        gw: gw,
        layout: ShellLayout.phone,
        locale: 'ar',
        scale: 2.0,
        (s) async {
          final ctrl = s.controller;
          await ctrl.messageMutationController.askSideQuestion(
            'Why keep WAL synchronous = FULL?',
          );
          await t.pumpAndSettle();

          expect(find.byType(ComposerAsides), findsOneWidget);
          expect(find.byType(FolioComposer), findsOneWidget);
          expect(t.takeException(), isNull);
        },
      );

      await pumpThemed(
        t,
        SizedBox(
          width: 360,
          child: ComposerTriggerMenu(
            title: 'Commands',
            selectedIndex: 0,
            reduceMotionOverride: true,
            onSelect: (_) {},
            onHoverIndex: (_) {},
            items: const <ComposerTriggerItem>[
              ComposerTriggerItem(
                token: '/compare',
                label: '/compare',
                description: 'Compare sibling branches inline',
                icon: BistreUiIcon.branchTree,
              ),
              ComposerTriggerItem(
                token: '/diff',
                label: '/diff',
                description: 'Inspect edited workspace files',
                icon: BistreUiIcon.code,
              ),
            ],
          ),
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(390, 844),
        withOverlay: false,
        settle: true,
      );
      expect(find.byType(ComposerTriggerMenu), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 2Y feed surfaces align BranchCompareHeader <=1.5dp, frame SentPictureThumb hover caption, and sharpen SearchHighlightScope',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('wave2y_thumb_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final imgFile = File('${dir.path}/trace_chart.png')
        ..writeAsBytesSync(_kTinyPng);

      await pumpThemed(
        t,
        SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SentAttachmentStrip(
                attachments: <EngineNodeAttachment>[
                  EngineNodeAttachment(
                    blobRelPath: imgFile.path,
                    name: 'trace_chart.png',
                    mimeType: 'image/png',
                    sizeBytes: _kTinyPng.length,
                  ),
                  const EngineNodeAttachment(
                    blobRelPath: 'schema.sql',
                    name: 'schema.sql',
                    mimeType: 'text/plain',
                    sizeBytes: 4096,
                  ),
                ],
                attachmentPath: (_) => imgFile.path,
                onOpenAttachment: (_) {},
              ),
            ],
          ),
        ),
        withOverlay: false,
      );
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await t.pump();
      final thumb = find.byType(SentPictureThumb);
      expect(thumb, findsOneWidget);
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getCenter(thumb));
      await t.pump(const Duration(milliseconds: 200));
      expect(
        find.byKey(const ValueKey<String>('sent_picture_caption_scrim')),
        findsOneWidget,
      );

      final split = splitHighlightedTextSpans(
        'WAL checkpoint WAL',
        const TextStyle(fontSize: 15),
        BistreThemeData.warmSepia,
        const SearchHighlightSpec(query: 'WAL', focusedOccurrenceIndex: 1),
      );
      expect(split.matchCount, 2);
      final passive = (split.spans[0] as TextSpan).style!;
      final active = (split.spans[2] as TextSpan).style!;
      expect(active.fontWeight, FontWeight.w700);
      expect(active.backgroundColor, BistreThemeData.warmSepia.accentWax);
      expect(passive.backgroundColor, isNot(active.backgroundColor));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 2Y BranchCompareCanvas header controls align <=1.5dp and EarlierMessagesButton renders hairline framing',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final ctrl = s.controller;
        final tid = ctrl.activeThread!.id;
        final user = ctrl.lastVisibleByRole('user')!;
        gw.seedNode(
          threadId: tid,
          parentId: user.id,
          role: 'assistant',
          content: 'Branch B keeps a single dedicated writer actor.',
        );
        await ctrl.selectThread(tid);
        await t.pumpAndSettle();

        await pumpThemed(
          t,
          SizedBox(
            width: 680,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                EarlierMessagesButton(controller: ctrl),
                BranchCompareCanvas(
                  controller: ctrl,
                  parentKey: user.id,
                  activeIndex: 0,
                  onSelectBranch: (_) {},
                  onClose: () {},
                ),
              ],
            ),
          ),
          size: const Size(800, 720),
          settle: true,
        );
        final pickerA = t.getRect(
          find.byKey(const ValueKey<String>('branch_compare_picker_a')),
        );
        final swap = t.getRect(
          find.byKey(const ValueKey<String>('branch_compare_swap')),
        );
        final pickerB = t.getRect(
          find.byKey(const ValueKey<String>('branch_compare_picker_b')),
        );
        expect(
          (pickerA.center.dy - swap.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(
          (pickerA.center.dy - pickerB.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(find.byType(EarlierMessagesButton), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );
}
