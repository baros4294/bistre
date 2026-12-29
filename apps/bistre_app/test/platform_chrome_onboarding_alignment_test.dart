import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart' show loadBundledFonts;
import 'support/recording_stub_gateway.dart';
import 'support/test_helpers.dart';

double _vCenter(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAligned(Rect a, Rect b, {String? reason}) {
  expect(
    (_vCenter(a) - _vCenter(b)).abs(),
    lessThanOrEqualTo(1.5),
    reason: reason ?? 'Expected vertical centers within 1.5 dp ($a vs $b)',
  );
}

Future<FolioController> _makeController({
  int threadCount = 2,
  bool seedSearchMessages = false,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  for (var i = 0; i < threadCount; i++) {
    final th = await gw.createThread('Topic $i', 'general');
    if (seedSearchMessages && i < 2) {
      await gw.appendNode(
        threadId: th.id,
        role: i == 0 ? 'assistant' : 'user',
        content: 'Bistre soot and sepia alignment check $i',
      );
    }
  }
  await gw.saveSettings(
    (await gw.loadSettings()).copyWith(reduceMotionOverride: true),
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
  await ctrl.lifecycleController.bootstrap('memory');
  while (ctrl.threadStore.hasMoreThreads) {
    await ctrl.threadController.loadMoreThreads();
  }
  return ctrl;
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'ProviderQuickSetupCard aligns controls within 1.5 dp and renders 200% Arabic RTL with 0 ms motion',
    (tester) async {
      final ctrl = await _makeController();
      addTearDown(ctrl.dispose);

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: ProviderQuickSetupCard(
            controller: ctrl,
            onOpenProviders: () {},
          ),
        ),
        size: const Size(1280, 720),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      _expectAligned(
        tester.getRect(find.byKey(const Key('quick_setup_submit'))),
        tester.getRect(find.byKey(const Key('quick_setup_open_settings'))),
        reason: 'Onboarding footer CTA and settings link must align',
      );
      _expectAligned(
        tester.getRect(find.byType(EngravedIcon).first),
        tester.getRect(find.text('Bistre').first),
        reason: 'Onboarding brand icon and title must align',
      );

      await pumpFresh(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            disableAnimations: true,
            textScaler: TextScaler.linear(2.0),
          ),
          child: SingleChildScrollView(
            child: ProviderQuickSetupCard(
              controller: ctrl,
              onOpenProviders: () {},
            ),
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.pump();
      expect(find.byKey(const Key('quick_setup_submit')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CommandPalette aligns row icon and label, scales 40+ items, and renders 200% Arabic RTL',
    (tester) async {
      final ctrl = await _makeController(threadCount: 40);
      addTearDown(ctrl.dispose);

      await pumpFresh(
        tester,
        CommandPalette(
          controller: ctrl,
          onTriggerFindInChat: () {},
          onTriggerSearch: () {},
          onToggleSidebar: () {},
        ),
        size: const Size(1280, 720),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final counterFinder = find.byKey(
        const ValueKey<String>('palette_match_counter'),
      );
      expect(counterFinder, findsOneWidget);
      final counterText = tester.widget<InkText>(counterFinder).data;
      final total = int.parse(counterText.split('/').last.trim());
      expect(total, greaterThanOrEqualTo(40));
      final row = find.byType(PaletteActionRow).at(1);
      final rowIcon = tester.getRect(
        find.descendant(of: row, matching: find.byType(BistreIcon)).first,
      );
      final firstLabel = tester.getRect(
        find.descendant(of: row, matching: find.byType(RichText)).first,
      );
      _expectAligned(
        rowIcon,
        firstLabel,
        reason: 'Command palette icon and label must align within 1.5 dp',
      );

      await pumpFresh(
        tester,
        CommandPalette(
          controller: ctrl,
          onTriggerFindInChat: () {},
          onTriggerSearch: () {},
          onToggleSidebar: () {},
        ),
        size: const Size(360, 780),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'GlobalSearchModal aligns filter bar within 1.5 dp and clamps 200% Arabic RTL compact height',
    (tester) async {
      final ctrl = await _makeController(
        threadCount: 3,
        seedSearchMessages: true,
      );
      addTearDown(ctrl.dispose);

      await pumpFresh(
        tester,
        GlobalSearchModal(
          controller: ctrl,
          initialQuery: 'Bistre',
          onClose: () {},
          onSelectHit: (_, _) {},
        ),
        size: const Size(1280, 720),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      _expectAligned(
        tester.getRect(find.byKey(const ValueKey('global_search_role_filter'))),
        tester.getRect(find.byKey(const ValueKey('global_search_date_filter'))),
        reason: 'Global search role and date filters must align within 1.5 dp',
      );

      await pumpFresh(
        tester,
        GlobalSearchModal(
          controller: ctrl,
          initialQuery: 'Bistre',
          onClose: () {},
          onSelectHit: (_, _) {},
        ),
        size: const Size(320, 460),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'HoverHint aligns label and keycap within 1.5 dp, snaps in 0 ms under disableAnimations, and handles 200% Arabic RTL',
    (tester) async {
      HoverHint.resetOverlaySuppression();
      addTearDown(HoverHint.resetOverlaySuppression);

      await pumpFresh(
        tester,
        const MediaQuery(
          data: MediaQueryData(size: Size(1280, 720), disableAnimations: true),
          child: Center(
            child: HoverHint(
              message: 'New chat',
              shortcut: 'Ctrl+N',
              child: SizedBox(
                key: Key('hover_hint_target'),
                width: 32,
                height: 32,
              ),
            ),
          ),
        ),
        size: const Size(1280, 720),
      );
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: Offset.zero);
      addTearDown(pointer.removePointer);
      await pointer.moveTo(
        tester.getCenter(find.byKey(const Key('hover_hint_target'))),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('New chat'), findsOneWidget);
      expect(find.byType(BistreKeycapGroup), findsOneWidget);
      _expectAligned(
        tester.getRect(find.text('New chat')),
        tester.getRect(find.byType(BistreKeycapGroup)),
        reason: 'HoverHint label and keycap must align within 1.5 dp',
      );
      expect(HoverHint.dismissActive(), isTrue);
      await tester.pump();
      expect(find.text('New chat'), findsNothing);

      await pumpFresh(
        tester,
        const MediaQuery(
          data: MediaQueryData(
            size: Size(320, 640),
            disableAnimations: true,
            textScaler: TextScaler.linear(2.0),
          ),
          child: Center(
            child: HoverHint(
              message: 'محادثة جديدة سريعة',
              shortcut: 'Ctrl+N',
              child: SizedBox(
                key: Key('hover_hint_rtl_target'),
                width: 32,
                height: 32,
              ),
            ),
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'ar',
      );
      await pointer.moveTo(
        tester.getCenter(find.byKey(const Key('hover_hint_rtl_target'))),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('محادثة جديدة سريعة'), findsOneWidget);
      expect(find.byType(BistreKeycapGroup), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
