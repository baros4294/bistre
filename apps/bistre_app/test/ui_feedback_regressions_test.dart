import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/engraved_icon.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

class _CountedBox extends StatefulWidget {
  const _CountedBox({required this.onInit, this.child});

  final VoidCallback onInit;
  final Widget? child;

  @override
  State<_CountedBox> createState() => _CountedBoxState();
}

class _CountedBoxState extends State<_CountedBox> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) =>
      widget.child ?? const SizedBox(width: 80, height: 40);
}

double _probeThumbX(WidgetTester tester, Finder sliderFinder) {
  final cp = tester.widget<CustomPaint>(
    find.descendant(of: sliderFinder, matching: find.byType(CustomPaint)).first,
  );
  final painter = cp.painter! as BistreSliderPainter;
  return painter.thumbCenterXForWidth(tester.getSize(sliderFinder).width);
}

void main() {
  testWidgets(
    'TickerMode unfocus flip preserves motion wrapper State plus scroll offset',
    (tester) async {
      var presenceInits = 0, fadeInits = 0, switchInits = 0;
      final tickerOn = ValueNotifier<bool>(true);
      final scroll = ScrollController();
      addTearDown(tickerOn.dispose);
      addTearDown(scroll.dispose);

      await pumpThemed(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: tickerOn,
          builder: (_, enabled, _) => TickerMode(
            enabled: enabled,
            child: FolioPresence(
              visible: true,
              child: FolioFadeSlide(
                fade: true,
                child: FolioSwitchTransition(
                  transitionKey: 'tab-a',
                  child: _CountedBox(
                    onInit: () => presenceInits++,
                    child: _CountedBox(
                      onInit: () => fadeInits++,
                      child: _CountedBox(
                        onInit: () => switchInits++,
                        child: Center(
                          child: SizedBox(
                            width: 300,
                            height: 160,
                            child: SingleChildScrollView(
                              controller: scroll,
                              child: const SizedBox(width: 300, height: 900),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        settle: true,
      );

      scroll.jumpTo(220.0);
      await tester.pump();
      expect(scroll.offset, closeTo(220.0, 0.5));

      tickerOn.value = false;
      await tester.pump();
      tickerOn.value = true;
      await tester.pumpAndSettle();

      expect(presenceInits, 1);
      expect(fadeInits, 1);
      expect(switchInits, 1);
      expect(scroll.offset, closeTo(220.0, 0.5));
    },
  );

  testWidgets('docked SidebarDock resizes content smoothly mid-flight', (
    tester,
  ) async {
    final open = ValueNotifier<bool>(false);
    addTearDown(open.dispose);

    await pumpThemed(
      tester,
      ValueListenableBuilder<bool>(
        valueListenable: open,
        builder: (_, isOpen, _) => SidebarDock(
          open: isOpen,
          minDockedContentWidth: 480,
          sidebarBuilder: (_) => const SizedBox(width: 280),
          child: const SizedBox.expand(key: ValueKey('dock_content')),
        ),
      ),
      size: const Size(1200, 800),
      settle: true,
    );

    final content = find.byKey(const ValueKey('dock_content'));
    expect(tester.getSize(content).width, closeTo(1200.0, 0.5));

    open.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final midWidth = tester.getSize(content).width;
    expect(midWidth, lessThan(1190.0));
    expect(midWidth, greaterThan(925.0));

    await tester.pumpAndSettle();
    expect(tester.getSize(content).width, closeTo(920.0, 0.5));
  });

  testWidgets(
    'BistreSlider tracks smoothly mid-step on drag or horizontal wheel',
    (tester) async {
      var level = 0.0;
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 300,
            child: StatefulBuilder(
              builder: (_, setState) => BistreSlider(
                value: level,
                min: 0,
                max: 6,
                step: 1,
                tickCount: 7,
                semanticsLabel: 'Thinking level',
                onChanged: (next) => setState(() => level = next),
              ),
            ),
          ),
        ),
        size: const Size(480, 120),
        settle: true,
      );

      final slider = find.byType(BistreSlider);
      final startX = _probeThumbX(tester, slider);
      final box = tester.getRect(slider);

      // Drag 25% of one discrete step: quantized level stays 0, yet thumb glides.
      final drag = await tester.startGesture(
        Offset(box.left + startX, box.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(14, 0));
      await tester.pump();
      expect(level, 0.0);
      expect(_probeThumbX(tester, slider), greaterThan(startX + 8.0));
      await drag.up();
      await tester.pumpAndSettle();

      // Continuous horizontal trackpad scroll glides smoothly immediately.
      final beforeScrollX = _probeThumbX(tester, slider);
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: box.center,
          kind: PointerDeviceKind.trackpad,
          scrollDelta: const Offset(12, 0),
        ),
      );
      await tester.pump();
      expect(_probeThumbX(tester, slider), greaterThan(beforeScrollX + 6.0));
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pumpAndSettle();

      // Discrete horizontal mouse wheel notch steps cleanly by +1.
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: box.center,
          scrollDelta: const Offset(40, 0),
        ),
      );
      await tester.pumpAndSettle();
      expect(level, 1.0);
    },
  );

  testWidgets('assistant hover keeps message body fixed at 0.0 px shift', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t = await gw.createThread('Hover Check', 'act');
    await gw.appendNode(threadId: t.id, role: 'user', content: 'Check hover');
    await gw.appendNode(
      threadId: t.id,
      role: 'assistant',
      content: 'Stable reply line',
    );
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    final replyText = find.descendant(
      of: find.byType(FolioMessageFeed),
      matching: find.text('Stable reply line'),
    );
    expect(replyText, findsOneWidget);
    final restY = tester.getTopLeft(replyText).dy;

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(replyText));
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    final hoverY = tester.getTopLeft(replyText).dy;
    expect((hoverY - restY).abs(), closeTo(0.0, 0.01));
  });

  testWidgets('code header strip stays compact at 100% yet scales at 200%', (
    tester,
  ) async {
    Future<double> measureHeader(double scale) async {
      await pumpThemed(
        tester,
        Builder(
          builder: (context) => Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 560,
              child: KeyedSubtree(
                key: const ValueKey('header_strip'),
                child: buildArtifactHeaderStrip(
                  BistreTheme.of(context),
                  icon: BistreUiIcon.code,
                  label: const InkText.caption(
                    'rust (3 lines)',
                    singleLine: true,
                  ),
                  sheetSurface: const Color(0xFFF6F1E7),
                  actions: [
                    BistreIconButton(
                      icon: BistreUiIcon.copy,
                      semanticsLabel: 'Copy',
                      dimension: artifactActionDimension(false),
                      minTapSize: artifactActionDimension(false),
                      onPressed: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        size: const Size(640, 160),
        textScale: scale,
        settle: true,
      );
      expect(tester.takeException(), isNull);
      return tester.getSize(find.byKey(const ValueKey('header_strip'))).height;
    }

    final h100 = await measureHeader(1.0);
    final h200 = await measureHeader(2.0);
    expect(h100, inInclusiveRange(30.0, 40.0));
    expect(h200, greaterThan(h100));
  });

  testWidgets(
    'settings polish: compact adaptive pickers, 3D transfer, flush reset, no badge',
    (tester) async {
      final h = await ShellHarness.pump(
        tester,
        gateway: RecordingStubGateway(seedConnectedOpenAi: true),
      );
      addTearDown(h.dispose);

      // General: compact Interface language dropdown at 100%.
      h.controller.settingsController.openSettings(SettingsTab.general);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final localeDd = find.byKey(const ValueKey('general_language_dropdown'));
      expect(localeDd, findsOneWidget);
      expect(tester.getSize(localeDd).width, lessThanOrEqualTo(190.0));

      // Default models: Default model matches Default provider height.
      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final provH = tester
          .getSize(
            find.byKey(
              const ValueKey('default_models_global_provider_dropdown'),
            ),
          )
          .height;
      final modelH = tester.getSize(find.byType(ModelPickerField).first).height;
      expect((modelH - provH).abs(), lessThanOrEqualTo(2.0));

      // Data tab: raised 3D transfer buttons + flush right reset alignment.
      h.controller.settingsController.openSettings(SettingsTab.data);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      final exportBtn = find.byKey(const Key('data_ledger_export_chats'));
      await scrollSettingsTo(tester, exportBtn);
      expect(tester.widget<EngravedButton>(exportBtn).quiet, isFalse);

      final clearBtn = find.byKey(const Key('storage_delete_all_chats_btn'));
      final resetBtn = find.byKey(const Key('storage_reset_settings_btn'));
      await scrollSettingsTo(tester, resetBtn);
      expect(
        (tester.getRect(clearBtn).right - tester.getRect(resetBtn).right).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(
        h.t(L10nKey.settingsAgentToolAgentDelegate),
        isNot(contains('read')),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
    },
  );

  testWidgets('UnifiedThinkingToolDrawer omits Verified thinking badge', (
    tester,
  ) async {
    await pumpThemed(
      tester,
      SizedBox(
        width: 480,
        child: UnifiedThinkingToolDrawer(
          steps: const <TurnTimelineStep>[
            ThoughtTimelineStep(
              id: 'th-sig',
              index: 0,
              text: 'Reasoning summary.',
              durationMs: 900,
            ),
          ],
          totalDurationMs: 900,
          hasSignature: true,
          reduceMotionOverride: true,
          onCopyCode: (_) {},
        ),
      ),
      settle: true,
    );
    expect(find.textContaining('Verified'), findsNothing);
    expect(find.byType(UnifiedThinkingToolDrawer), findsOneWidget);
  });

  testWidgets(
    'EngravedIcon pre-warmed direct paths survive idle compaction until clear',
    (tester) async {
      IdleMemoryManager.instance.resetForTest();
      EngravedIcon.clearPictureCache();
      addTearDown(() {
        EngravedIcon.clearPictureCache();
        IdleMemoryManager.instance.resetForTest();
      });

      final paths = <String>[
        BistreUiIcon.pin.assetPath,
        BistreUiIcon.settings.assetPath,
      ];
      await tester.runAsync(() async {
        EngravedIcon.schedulePrewarm(paths);
        await EngravedIcon.waitForPendingLoads();
      });
      await tester.pump();

      for (final p in paths) {
        expect(EngravedIcon.debugIsPathCached(p), isTrue);
      }
      await tester.runAsync(
        () => IdleMemoryManager.instance.runIdleCompaction(
          isActive: () => true,
          clearDartCaches: () {},
          reclaimEngineMemory: () async {},
          trimHost: false,
        ),
      );
      for (final p in paths) {
        expect(EngravedIcon.debugIsPathCached(p), isTrue);
      }
      clearEngravedVectorPictureCache();
      for (final p in paths) {
        expect(EngravedIcon.debugIsCached(p), isFalse);
      }
    },
  );
}
