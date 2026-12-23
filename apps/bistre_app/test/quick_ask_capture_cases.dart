import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_app.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_ask_test_cases.dart';

// Minimal valid 1x1 transparent PNG.
final Uint8List _kTinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

void registerQuickAskCaptureTests() {
  testWidgets(
    'QuickAskScreen attaches picked files and screenshots and reports capture failure',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final sampleFile = File('${tmpDir.path}/notes.txt')
        ..writeAsStringSync('log content');
      Uint8List? nextScreenshot = _kTinyPng;
      final (:l10n, :ctrl, gw: _) = await bootQuickAskCtrl(
        dataDir: tmpDir.path,
      );
      await pumpQuickAsk(
        tester,
        l10n: l10n,
        ctrl: ctrl,
        onPickLocalFile: () async => ctrl.attachLocalFile(sampleFile.path),
        onCaptureScreenshot: () async => nextScreenshot,
      );

      await tester.tap(qaIconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(ctrl.attachments.length, 1);
      expect(find.text('notes.txt'), findsOneWidget);

      final screenshotAttached = Completer<void>();
      void onCtrlChange() {
        if (ctrl.attachments.length >= 2 && !screenshotAttached.isCompleted) {
          screenshotAttached.complete();
        }
      }

      ctrl.addListener(onCtrlChange);
      addTearDown(() => ctrl.removeListener(onCtrlChange));

      await tester.tap(qaIconBtn(BistreUiIcon.eye));
      for (var i = 0; i < 50 && !screenshotAttached.isCompleted; i++) {
        await tester.pump();
        await tester.runAsync(
          () => screenshotAttached.future.timeout(
            const Duration(milliseconds: 10),
            onTimeout: () {},
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(ctrl.toast.value?.key, isNull);
      expect(ctrl.attachments.length, 2);
      expect(
        ctrl.attachments.any((a) => a.name.startsWith('screenshot_')),
        isTrue,
      );

      nextScreenshot = null;
      await tester.tap(qaIconBtn(BistreUiIcon.eye));
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.t(L10nKey.quickAskScreenshotFailed)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'BistreQuickAskApp attaches dropped files and decodes screenshot payloads',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_drop_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final dropped = File('${tmpDir.path}/report.log')
        ..writeAsStringSync('trace');
      final (:l10n, :ctrl, gw: _) = await bootQuickAskCtrl();
      tester.view.physicalSize = const Size(420, 380);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        BistreQuickAskApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      const codec = StandardMethodCodec();
      final msg = codec.encodeMethodCall(
        MethodCall('onFilesDropped', <String>[dropped.path]),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'bistre/desktop_host',
        msg,
        (_) {},
      );
      await tester.pumpAndSettle();

      expect(ctrl.attachments.length, 1);
      expect(find.text('report.log'), findsOneWidget);
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(_kTinyPng),
        equals(_kTinyPng),
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(base64Encode(_kTinyPng)),
        equals(_kTinyPng),
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload('not-valid-base64!!!'),
        isNull,
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(
          Uint8List(kMaxPastedImageBytes + 1),
        ),
        isNull,
      );
    },
  );
}
