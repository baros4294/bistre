import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_plus_control.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/media_options_popover.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart' show tapVisible;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';
import 'composer_notice_fixes_test_cases.dart';
import 'composer_notice_test_cases.dart';
import 'composer_responsive_cases.dart';

Finder _formatChip(String val) => find.descendant(
  of: find.descendant(
    of: find.byType(MediaOptionsControl),
    matching: find.byType(ComposerGhostChip),
  ),
  matching: find.byWidgetPredicate(
    (w) => w is Text && (w.data?.contains(val) ?? false),
  ),
);

RecordingStubGateway _gwWithInfo(EngineModelCatalogInfo info) =>
    RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (_) => info);

void main() {
  test('aspect shapes parse decimals and transparent forces PNG', () {
    expect(aspectOf('16:9'), closeTo(16 / 9, 1e-9));
    expect(aspectOf('9:19.5'), closeTo(9 / 19.5, 1e-9));
    expect(aspectOf('auto'), isNull);
    expect(aspectOf('0:1'), isNull);
    expect(aspectOf('1:2:3'), isNull);
    const base = ImageMediaOptions(outputFormat: 'jpeg');
    final tr = base.copyWith(background: 'transparent');
    expect((tr.background, tr.outputFormat), ('transparent', 'png'));
  });

  test('media numeric parsers reject non-finite and non-positive values', () {
    const badSpeeds = <String>[
      'Infinity',
      '-Infinity',
      'NaN',
      '1e309',
      '-1e309',
      '0',
      '-5',
      '',
    ];
    for (final raw in badSpeeds) {
      expect(parseAudioSpeedMilli(raw), isNull, reason: 'speed "$raw"');
    }
    expect(parseAudioSpeedMilli('1.25'), 1250);
    expect(parseAudioSpeedMilli('0.1'), 250);
    expect(parseAudioSpeedMilli('8'), 4000);

    const badShapes = <String>[
      'Infinity:1',
      '1:Infinity',
      'Infinity:Infinity',
      '-Infinity:9',
      'NaN:9',
      '16:NaN',
      '1e309:1',
      '-1e309:1',
      '1e308:1e-308',
      '0:9',
      '-5:9',
    ];
    for (final shape in badShapes) {
      expect(aspectOf(shape), isNull, reason: 'shape "$shape"');
    }
    final opts = AudioMediaOptions.fromWireMap(const <String, Object?>{
      'speed_milli': double.infinity,
      'duration_s': double.nan,
    });
    expect(opts.speedMilli, isNull);
    expect(opts.durationS, isNull);
  });

  testWidgets(
    'MediaShapeGlyph and audio custom speed ignore non-finite inputs safely',
    (t) async {
      await pumpThemed(
        t,
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            MediaShapeGlyph(aspect: double.infinity),
            MediaShapeGlyph(aspect: double.negativeInfinity),
            MediaShapeGlyph(aspect: double.nan),
            MediaShapeGlyph(aspect: 0),
            MediaShapeGlyph(aspect: -5),
          ],
        ),
        withOverlay: false,
      );
      expect(t.takeException(), isNull);
      for (final finder in find.byType(MediaShapeGlyph).evaluate()) {
        final sz = finder.size!;
        expect(sz.width.isFinite && sz.height.isFinite, isTrue);
      }

      var current = const MediaOptions(
        audio: AudioMediaOptions(speedMilli: 1250),
      );
      var emissions = 0;
      final l10n = await pumpThemed(
        t,
        SizedBox(
          width: 360,
          height: 600,
          child: MediaOptionsPopoverBody(
            info: const EngineModelCatalogInfo(
              writesText: false,
              writesAudio: true,
            ),
            value: current,
            onChanged: (next) {
              emissions++;
              current = next;
            },
          ),
        ),
        settle: true,
      );
      final speedField = find.byType(EditableText).at(1);
      final applyButtons = find.text(l10n.t(L10nKey.chatThinkingCustomApply));
      for (final bad in const <String>[
        'Infinity',
        '-Infinity',
        'NaN',
        '1e309',
      ]) {
        final before = emissions;
        await t.enterText(speedField, bad);
        await t.tap(applyButtons.at(1));
        await t.pump();
        expect(t.takeException(), isNull);
        expect(emissions, greaterThan(before));
        expect(current.audio.speedMilli, isNull);
      }
    },
  );

  testWidgets('image and video media format controls persist selections', (
    t,
  ) async {
    final imgGw = _gwWithInfo(
      const EngineModelCatalogInfo(
        reasoning: true,
        writesImages: true,
        aspectRatios: ['1:1', '16:9', '9:19.5'],
        resolutions: ['1K', '2K'],
      ),
    );
    await withShell(t, gw: imgGw, (s) async {
      expect(find.byType(MediaOptionsControl), findsOne);
      expect(_formatChip('Default'), findsOne);
      await t.tap(find.byType(MediaOptionsControl));
      await t.pumpAndSettle();
      expect(find.text('Shape'), findsOne);
      expect(find.text('Size'), findsOne);
      expect(find.text('Length'), findsNothing);
      await t.tap(
        find.byWidgetPredicate(
          (w) => w is BistreDropdown && w.semanticsLabel == 'Shape',
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('16:9'));
      await t.pumpAndSettle();
      expect(jsonDecode((await imgGw.getKvMeta(MediaOptions.kvKey))!), {
        'image': {'aspect_ratio': '16:9'},
      });
      expect(s.controller.mediaOptions.image.aspectRatio, '16:9');
      expect(_formatChip('16:9'), findsOne);
    });

    final vidGw = _gwWithInfo(
      const EngineModelCatalogInfo(
        writesText: false,
        writesVideo: true,
        aspectRatios: ['9:16'],
        durationsS: [4, 8],
      ),
    );
    await vidGw.setKvMeta(
      MediaOptions.kvKey,
      '{"video":{"aspect_ratio":"16:9"}}',
    );
    await withShell(t, gw: vidGw, (s) async {
      await t.tap(find.byKey(const Key('composer_model_switcher')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('model_picker_reasoning_row')), findsNothing);
      await t.tapAt(const Offset(8, 8));
      await t.pumpAndSettle();
      expect(find.byType(MediaOptionsControl), findsOne);
      expect(s.controller.mediaOptions.video.aspectRatio, '16:9');
      await t.tap(find.byType(MediaOptionsControl));
      await t.pumpAndSettle();
      expect(find.text('Length'), findsOne);
      expect(find.text('Soundtrack'), findsOne);
      final lengthDropdown = find.byWidgetPredicate(
        (w) => w is BistreDropdown && w.semanticsLabel == 'Length',
      );
      await t.ensureVisible(lengthDropdown);
      await t.pumpAndSettle();
      await t.tap(lengthDropdown);
      await t.pumpAndSettle();
      expect(find.text('8 s'), findsOne);
      await t.tap(find.text('8 s'));
      await t.pumpAndSettle();
      expect(s.controller.mediaOptions.video.durationS, 8);
    });
  });

  testWidgets('audio and phone tray media format controls adapt to RTL/200%', (
    t,
  ) async {
    final audGw = _gwWithInfo(
      const EngineModelCatalogInfo(writesText: false, writesAudio: true),
    );
    await withShell(t, gw: audGw, (s) async {
      await t.tap(find.byKey(const Key('composer_model_switcher')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('model_picker_reasoning_row')), findsNothing);
      await t.tapAt(const Offset(8, 8));
      await t.pumpAndSettle();
      expect(find.byType(MediaOptionsControl), findsOne);
      await t.tap(find.byType(MediaOptionsControl));
      await t.pumpAndSettle();
      expect(find.text('Voice'), findsOne);
      expect(find.text('Speed'), findsAtLeastNWidgets(1));
      await t.tap(find.byType(BistreDropdown<int?>).last);
      await t.pumpAndSettle();
      await t.tap(find.text('1.25x').last);
      await t.pumpAndSettle();
      expect(s.controller.mediaOptions.audio.speedMilli, 1250);
    });

    for (final (loc, scale) in const [('ar', 1.0), ('en', 2.0)]) {
      final gw = _gwWithInfo(
        const EngineModelCatalogInfo(
          reasoning: true,
          writesImages: true,
          aspectRatios: ['1:1', '21:9', '9:16'],
          resolutions: ['1K', '2K', '4K'],
          durationsS: [5, 10],
        ),
      );
      await withShell(
        t,
        gw: gw,
        layout: ShellLayout.phone,
        locale: loc,
        scale: scale,
        (_) async {
          expect(find.byKey(const Key('composer_model_switcher')), findsOne);
          expect(find.byType(MediaOptionsControl), findsOne);
          await t.ensureVisible(find.byType(MediaOptionsControl));
          await t.tap(find.byType(MediaOptionsControl));
          await t.pumpAndSettle();
          expect(t.takeException(), isNull);
        },
      );
    }
  });

  testWidgets('Thinking slider Auto/effort, 7 stops, custom, disabled levels', (
    t,
  ) async {
    final gw = _gwWithInfo(
      const EngineModelCatalogInfo(
        reasoning: true,
        effortLevels: ['low', 'medium', 'high'],
      ),
    );
    await withShell(t, gw: gw, (s) async {
      t.view.physicalSize = const Size(1700, 820);
      await t.pumpAndSettle();
      final switcher = find.byKey(const Key('composer_model_switcher'));
      expect(
        t.getSemantics(switcher).label,
        contains(s.t(L10nKey.chatEffortAdaptive)),
      );

      await s.controller.setReasoningEffort('default');
      await t.tap(switcher);
      await t.pumpAndSettle();
      BistreSlider slider() => t.widget<BistreSlider>(
        find.descendant(
          of: find.byType(ThinkingEffortPicker),
          matching: find.byType(BistreSlider),
        ),
      );
      expect(slider().unset, isTrue);
      expect(slider().max, 6);
      final thorough = t.widget<InkText>(
        find.ancestor(
          of: find.text(s.t(L10nKey.chatThinkingThorough)),
          matching: find.byType(InkText),
        ),
      );
      expect(thorough.textAlign, TextAlign.end);

      await s.controller.setReasoningEffort('high');
      await t.pumpAndSettle();
      expect(slider().unset, isFalse);
      expect(slider().valueLabel, s.t(L10nKey.chatEffortHigh));

      slider().onChanged(5);
      await t.pumpAndSettle();
      expect(s.controller.settings.reasoningEffort, 'xhigh');
      expect(
        t.getSemantics(switcher).label,
        contains(s.t(L10nKey.chatEffortExtra)),
      );

      final custom = find.descendant(
        of: find.byType(ThinkingEffortPicker),
        matching: find.byType(EditableText),
      );
      await t.enterText(custom, '16384');
      await t.tap(find.text(s.t(L10nKey.chatThinkingCustomApply)));
      await t.pumpAndSettle();
      expect(s.controller.settings.reasoningEffort, '16384');
      expect(t.getSemantics(switcher).label, contains('Thinking: 16384'));

      await s.controller.toggleDisabledThinkingLevel('minimal');
      await s.controller.toggleDisabledThinkingLevel('max');
      await t.pumpAndSettle();
      expect(slider().max, 4);
    });
  });

  testWidgets('empty intro, inline live status, and Tools dropdown Escape', (
    t,
  ) async {
    await withShell(t, (s) async {
      expect(
        t.getRect(find.text(s.t(L10nKey.chatEmptyIntro))).top,
        greaterThan(120),
      );
      s.controller.openSettings(SettingsTab.defaultModels);
      await t.pumpAndSettle();
      final heading = find.text(
        s.t(L10nKey.settingsDefaultModelsThinkingLevelsHeading),
      );
      await scrollSettingsTo(t, heading);
      expect(heading, findsOne);
      s.controller.closeSettings();
      await t.pumpAndSettle();

      await t.tap(find.byType(ComposerToolsControl));
      await t.pumpAndSettle();
      final toolAccess = find.byKey(
        const ValueKey<String>('composer_tool_access_dropdown'),
      );
      expect(toolAccess, findsOne);
      await t.tap(toolAccess);
      await t.pumpAndSettle();
      final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
      expect(menu, findsOne);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(menu, findsNothing);
      expect(toolAccess, findsOne);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();

      final tid = s.controller.activeThread!.id;
      s.gateway
        ..emit(RunStartedEvent(threadId: tid, nodeId: 'stream-1'))
        ..emit(
          ThinkingDeltaEvent(
            threadId: tid,
            nodeId: 'stream-1',
            delta: 'Checking options',
          ),
        );
      await t.pump(const Duration(milliseconds: 50));
      expect(find.byType(InlineLiveRunStatus), findsOne);
      final statusDy = t.getRect(find.byType(InlineLiveRunStatus)).center.dy;
      final thinkDy = t
          .getRect(find.text(s.t(L10nKey.chatThinkingLabel)))
          .center
          .dy;
      expect((statusDy - thinkDy).abs(), lessThan(16));
      s.gateway.emit(
        RunFinishedEvent(threadId: tid, nodeId: 'stream-1', cancelled: false),
      );
      await t.pumpAndSettle();
    });
  });

  if (!Platform.isLinux) {
    testWidgets('composer adds a folder across layouts, scales, and RTL', (
      t,
    ) async {
      mockHostChannel(
        t,
        (c) => c.method == 'pickLocalFolder' ? r'C:\work\notes' : null,
      );
      for (final (layout, scale, loc) in const [
        (ShellLayout.desktop, 1.0, 'en'),
        (ShellLayout.phone, 2.0, 'en'),
        (ShellLayout.phone, 1.0, 'ar'),
      ]) {
        await withShell(t, layout: layout, scale: scale, locale: loc, (
          s,
        ) async {
          final btn = find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byWidgetPredicate(
              (w) => w is BistreIconButton && w.icon == BistreUiIcon.folder,
            ),
          );
          expect(btn, findsOne);
          expect(t.widget<BistreIconButton>(btn).active, isFalse);
          expect(t.takeException(), isNull);
          await t.tap(btn);
          await t.pumpAndSettle();
          expect(s.controller.threadWorkspaceController.workspaceFolders, [
            r'C:\work\notes',
          ]);
          expect(s.controller.workspaceRootPath, r'C:\work\notes');
          expect(t.widget<BistreIconButton>(btn).active, isTrue);
        });
      }
    });
  }

  testWidgets('sent picture shows as thumbnail, other files as chips', (
    t,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final chat = gw.seedThread(title: 'Files', updatedAtMs: 1000);
    gw.seedNode(
      threadId: chat.id,
      role: 'user',
      content: 'See the chart',
      attachments: const [
        EngineNodeAttachment(
          name: 'chart.png',
          mimeType: 'image/png',
          sizeBytes: 1200,
          blobRelPath: 'attachments/abc.png',
        ),
        EngineNodeAttachment(
          name: 'notes.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 900,
          blobRelPath: 'attachments/def.pdf',
        ),
      ],
    );
    await withShell(t, gw: gw, (s) async {
      await pumpFrames(t, 4);
      expect(find.textContaining('chart.png'), findsNothing);
      expect(find.textContaining('notes.pdf'), findsOne);
      final thumb = find.byType(SentPictureThumb);
      expect(thumb, findsOne);
      expect(find.bySemanticsLabel('chart.png'), findsOne);
      await t.tap(thumb);
      await t.pump();
      final p = s.controller.previewingAttachment;
      expect((p?.name, p?.isImage), ('chart.png', true));
      expect(p?.path, endsWith('abc.png'));
      s.controller.closeAttachmentPreview();
      await t.pump(const Duration(milliseconds: 200));
    });
  });

  testWidgets('streaming trailing actions show Queue, Send now, Stop', (
    t,
  ) async {
    final ctrl = TextEditingController(text: 'follow up');
    addTearDown(ctrl.dispose);
    var queued = 0;
    var steered = 0;
    var stopped = 0;
    await pumpThemed(
      t,
      Center(
        child: ComposerDesktopTrailingActions(
          textController: ctrl,
          hasAttachments: false,
          streaming: true,
          dictating: false,
          canDictate: true,
          canCaptureMic: false,
          liveVoiceActive: false,
          onSend: () => queued++,
          onSteerNow: () => steered++,
          onStop: () => stopped++,
          onDictate: () {},
          onToggleLive: () {},
        ),
      ),
      settle: true,
    );
    final q = t.widget<ComposerCircleAction>(
      find.byKey(const ValueKey('composer_queue')),
    );
    final steer = t.widget<EngravedButton>(
      find.byKey(const ValueKey('composer_steer_now')),
    );
    final stop = t.widget<ComposerCircleAction>(
      find.byKey(const ValueKey('composer_stop')),
    );
    expect(q.icon, BistreUiIcon.queue);
    expect(steer.primary, isTrue);
    expect((stop.icon, stop.danger), (BistreUiIcon.stop, true));
    expect(
      find.byWidgetPredicate(
        (w) => w is ComposerCircleAction && w.icon == BistreUiIcon.send,
      ),
      findsNothing,
    );
    await t.tap(find.byKey(const ValueKey('composer_queue')));
    await t.tap(find.byKey(const ValueKey('composer_steer_now')));
    await t.tap(find.byKey(const ValueKey('composer_stop')));
    expect((queued, steered, stopped), (1, 1, 1));
  });

  testWidgets('Composer placeholder, circular Send, and tool access presets', (
    t,
  ) async {
    await withShell(t, layout: ShellLayout.phone, (s) async {
      final ctrl = s.controller;
      expect(
        find.text('Ask anything, / for commands, @ for context...'),
        findsOne,
      );
      expect(find.bySemanticsLabel('Pin chat'), findsNothing);
      if (BistreDesktopHost.canDictateOrCaptureMic) {
        expect(
          iconButtonByLabel(s.t(L10nKey.composerVoiceDictate)),
          findsOneWidget,
        );
      }
      expect(
        t
            .widget<ComposerCircleAction>(find.byType(ComposerCircleAction))
            .primary,
        isFalse,
      );
      await t.enterText(find.byKey(const Key('composer_input')), 'Hello');
      await t.pump();
      expect(
        t
            .widget<ComposerCircleAction>(find.byType(ComposerCircleAction))
            .primary,
        isTrue,
      );

      await ctrl.assistantCatalogController.setEffectiveTrustPreset('off');
      expect(ctrl.assistantCatalogController.effectiveTrustPreset, 'off');
      await ctrl.assistantCatalogController.setEffectiveWebSearchEndpoint(
        'duckduckgo',
      );
      expect(
        ctrl.assistantCatalogController.effectiveTrustPreset,
        'guided_craft',
      );
      expect(
        ctrl.assistantCatalogController.effectiveWebSearchEndpoint,
        'duckduckgo',
      );

      await ctrl.assistantCatalogController.saveAssistantTools(
        ctrl.activeAssistant!.id,
        const AssistantToolConfig(
          trustPreset: 'unchained_sandbox',
          webSearchEndpoint: '',
        ),
      );
      expect(
        ctrl.assistantCatalogController.activeAssistantHasToolOverrides,
        isTrue,
      );
      expect(
        ctrl.assistantCatalogController.effectiveTrustPreset,
        'unchained_sandbox',
      );
      expect(
        ctrl.assistantCatalogController.effectiveWebSearchEndpoint,
        isEmpty,
      );

      expect(await ctrl.resetUserSettings(), isTrue);
      expect(s.gateway.callsTo('resetUserSettings'), hasLength(1));
      expect(ctrl.toast.value?.key, L10nKey.toastSettingsReset);
    });
  });

  testWidgets(
    'Project chat composer folder button picks folder inline; Tools popover shows only execution controls',
    (t) async {
      const desktopHostChannel = MethodChannel('bistre/desktop_host');
      const nextPick = '/books/picked-from-composer';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            desktopHostChannel,
            (call) async => call.method == 'pickLocalFolder' ? nextPick : null,
          );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(desktopHostChannel, null),
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;

        ComposerGhostChip toolsChip() => t.widget<ComposerGhostChip>(
          find.descendant(
            of: find.byType(ComposerToolsControl),
            matching: find.byType(ComposerGhostChip),
          ),
        );
        expect(toolsChip().active, isFalse);

        await tapSettled(t, find.byType(ComposerToolsControl));
        expect(
          find.byKey(const ValueKey<String>('composer_tool_access_dropdown')),
          findsOneWidget,
        );
        expect(find.text(s.t(L10nKey.chatToolsWebSearch)), findsOneWidget);
        expect(find.text(s.t(L10nKey.modeAct)), findsOneWidget);
        expect(find.byType(ComposerPlusControl), findsOneWidget);

        await c.assistantCatalogController.setEffectiveWebSearchEndpoint(
          'auto',
        );
        await t.pumpAndSettle();
        expect(toolsChip().active, isTrue);
      });
    },
  );

  testWidgets(
    'ComposerToolbar renders cleanly across 720dp, 960dp, 1280dp, and 200% text scale',
    (t) async {
      for (final (width, scale) in const [
        (720.0, 1.0),
        (960.0, 1.0),
        (1280.0, 1.0),
        (720.0, 2.0),
        (960.0, 2.0),
      ]) {
        await withShell(t, scale: scale, (s) async {
          t.view.physicalSize = Size(width, 820);
          await t.pumpAndSettle();
          expect(find.byType(ComposerToolsControl), findsOneWidget);
          expect(
            find.byKey(const ValueKey<String>('composer_plan_mode_pill')),
            findsNothing,
          );
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'Phone 360dp composer dock uses compact tools trigger and pins gauge on the right',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        t.view.physicalSize = const Size(360, 780);
        await t.pumpAndSettle();

        final composer = find.byType(FolioComposer);
        final modelFinder = find.descendant(
          of: composer,
          matching: find.byKey(const Key('composer_model_switcher')),
        );
        final toolsFinder = find.descendant(
          of: composer,
          matching: find.byType(ComposerToolsControl),
        );
        final plusFinder = find.descendant(
          of: composer,
          matching: find.byType(ComposerPlusControl),
        );
        final gaugeFinder = find.descendant(
          of: composer,
          matching: find.byType(ContextGaugeRing),
        );
        expect(modelFinder, findsOneWidget);
        expect(plusFinder, findsOneWidget);
        expect(toolsFinder, findsOneWidget);
        expect(gaugeFinder, findsOneWidget);
        expect(t.widget<ComposerToolsControl>(toolsFinder).compact, isTrue);

        final modelRect = t.getRect(modelFinder);
        final plusRect = t.getRect(plusFinder);
        final toolsRect = t.getRect(toolsFinder);
        final gaugeRect = t.getRect(gaugeFinder);
        expect(gaugeRect.left, greaterThanOrEqualTo(modelRect.right));
        expect(gaugeRect.left, greaterThanOrEqualTo(toolsRect.right));
        expect((gaugeRect.center.dy - modelRect.center.dy).abs(), lessThan(24));
        expect(toolsRect.top, greaterThanOrEqualTo(modelRect.bottom - 2));
        expect((plusRect.center.dy - toolsRect.center.dy).abs(), lessThan(4));
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ComposerPlusControl groups file, folder, slash commands, and context mentions on desktop and mobile',
    (t) async {
      await withShell(t, (s) async {
        await tapSettled(t, find.byKey(const Key('composer_plus_button')));
        expect(find.byKey(const Key('composer_plus_menu')), findsOneWidget);
        expect(find.text(s.t(L10nKey.composerAttachFile)), findsOneWidget);
        expect(find.text(s.t(L10nKey.settingsAgentAddFolder)), findsOneWidget);
        expect(find.text(s.t(L10nKey.composerSlashTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.composerMentionTitle)), findsOneWidget);

        await tapSettled(t, find.byKey(const Key('composer_plus_slash')));
        expect(find.byKey(const Key('composer_plus_menu')), findsNothing);
        expect(find.byType(ComposerTriggerMenu), findsOneWidget);
        expect(find.text('/clear'), findsOneWidget);

        await t.enterText(find.byKey(const Key('composer_input')), 'Review');
        await t.pumpAndSettle();
        await tapSettled(t, find.byKey(const Key('composer_plus_button')));
        await tapSettled(t, find.byKey(const Key('composer_plus_mention')));
        expect(find.byType(ComposerTriggerMenu), findsOneWidget);
        expect(find.text('@diff'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ComposerPlusControl opens cleanly on mobile 360dp at 200% text scale and Arabic RTL',
    (t) async {
      for (final (locale, scale) in const [('en', 1.0), ('ar', 2.0)]) {
        await withShell(
          t,
          layout: ShellLayout.phone,
          locale: locale,
          scale: scale,
          (s) async {
            t.view.physicalSize = const Size(360, 780);
            await t.pumpAndSettle();
            expect(
              find.byKey(const Key('composer_model_switcher')),
              findsOneWidget,
            );
            await tapSettled(t, find.byKey(const Key('composer_plus_button')));
            expect(find.byKey(const Key('composer_plus_menu')), findsOneWidget);
            expect(find.text(s.t(L10nKey.composerAttachFile)), findsOneWidget);
            expect(
              find.text(s.t(L10nKey.settingsAgentAddFolder)),
              findsOneWidget,
            );
            expect(find.text(s.t(L10nKey.composerSlashTitle)), findsOneWidget);
            expect(
              find.text(s.t(L10nKey.composerMentionTitle)),
              findsOneWidget,
            );
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );

  registerComposerNoticeTests();
  registerComposerNoticeFixTests();

  testWidgets(
    'Settings Storage exposes full archive export and import buttons',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('bistre_export_ins_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final saves = <Map<String, Object?>>[];
      mockHostChannel(t, (call) {
        if (call.method == 'saveLocalFile') {
          final args = Map<String, Object?>.from(call.arguments as Map);
          saves.add(args);
          return '${dir.path}/${args['defaultName'] ?? 'out.txt'}';
        }
        return call.method == 'commitSavedFile' ? true : null;
      });
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
      gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
      await withShell(t, gw: gw, (s) async {
        s.controller.openSettings(SettingsTab.data);
        await t.pumpAndSettle();
        await tapVisible(
          t,
          find.text(s.t(L10nKey.settingsSubtabUpdatesStorageBackup)),
        );
        expect(
          find.text(s.t(L10nKey.settingsStorageExportAll)),
          findsOneWidget,
        );
        expect(
          find.text(s.t(L10nKey.settingsStorageImportChats)),
          findsOneWidget,
        );
        for (final fmt in ChatExportFormat.values) {
          expect(find.text(s.t(fmt.inspectorKey)), findsNothing);
        }
        expect(find.text(s.t(L10nKey.paletteExportChat)), findsNothing);
        await tapVisible(t, find.text(s.t(L10nKey.settingsStorageExportAll)));
        expect(
          (saves.last['filterLabel'], saves.last['filterSpec']),
          (s.t(L10nKey.fileFilterZip), '*.zip'),
        );
      });
    },
  );

  registerComposerResponsiveCases();
}
