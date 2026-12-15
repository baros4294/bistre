import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

/// The Format chip's label, full (`Format: 16:9`) or short (`16:9`) as the width allows.
Finder chip(String value) => find.descendant(
  of: find.descendant(
    of: find.byType(MediaOptionsControl),
    matching: find.byType(ComposerGhostChip),
  ),
  matching: find.byWidgetPredicate(
    (w) => w is Text && (w.data?.contains(value) ?? false),
  ),
);

void main() {
  test('shapes parse with decimals and reject anything else', () {
    expect(aspectOf('16:9'), closeTo(16 / 9, 1e-9));
    expect(aspectOf('9:19.5'), closeTo(9 / 19.5, 1e-9));
    expect(aspectOf('auto'), isNull);
    expect(aspectOf('0:1'), isNull);
    expect(aspectOf('1:2:3'), isNull);
  });

  test('transparent image background coerces JPEG to PNG cleanly', () {
    const base = ImageMediaOptions(outputFormat: 'jpeg');
    final withTransparent = base.copyWith(background: 'transparent');
    expect(withTransparent.background, 'transparent');
    expect(withTransparent.outputFormat, 'png');
  });

  testWidgets(
    'a model that thinks and draws shows both controls; modality-scoped format is saved',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true)
        ..modelInfo = const EngineModelCatalogInfo(
          reasoning: true,
          writesImages: true,
          aspectRatios: <String>['1:1', '16:9', '9:19.5'],
          resolutions: <String>['1K', '2K'],
        );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      expect(find.byType(ThinkingControl), findsOneWidget);
      expect(find.byType(MediaOptionsControl), findsOneWidget);
      expect(chip('Default'), findsOneWidget);

      await tester.tap(find.byType(MediaOptionsControl));
      await tester.pumpAndSettle();
      expect(find.text('Shape'), findsOneWidget);
      expect(find.text('Size'), findsOneWidget);
      expect(find.text('Length'), findsNothing);
      await tester.tap(find.text('16:9'));
      await tester.pumpAndSettle();
      expect(
        jsonDecode((await gw.getKvMeta(MediaOptions.kvKey))!),
        <String, Object?>{
          'image': <String, Object?>{'aspect_ratio': '16:9'},
        },
      );
      expect(shell.controller.mediaOptions.image.aspectRatio, '16:9');
      expect(chip('16:9'), findsOneWidget);
      await tester.pump(const Duration(seconds: 9));
    },
  );

  testWidgets(
    'a video model hides Thinking, migrates legacy JSON, and supports custom length',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true)
        ..modelInfo = const EngineModelCatalogInfo(
          writesText: false,
          writesVideo: true,
          aspectRatios: <String>['9:16'],
          durationsS: <int>[4, 8],
        );
      await gw.setKvMeta(MediaOptions.kvKey, '{"aspect_ratio":"16:9"}');
      final shell = await ShellHarness.pump(tester, gateway: gw);
      expect(find.byType(ThinkingControl), findsNothing);
      expect(find.byType(MediaOptionsControl), findsOneWidget);
      expect(shell.controller.mediaOptions.video.aspectRatio, '16:9');

      await tester.tap(find.byType(MediaOptionsControl));
      await tester.pumpAndSettle();
      expect(find.text('8 s'), findsOneWidget);
      expect(find.text('Soundtrack'), findsOneWidget);
      await tester.tap(find.text('8 s'));
      await tester.pumpAndSettle();
      expect(shell.controller.mediaOptions.video.durationS, 8);
      await tester.pump(const Duration(seconds: 9));
    },
  );

  testWidgets(
    'an audio model exposes Format controls even when catalog extras are empty',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true)
        ..modelInfo = const EngineModelCatalogInfo(
          writesText: false,
          writesAudio: true,
        );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      expect(find.byType(ThinkingControl), findsNothing);
      expect(find.byType(MediaOptionsControl), findsOneWidget);
      await tester.tap(find.byType(MediaOptionsControl));
      await tester.pumpAndSettle();
      expect(find.text('Voice'), findsOneWidget);
      expect(find.text('Speed'), findsAtLeastNWidgets(1));
      await tester.tap(find.text('1.25x'));
      await tester.pumpAndSettle();
      expect(shell.controller.mediaOptions.audio.speedMilli, 1250);
      await tester.pump(const Duration(seconds: 9));
    },
  );

  for (final (locale, scale) in <(String, double)>[('ar', 1.0), ('en', 2.0)]) {
    testWidgets('the phone tray holds both controls ($locale, ${scale}x)', (
      tester,
    ) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true)
        ..modelInfo = const EngineModelCatalogInfo(
          reasoning: true,
          writesImages: true,
          aspectRatios: <String>['1:1', '21:9', '9:16'],
          resolutions: <String>['1K', '2K', '4K'],
          durationsS: <int>[5, 10],
        );
      await ShellHarness.pump(
        tester,
        gateway: gw,
        layout: ShellLayout.phone,
        locale: locale,
        textScale: scale,
      );
      await tester.tap(find.byType(ComposerTrayToggle));
      await tester.pumpAndSettle();
      expect(find.byType(ThinkingControl), findsOneWidget);
      expect(find.byType(MediaOptionsControl), findsOneWidget);
      await tester.ensureVisible(find.byType(MediaOptionsControl));
      await tester.tap(find.byType(MediaOptionsControl));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 9));
    });
  }

  testWidgets(
    'Thinking picker keeps all 7 stops unfiltered by catalog, supports custom input, right-aligns More thorough, and honors Settings disabled levels',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true)
        ..modelInfo = const EngineModelCatalogInfo(
          reasoning: true,
          effortLevels: <String>['low', 'medium', 'high'],
        );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      await tester.tap(find.byType(ThinkingControl));
      await tester.pumpAndSettle();
      // Catalog effortLevels no longer cap the slider: all 7 stops (Off..Max) are available.
      final slider = tester.widget<BistreSlider>(find.byType(BistreSlider));
      expect(slider.max, 6);
      // "More thorough" caption aligns to the trailing edge.
      final thoroughText = tester.widget<InkText>(
        find.ancestor(
          of: find.text(shell.t(L10nKey.chatThinkingThorough)),
          matching: find.byType(InkText),
        ),
      );
      expect(thoroughText.textAlign, TextAlign.end);
      // Custom thinking input applies arbitrary token budget or level string.
      final customField = find.descendant(
        of: find.byType(ThinkingEffortPicker),
        matching: find.byType(EditableText),
      );
      await tester.enterText(customField, '16384');
      await tester.tap(find.text(shell.t(L10nKey.chatThinkingCustomApply)));
      await tester.pumpAndSettle();
      expect(shell.controller.settings.reasoningEffort, '16384');
      expect(find.text('Thinking: 16384'), findsOneWidget);

      // Disabling stops in Settings hides them from the slider while keeping Adaptive & custom.
      await shell.controller.toggleDisabledThinkingLevel('minimal');
      await shell.controller.toggleDisabledThinkingLevel('max');
      await tester.pumpAndSettle();
      expect(tester.widget<BistreSlider>(find.byType(BistreSlider)).max, 4);
      await tester.pump(const Duration(seconds: 9));
    },
  );

  testWidgets(
    'empty chat intro sits near the top of the reading pane and live status sits inline beside the assistant title',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final shell = await ShellHarness.pump(tester, gateway: gw);
      final introRect = tester.getRect(
        find.text(shell.t(L10nKey.chatEmptyIntro)),
      );
      // Empty chat intro sits gently centered above the composer (ADR-0022).
      expect(introRect.top, greaterThan(120));

      // Stream a reply and confirm InlineLiveRunStatus mounts beside the assistant title.
      shell.controller.openSettings();
      await tester.pumpAndSettle();
      final thinkingHeading = find.text(
        shell.t(L10nKey.settingsDefaultModelsThinkingLevelsHeading),
      );
      await scrollSettingsTo(tester, thinkingHeading);
      expect(thinkingHeading, findsOneWidget);
      shell.controller.closeSettings();
      await tester.pumpAndSettle();

      final tid = shell.controller.activeThread!.id;
      gw.emit(RunStartedEvent(threadId: tid, nodeId: 'stream-1'));
      gw.emit(
        ThinkingDeltaEvent(
          threadId: tid,
          nodeId: 'stream-1',
          delta: 'Checking options',
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(InlineLiveRunStatus), findsOneWidget);
      final statusRect = tester.getRect(find.byType(InlineLiveRunStatus));
      final thinkingRect = tester.getRect(
        find.text(shell.t(L10nKey.chatThinkingLabel)),
      );
      expect(
        (statusRect.center.dy - thinkingRect.center.dy).abs(),
        lessThan(16),
        reason: 'live status must align inline inside the Thinking drawer row',
      );
      gw.emit(
        RunFinishedEvent(threadId: tid, nodeId: 'stream-1', cancelled: false),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 9));
    },
  );
}
