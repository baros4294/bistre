import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'plan_mode_test_cases.dart';

Finder _composerInput() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

Future<void> _compose(WidgetTester t, String text, int composing) async {
  t.testTextInput.updateEditingValue(
    TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: TextRange(start: text.length - composing, end: text.length),
    ),
  );
  await t.pump();
}

Future<void> _commitIme(WidgetTester t, String text) async {
  t.testTextInput.updateEditingValue(
    TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    ),
  );
  await t.pump();
}

Future<void> _waitAttachments(
  WidgetTester t,
  FolioController ctrl,
  int count,
) async {
  final deadline = Stopwatch()..start();
  while (ctrl.attachments.length < count &&
      deadline.elapsed < const Duration(seconds: 5)) {
    await t.runAsync(() => Future<void>(() {}));
    await t.pump();
  }
  expect(ctrl.attachments.length, greaterThanOrEqualTo(count));
}

void main() {
  testWidgets('desktop and Arabic 200% keep toolbar in one row', (t) async {
    for (final (scale, locale, rtl) in const [
      (1.0, 'en', false),
      (2.0, 'en', false),
      (2.0, 'ar', true),
    ]) {
      await withShell(t, scale: scale, locale: locale, (s) async {
        final addBtn = t.getCenter(find.byType(ComposerAddControl));
        final send = t.getCenter(
          find.bySemanticsLabel(s.t(L10nKey.shellComposerSend)),
        );
        expect(send.dy, closeTo(addBtn.dy, 4));
        if (rtl) expect(send.dx, lessThan(addBtn.dx));
      });
    }
  });

  testWidgets(
    'phone shows expanded desktop-style composer dock at 100% and 200% text',
    (t) async {
      for (final scale in const [1.0, 2.0]) {
        await withShell(t, layout: ShellLayout.phone, scale: scale, (s) async {
          final field = t.getRect(find.byKey(const Key('composer_input')));
          final addBtn = t.getRect(find.byType(ComposerAddControl));
          final model = t.getRect(
            find.byKey(const Key('composer_model_switcher')),
          );
          final send = t.getRect(find.byType(ComposerCircleAction));
          expect(addBtn.top, greaterThanOrEqualTo(field.bottom - 1));
          expect(model.top, greaterThanOrEqualTo(field.bottom - 1));
          expect(send.top, greaterThanOrEqualTo(field.bottom - 1));
          expect(find.byType(ComposerAddControl).hitTestable(), findsOne);
          expect(
            find.byKey(const Key('composer_model_switcher')).hitTestable(),
            findsOne,
          );
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'default and wide desktop keep model switcher and send aligned in one row',
    (t) async {
      await withShell(t, (s) async {
        await t.pumpAndSettle();
        final send = find.bySemanticsLabel(s.t(L10nKey.shellComposerSend));
        final switcher = find.byKey(const Key('composer_model_switcher'));
        expect(
          t.getSemantics(switcher).label,
          contains(s.t(L10nKey.chatEffortAdaptive)),
        );
        expect(t.getCenter(send).dy, closeTo(t.getCenter(switcher).dy, 1.5));

        t.view.physicalSize = const Size(2040, 1290);
        await t.pumpAndSettle();
        await t.pumpAndSettle();
        expect(t.getCenter(send).dy, closeTo(t.getCenter(switcher).dy, 1.5));

        await s.controller.setReasoningEffort('xhigh');
        await t.pumpAndSettle();
        await t.pumpAndSettle();
        expect(
          t.getSemantics(switcher).label,
          contains(s.t(L10nKey.chatEffortExtra)),
        );
        expect(t.getCenter(send).dy, closeTo(t.getCenter(switcher).dy, 1.5));
      });
    },
  );

  testWidgets(
    'composer + menu groups file, folder, slash commands, mentions, and Tools sub-panel',
    (t) async {
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_add_button')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('composer_add_attach_file')), findsOne);
        expect(find.byKey(const Key('composer_add_folder')), findsOne);
        expect(find.byKey(const Key('composer_add_slash')), findsOne);
        expect(find.byKey(const Key('composer_add_mention')), findsOne);
        expect(find.byKey(const Key('composer_add_tools')), findsOne);
        expect(find.text('/'), findsOne);
        expect(find.text('@'), findsOne);

        // Selecting Commands inserts '/' and opens the slash command trigger menu.
        await t.tap(find.byKey(const Key('composer_add_slash')));
        await t.pumpAndSettle();
        final editable = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        expect(t.widget<EditableText>(editable).controller.text, '/');
        expect(find.byType(ComposerTriggerMenu), findsOne);

        // Clear input, then select Insert context to insert '@' and open mention menu.
        await t.enterText(editable, '');
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_add_button')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_add_mention')));
        await t.pumpAndSettle();
        expect(t.widget<EditableText>(editable).controller.text, '@');
        expect(find.byType(ComposerTriggerMenu), findsOne);

        // Tools sub-panel opens inline and back button returns to '+' menu.
        await t.tap(find.byKey(const Key('composer_add_button')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_add_tools')));
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.chatToolsTitle)), findsOne);
        await t.tap(find.byKey(const Key('composer_tools_back')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('composer_add_attach_file')), findsOne);
      });
    },
  );

  testWidgets('paste handles short text, toolbar/long text, files, errors', (
    t,
  ) async {
    var clipText = '';
    var clipFiles = <String>[];
    var failFiles = false;
    const host = MethodChannel('bistre/desktop_host');
    t.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(
        SystemChannels.platform,
        (c) async => switch (c.method) {
          'Clipboard.getData' => {'text': clipText},
          'Clipboard.hasStrings' => {'value': true},
          _ => null,
        },
      )
      ..setMockMethodCallHandler(host, (c) async {
        if (c.method != 'clipboardAttachments') return null;
        if (failFiles) throw PlatformException(code: 'clipboard');
        return {'files': clipFiles, 'png': ''};
      });
    addTearDown(() {
      t.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(SystemChannels.platform, null)
        ..setMockMethodCallHandler(host, null);
    });

    await withShell(t, (s) async {
      final ctrl = s.controller;
      Future<String?> paste(FolioController ctrl) => t.runAsync<String?>(
        () => ctrl.attachmentController.takeComposerPaste(
          textFileName: 'Pasted text',
          imageFileName: 'Pasted picture',
        ),
      );
      failFiles = true;
      clipText = 'hello there';
      expect(await paste(ctrl), 'hello there');
      expect(ctrl.attachments, isEmpty);

      failFiles = false;
      await t.tap(find.byKey(const Key('composer_input')));
      await t.pump();
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyV);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(
        t.widget<EditableText>(_composerInput()).controller.text,
        'hello there',
      );
      expect(ctrl.attachments, isEmpty);
    });

    await withShell(t, (s) async {
      final ctrl = s.controller;
      clipText = 'x' * (kPasteAsFileChars + 1);
      await t.tap(find.byKey(const Key('composer_input')));
      await t.pump();
      t.state<EditableTextState>(_composerInput()).showToolbar();
      await t.pump();
      await t.tap(find.text(s.t(L10nKey.shellSelectionPaste)));
      await _waitAttachments(t, ctrl, 1);
      expect(t.widget<EditableText>(_composerInput()).controller.text, isEmpty);
      expect(ctrl.attachments.map((a) => a.mimeType), ['text/plain']);
      expect(ctrl.attachments.single.name, 'Pasted text.txt');
      expect(
        await t.runAsync(
          () => File(ctrl.attachments.single.path).readAsString(),
        ),
        clipText,
      );

      Future<String?> paste2() => t.runAsync<String?>(
        () => ctrl.attachmentController.takeComposerPaste(
          textFileName: 'Pasted text',
          imageFileName: 'Pasted picture',
        ),
      );
      if (Platform.isWindows) {
        clipFiles = [r'C:\photos\cat.png', r'C:\docs\plan.pdf'];
        expect(await paste2(), isNull);
        expect(
          ctrl.attachments.skip(1).map((a) => (a.name, a.mimeType, a.isImage)),
          [
            ('cat.png', 'image/png', true),
            ('plan.pdf', 'application/pdf', false),
          ],
        );
      }
      clipFiles = [];
      clipText = 'short';
      expect(await paste2(), 'short');
    });
  });

  testWidgets('keyboard content insertion attaches GIF/PNG and rejects bad', (
    t,
  ) async {
    await withShell(t, (s) async {
      final f = _composerInput();
      final ed = t.widget<EditableText>(f);
      expect(
        ed.contentInsertionConfiguration?.allowedMimeTypes,
        containsAll(['image/png', 'image/gif', 'image/jpeg', 'image/webp']),
      );
      final st = t.state<EditableTextState>(f);
      final gif = Uint8List.fromList([
        0x47,
        0x49,
        0x46,
        0x38,
        0x39,
        0x61,
        1,
        0,
        1,
        0,
      ]);
      final png = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0,
        0,
      ]);
      var expectedCount = 0;
      for (final (mime, uri, bytes) in [
        (
          'image/gif',
          'content://com.google.android.inputmethod.latin/gif/1',
          gif,
        ),
        (
          'image/png',
          'content://com.google.android.inputmethod.latin/img/2',
          png,
        ),
      ]) {
        st.insertContent(
          KeyboardInsertedContent(mimeType: mime, uri: uri, data: bytes),
        );
        await _waitAttachments(t, s.controller, ++expectedCount);
      }
      expect(s.controller.attachments.map((a) => (a.mimeType, a.isImage)), [
        ('image/gif', true),
        ('image/png', true),
      ]);
      expect(s.controller.attachments[0].name, endsWith('.gif'));
      expect(s.controller.attachments[1].name, endsWith('.png'));
      expect(ed.controller.text, isEmpty);
      for (final (mime, len) in const [
        ('image/gif', 0),
        ('image/png', kMaxPastedImageBytes + 1),
      ]) {
        expect(
          await t.runAsync(
            () => s.controller.attachmentController.attachInsertedImage(
              mimeType: mime,
              bytes: Uint8List(len),
              imageFileName: 'Pasted picture',
            ),
          ),
          isFalse,
        );
      }
      expect(s.controller.attachments, hasLength(2));
    });
  });

  testWidgets('drafts clear on send/slash, flush on pause, and Enter runs /', (
    t,
  ) async {
    for (final layout in ShellLayout.values) {
      await withShell(t, layout: layout, (s) async {
        await t.enterText(find.byType(EditableText).last, 'hello');
        await t.pump(const Duration(milliseconds: 400));
        final tid = s.controller.activeThread!.id;
        expect(await s.gateway.loadDraft(tid), 'hello');
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(s.gateway.callsTo('sendAndStreamReply'), hasLength(1));
        expect(await s.gateway.loadDraft(tid), isEmpty);
      });
    }

    await withShell(t, (s) async {
      await t.enterText(find.byType(EditableText).last, '/diff');
      await t.pump(const Duration(milliseconds: 400));
      final tid = s.controller.activeThread!.id;
      expect(await s.gateway.loadDraft(tid), '/diff');
      await t.tap(find.text('/diff').first);
      await t.pumpAndSettle();
      await t.pump(const Duration(milliseconds: 400));
      expect(s.gateway.callsTo('sendAndStreamReply'), isEmpty);
      expect(await s.gateway.loadDraft(tid), isEmpty);

      await t.enterText(find.byType(EditableText).last, 'half a thou');
      for (final st in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        t.binding.handleAppLifecycleStateChanged(st);
      }
      await t.pump();
      expect(await s.gateway.loadDraft(tid), 'half a thou');
      for (final st in const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        t.binding.handleAppLifecycleStateChanged(st);
      }
      await t.pump(const Duration(milliseconds: 400));
    });

    await withShell(t, (s) async {
      await t.enterText(find.byType(EditableText).last, '/diff');
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(s.gateway.callsTo('sendAndStreamReply'), isEmpty);
      expect(s.controller.studioPaneOpen, isTrue);
      expect(s.controller.studioFilesFilter, 'edited');
    });
  });

  testWidgets('IME composing guards slash menu, mid-send clear, and palette', (
    t,
  ) async {
    await withShell(t, (s) async {
      final f = find.byType(EditableText).last;
      await t.tap(f);
      await t.pump();
      await _compose(t, '/dif', 2);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.controller.studioPaneOpen, isFalse);
      expect(s.gateway.callsTo('sendAndStreamReply'), isEmpty);

      await _compose(t, 'xin ch\u00E0o', 4);
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.shellComposerSend)).last);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.gateway.callsTo('sendAndStreamReply'), hasLength(1));
      expect(t.widget<EditableText>(f).controller.text, isEmpty);
      await _commitIme(t, 'xin ch\u00E0o');
      await t.pump(const Duration(milliseconds: 300));
      expect(t.widget<EditableText>(f).controller.text, isEmpty);

      s.controller.toggleCommandPalette();
      await t.pumpAndSettle();
      final q = find.byType(EditableText).last;
      await t.tap(q);
      await t.pump();
      await _compose(t, 'ne', 2);
      final before = s.controller.commandPaletteOpen;
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.controller.commandPaletteOpen, before);
    });
  });

  testWidgets('Enter-sends off uses Ctrl+Enter; legacy text prefs ignored', (
    t,
  ) async {
    final parsed = UiDisplayPrefs.fromWireMap(const {
      'textSizePercent': 130,
      'codeTextPercent': 115,
      'followWhileStreaming': false,
    });
    expect(parsed.followWhileStreaming, isFalse);

    await withShell(t, (s) async {
      final ctrl = s.controller;
      await ctrl.applySettingMutation(
        const EngineSettingMutation.boolValue('send_on_enter', false),
        quiet: true,
      );
      await t.pumpAndSettle();
      final f = find.byType(EditableText).last;
      await t.tap(f);
      await t.enterText(f, 'first line');
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.gateway.callsTo('sendAndStreamReply'), isEmpty);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.gateway.callsTo('sendAndStreamReply'), hasLength(1));

      ctrl.openSettings(SettingsTab.appearance);
      await t.pumpAndSettle();
      expect(find.text('90%'), findsNothing);
      expect(find.text('115%'), findsNothing);
      expect(find.text('130%'), findsNothing);
      final fontSize = find.text(s.t(L10nKey.settingsAppearanceFontSize));
      await scrollSettingsTo(t, fontSize);
      expect(fontSize, findsOne);
      ctrl.openSettings(SettingsTab.general);
      await t.pumpAndSettle();
      final enterSends = find.text(s.t(L10nKey.settingsAppearanceEnterSends));
      await scrollSettingsTo(t, enterSends);
      expect(enterSends, findsOne);
    });
  });

  testWidgets(
    'keyboard image insertion shows distinct error toasts for empty, oversized, unsupported, and staging failures',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final ctrl = s.controller;
        final ed = t.widget<EditableText>(_composerInput());
        final st = t.state<EditableTextState>(_composerInput());

        st.insertContent(
          KeyboardInsertedContent(
            mimeType: 'image/png',
            uri: 'content://ime/empty',
            data: Uint8List(0),
          ),
        );
        await t.pump();
        expect(ctrl.attachments, isEmpty);
        expect(ctrl.toast.value?.key, L10nKey.toastImageEmpty);
        expect(ctrl.toast.value?.tone, ToastTone.error);
        expect(find.text(s.t(L10nKey.toastImageEmpty)), findsOneWidget);

        st.insertContent(
          KeyboardInsertedContent(
            mimeType: 'image/png',
            uri: 'content://ime/huge',
            data: Uint8List(kMaxPastedImageBytes + 1),
          ),
        );
        await t.pump();
        expect(ctrl.toast.value?.key, L10nKey.toastImageTooLarge);
        expect(ctrl.toast.value?.tone, ToastTone.error);

        final unsupported = await t.runAsync(
          () => ctrl.attachmentController.attachInsertedImage(
            mimeType: 'image/bmp',
            bytes: Uint8List.fromList(const <int>[0x42, 0x4D, 1, 2]),
            imageFileName: 'Pasted picture',
          ),
        );
        await t.pump();
        expect(unsupported, isFalse);
        expect(ctrl.toast.value?.key, L10nKey.toastImageUnsupported);
        expect(ctrl.toast.value?.tone, ToastTone.error);
        expect(find.text(s.t(L10nKey.toastImageUnsupported)), findsOneWidget);
        expect(ed.controller.text, isEmpty);

        // Simulate staging failure by pointing bootDataDir at a regular file.
        final tmp = Directory.systemTemp.createTempSync('bistre_stage_fail_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        final blocker = File('${tmp.path}${Platform.pathSeparator}not_a_dir')
          ..writeAsStringSync('x');
        ctrl.session.bootDataDir = blocker.path;
        final staged = await t.runAsync(
          () => ctrl.attachmentController.attachInsertedImage(
            mimeType: 'image/png',
            bytes: Uint8List.fromList(const <int>[0x89, 0x50, 0x4E, 0x47]),
            imageFileName: 'Pasted picture',
          ),
        );
        await t.pump();
        expect(staged, isFalse);
        expect(ctrl.toast.value?.key, L10nKey.toastImageAttachFailed);
        expect(ctrl.toast.value?.tone, ToastTone.error);
        expect(ctrl.attachments, isEmpty);
      });
    },
  );

  group('InkChip built-in HoverHint and overlay scoping', () {
    setUp(HoverHint.resetOverlaySuppression);
    tearDown(HoverHint.resetOverlaySuppression);

    testWidgets(
      'InkChip shows fallback/custom tooltip on hover and touch long press without firing onSelected',
      (tester) async {
        var taps = 0;
        await pumpFresh(
          tester,
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkChip(
                  label: 'Adaptive',
                  semanticsLabel: 'Adaptive thinking mode',
                  selected: false,
                  onSelected: () => taps++,
                ),
                const SizedBox(height: 16),
                InkChip(
                  label: 'OAuth 2.1',
                  tooltip: 'Sign in with an OAuth 2.1 token',
                  selected: true,
                  onSelected: () => taps++,
                ),
              ],
            ),
          ),
          size: const Size(800, 600),
        );

        final mouse = await createMouseAtOrigin(tester);
        await mouse.moveTo(tester.getCenter(find.text('Adaptive')));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pumpAndSettle();
        expect(find.text('Adaptive thinking mode'), findsOneWidget);

        final oauthBox = tester.getRect(find.text('OAuth 2.1'));
        final touch = await tester.startGesture(oauthBox.center);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Sign in with an OAuth 2.1 token'), findsOneWidget);
        expect(
          tester.getRect(find.text('Sign in with an OAuth 2.1 token')).bottom,
          lessThan(oauthBox.top),
        );
        await touch.up();
        await tester.pump();
        expect(taps, 0);
        await tester.tapAt(const Offset(16, 16));
        await tester.pump();
        expect(find.text('Sign in with an OAuth 2.1 token'), findsNothing);
      },
    );

    testWidgets(
      'Popover chip reveals hint while underlying trigger stays suppressed and Escape closes hint first',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        await withShell(tester, gw: gw, (s) async {
          final l10n = await pumpFresh(
            tester,
            Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreIconButton(
                    icon: BistreUiIcon.search,
                    semanticsLabel: 'Underlying action',
                    onPressed: () {},
                  ),
                  const SizedBox(width: 16),
                  ComposerModelPill(controller: s.controller),
                ],
              ),
            ),
            size: const Size(1280, 760),
            settle: true,
          );

          final trigger = tester.getCenter(
            find.byKey(const Key('composer_model_switcher')),
          );
          final behind = tester.getCenter(find.byType(BistreIconButton));
          final mouse = await createMouseAtOrigin(tester);
          await tester.tapAt(trigger);
          await tester.pumpAndSettle();
          expect(find.byType(BistreSlider), findsOneWidget);

          await mouse.moveTo(behind);
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('Underlying action'), findsNothing);

          final chip = find.widgetWithText(
            InkChip,
            l10n.t(L10nKey.chatEffortAdaptive),
          );
          await mouse.moveTo(tester.getCenter(chip));
          await tester.pump(const Duration(milliseconds: 550));
          await tester.pumpAndSettle();
          final hint = l10n.t(L10nKey.chatEffortAdaptiveHint);
          expect(find.text(hint), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump();
          expect(find.text(hint), findsNothing);
          expect(find.byType(BistreSlider), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(find.byType(BistreSlider), findsNothing);

          await mouse.moveTo(behind);
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('Underlying action'), findsNothing);
          await mouse.moveTo(behind + const Offset(8, 0));
          await tester.pump(const Duration(milliseconds: 600));
          await tester.pumpAndSettle();
          expect(find.text('Underlying action'), findsOneWidget);
        });
      },
    );

    test('Chip tooltip copy across en, vi, and ar avoids tautology', () {
      final l10n = loadShellCatalogs();
      const pairs = <(L10nKey, L10nKey)>[
        (L10nKey.chatEffortAdaptive, L10nKey.chatEffortAdaptiveHint),
        (
          L10nKey.settingsAgentMcpAuthBearer,
          L10nKey.settingsAgentMcpAuthBearerHint,
        ),
        (
          L10nKey.settingsAgentMcpAuthOauth,
          L10nKey.settingsAgentMcpAuthOauthHint,
        ),
        (L10nKey.usageScopeLastRequest, L10nKey.usageScopeLastRequestHint),
        (L10nKey.chatNavPromptsOnly, L10nKey.chatNavPromptsOnlyHint),
        (L10nKey.chatSearchAllScope, L10nKey.chatSearchAllScopeHint),
        (L10nKey.chatSvgPreview, L10nKey.chatSvgPreviewHint),
        (L10nKey.chatSvgSource, L10nKey.chatSvgSourceHint),
      ];
      for (final locale in const ['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        for (final (labelKey, hintKey) in pairs) {
          final hint = l10n.t(hintKey).trim().toLowerCase();
          expect(hint, isNotEmpty);
          expect(hint, isNot(l10n.t(labelKey).trim().toLowerCase()));
        }
      }
    });
  });

  testWidgets(
    'mid-run attachment-only Queue and Steer Now work across desktop and phone',
    (t) async {
      for (final layout in const [ShellLayout.desktop, ShellLayout.phone]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final queue = <EngineSteeringMessage>[];
        gw.on<EngineSteeringMessage>('enqueueSteering', (c) {
          final atts =
              c.named['attachments'] as List<EngineAttachmentInput>? ??
              const <EngineAttachmentInput>[];
          final payload = jsonEncode([
            for (final a in atts)
              {
                'name': a.name,
                'mime_type': a.mimeType,
                'size_bytes': 12,
                'blob_rel_path': 'attachments/${a.name}',
              },
          ]);
          final msg = EngineSteeringMessage(
            id: 'st-${++gw.clock}',
            threadId: c.named['threadId']! as String,
            content: c.named['content']! as String,
            attachmentsJson: payload,
            status: 'pending',
            lane: c.named['lane'] as String? ?? 'steer',
            createdAtMs: gw.clock,
          );
          queue.add(msg);
          return msg;
        });
        gw.on<List<EngineSteeringMessage>>(
          'listPendingSteering',
          (c) => queue.where((m) => m.threadId == c.arg(0)).toList(),
        );
        gw.on<EngineSteeringMessage?>('takeSteeringMessage', (c) {
          final sid = c.named['steeringId'] as String?;
          final i = sid != null
              ? queue.indexWhere((m) => m.id == sid)
              : queue.length - 1;
          return i < 0 ? null : queue.removeAt(i);
        });
        await withShell(t, gw: gw, layout: layout, (s) async {
          final ctrl = s.controller;
          final tid = ctrl.activeThread!.id;
          gw.emit(RunStartedEvent(threadId: tid, nodeId: 'a-live'));
          await t.pump(const Duration(milliseconds: 50));
          ctrl.attachmentController.addAttachment(
            const ComposerAttachment(
              id: 'att-1',
              name: 'crash.log',
              mimeType: 'text/plain',
              path: '/tmp/crash.log',
            ),
          );
          await t.pump(const Duration(milliseconds: 50));
          await t.tap(find.byKey(const ValueKey('composer_queue')));
          await t.pump(const Duration(milliseconds: 50));
          final call = gw.callsTo('enqueueSteering').last;
          expect(call.named['lane'], 'follow_up');
          expect(call.named['content'], '');
          expect(
            (call.named['attachments'] as List<EngineAttachmentInput>)
                .single
                .name,
            'crash.log',
          );
          expect(ctrl.attachments, isEmpty);
          expect(find.text('crash.log'), findsOneWidget);

          final queuedId = ctrl.pendingSteering.single.id;
          await t.tap(find.byKey(ValueKey('steering_edit_$queuedId')));
          await t.pump(const Duration(milliseconds: 50));
          expect(ctrl.pendingSteering, isEmpty);
          expect(ctrl.attachments.single.name, 'crash.log');
        });
      }
    },
  );

  testWidgets(
    'mid-run steering packages quote, inline ref, and @ mentions then clears state',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final queue = <EngineSteeringMessage>[];
      gw.on<EngineResolveContextResponse>(
        'resolveContextMentions',
        (_) => const EngineResolveContextResponse(
          items: [
            EngineResolvedContextItem(
              kind: 'file',
              target: 'lib/app.dart',
              label: 'lib/app.dart',
              content: 'void main() {}',
            ),
            EngineResolvedContextItem(
              kind: 'file',
              target: 'missing.dart',
              label: 'missing.dart',
              content: '',
              ok: false,
              errorDetail: 'not found',
            ),
          ],
        ),
      );
      gw.on<EngineSteeringMessage>('enqueueSteering', (c) {
        final ctx =
            c.named['contextItems'] as List<EngineResolvedContextItem>? ??
            const <EngineResolvedContextItem>[];
        final msg = EngineSteeringMessage(
          id: 'st-${++gw.clock}',
          threadId: c.named['threadId']! as String,
          content: c.named['content']! as String,
          attachmentsJson: jsonEncode({
            'context_attachments': [for (final i in ctx) i.toWireMap()],
          }),
          status: 'pending',
          lane: c.named['lane'] as String? ?? 'steer',
          createdAtMs: gw.clock,
        );
        queue.add(msg);
        return msg;
      });
      gw.on<List<EngineSteeringMessage>>(
        'listPendingSteering',
        (c) => queue.where((m) => m.threadId == c.arg(0)).toList(),
      );
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        final tid = ctrl.activeThread!.id;
        gw.emit(RunStartedEvent(threadId: tid, nodeId: 'a-live'));
        await t.pump(const Duration(milliseconds: 50));
        ctrl.threadStore.quotedExcerpt = 'Earlier answer line';
        ctrl.attachmentController.addAttachment(
          const ComposerAttachment(
            id: 'ref-1',
            name: 'lib/app.dart:1-3',
            mimeType: 'text/plain',
            path: '',
            inlineReference: '@lib/app.dart:1-3',
          ),
        );
        await t.pump(const Duration(milliseconds: 50));
        await t.enterText(
          _composerInput(),
          'Check @file:lib/app.dart and @file:missing.dart',
        );
        await t.pump(const Duration(milliseconds: 50));
        await t.tap(find.byKey(const ValueKey('composer_steer_now')));
        await t.pump(const Duration(milliseconds: 50));

        final call = gw.callsTo('enqueueSteering').last;
        final content = call.named['content'] as String;
        expect(call.named['lane'], 'steer');
        expect(content, contains('@lib/app.dart:1-3'));
        expect(content, contains('> Earlier answer line'));
        expect(
          content,
          contains('Check @file:lib/app.dart and @file:missing.dart'),
        );
        final ctxItems =
            call.named['contextItems'] as List<EngineResolvedContextItem>;
        expect(ctxItems.map((i) => i.target), ['lib/app.dart']);
        expect(ctrl.quotedExcerpt, isNull);
        expect(ctrl.attachments, isEmpty);
        expect(ctrl.lastDiagnosticKey, 'diag.context.mention_failed');
        expect(
          find.byKey(
            ValueKey('steering_ctx_${ctrl.pendingSteering.single.id}'),
          ),
          findsOneWidget,
        );
      });
    },
  );

  registerPlanModeTests();
}
