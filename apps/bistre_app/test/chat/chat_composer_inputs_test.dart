import 'dart:async';
import 'dart:io';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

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
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pump();
  }
}

void main() {
  testWidgets('desktop and Arabic 200% keep toolbar in one row', (t) async {
    for (final (scale, locale, rtl) in const [
      (1.0, 'en', false),
      (2.0, 'en', false),
      (2.0, 'ar', true),
    ]) {
      await withShell(t, scale: scale, locale: locale, (s) async {
        final tools = t.getCenter(find.byType(ComposerToolsControl));
        final send = t.getCenter(
          find.bySemanticsLabel(s.t(L10nKey.shellComposerSend)),
        );
        expect(send.dy, closeTo(tools.dy, 4));
        if (rtl) expect(send.dx, lessThan(tools.dx));
      });
    }
  });

  testWidgets('phone keeps composer in one row at 100% and 200% text', (
    t,
  ) async {
    for (final scale in const [1.0, 2.0]) {
      await withShell(t, layout: ShellLayout.phone, scale: scale, (s) async {
        final field = t.getRect(find.byKey(const Key('composer_input')));
        final plus = t.getRect(
          iconButtonByLabel(s.t(L10nKey.composerToolsShow)),
        );
        final trailing = t.getRect(
          BistreDesktopHost.canDictate
              ? iconButtonByLabel(s.t(L10nKey.composerVoiceDictate))
              : find.byType(ComposerCircleAction),
        );
        expect(plus.bottom, greaterThan(field.top));
        expect(trailing.bottom, greaterThan(field.top));
        expect(plus.right, lessThanOrEqualTo(field.left + 1));
        expect(trailing.left, greaterThanOrEqualTo(field.right - 1));
        expect(find.byType(ComposerToolsControl).hitTestable(), findsNothing);
      });
    }
  });

  testWidgets('default and wide desktop keep full Thinking label in one row', (
    t,
  ) async {
    await withShell(t, (s) async {
      await t.pumpAndSettle();
      String chip(L10nKey level) =>
          s.t(L10nKey.chatThinkingChip, {'level': s.t(level)});
      final send = find.bySemanticsLabel(s.t(L10nKey.shellComposerSend));
      final adapt = chip(L10nKey.chatEffortAdaptive);
      expect(find.text(adapt), findsOne);
      expect(
        t.getCenter(send).dy,
        closeTo(t.getCenter(find.text(adapt)).dy, 4),
      );

      t.view.physicalSize = const Size(2040, 1290);
      await t.pumpAndSettle();
      await t.pumpAndSettle();
      expect(find.text(adapt), findsOne);
      expect(
        t.getCenter(send).dy,
        closeTo(t.getCenter(find.text(adapt)).dy, 4),
      );

      await s.controller.setReasoningEffort('xhigh');
      await t.pumpAndSettle();
      await t.pumpAndSettle();
      final extra = chip(L10nKey.chatEffortExtra);
      expect(find.text(extra), findsOne);
      expect(
        t.getCenter(send).dy,
        closeTo(t.getCenter(find.text(extra)).dy, 4),
      );
    });
  });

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
        () => ctrl.takeComposerPaste(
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
        () => ctrl.takeComposerPaste(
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
            () => s.controller.attachInsertedImage(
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
      await t.enterText(find.byType(EditableText).last, '/plan');
      await t.pump(const Duration(milliseconds: 400));
      final tid = s.controller.activeThread!.id;
      expect(await s.gateway.loadDraft(tid), '/plan');
      await t.tap(find.text('/plan').first);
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
      await t.enterText(find.byType(EditableText).last, '/plan');
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(s.gateway.callsTo('sendAndStreamReply'), isEmpty);
      expect(s.controller.activeThread!.mode, 'plan');
    });
  });

  testWidgets('IME composing guards slash menu, mid-send clear, and palette', (
    t,
  ) async {
    await withShell(t, (s) async {
      final f = find.byType(EditableText).last;
      await t.tap(f);
      await t.pump();
      await _compose(t, '/pla', 2);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 300));
      expect(s.controller.activeThread?.mode, isNot('plan'));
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
    final parsed = UiDisplayPrefs.fromJson(const {
      'textSizePercent': 130,
      'codeTextPercent': 115,
      'followWhileStreaming': false,
    });
    expect(parsed.followWhileStreaming, isFalse);

    await withShell(t, (s) async {
      final ctrl = s.controller;
      await ctrl.updateSettings(
        ctrl.settings.copyWith(sendOnEnter: false),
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
          () => ctrl.attachInsertedImage(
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
          () => ctrl.attachInsertedImage(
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

  testWidgets(
    'ContextGaugeRing and ContextBreakdownPanel render pre-send cost when priced',
    (tester) async {
      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 2000, count: 2),
            ],
            totalSent: 2000,
            limitTokens: 100000,
            estimatedRequestCostMicros: 4200,
          ),
        ),
      );
      expect(find.textContaining(r'$0.0042'), findsOneWidget);

      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(totalSent: 2000, limitTokens: 100000),
        ),
      );
      expect(find.textContaining(r'$'), findsNothing);

      final l10n = await pumpFresh(
        tester,
        ContextBreakdownPanel(
          breakdown: const EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 1200, count: 2),
              EngineContextCategory(kind: 'draft', tokens: 300),
            ],
            totalSent: 1500,
            limitTokens: 128000,
            estimatedRequestCostMicros: 3500,
          ),
          limitTokens: 128000,
          sessionSpendMicros: 25000,
          uploadedFilesCount: 0,
          onClose: () {},
        ),
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextEstRequestCost, {'cost': r'$0.0035'}),
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextSessionCost, {'cost': r'$0.02'}),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'FolioComposer debounces draft breakdown updates and ignores out-of-order responses',
    (tester) async {
      final firstCompleter = Completer<EngineContextBreakdown>();
      final secondCompleter = Completer<EngineContextBreakdown>();
      final seenDrafts = <String>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineContextBreakdown>('contextBreakdown', (call) {
          final draft = (call.named['draft'] as String?) ?? '';
          if (draft.isEmpty) {
            return const EngineContextBreakdown(
              totalSent: 500,
              limitTokens: 100000,
            );
          }
          seenDrafts.add(draft);
          if (draft == 'first') return firstCompleter.future;
          if (draft == 'second') return secondCompleter.future;
          return const EngineContextBreakdown(
            totalSent: 700,
            limitTokens: 100000,
          );
        });
      await seedConversation(gw, title: 'Draft Cost', messages: 1);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final focus = FocusNode();
      addTearDown(() async {
        focus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_composer_debounce');

      await pumpFresh(
        tester,
        FolioComposer(controller: ctrl, focusNode: focus),
        size: const Size(1280, 800),
        settle: true,
      );
      final input = find.byType(EditableText);
      await tester.enterText(input, 'ignored');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(input, 'first');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seenDrafts, const <String>['first']);

      await tester.enterText(input, 'second');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seenDrafts, const <String>['first', 'second']);

      secondCompleter.complete(
        const EngineContextBreakdown(
          totalSent: 900,
          limitTokens: 100000,
          estimatedRequestCostMicros: 9000,
        ),
      );
      await pumpFrames(tester);
      firstCompleter.complete(
        const EngineContextBreakdown(
          totalSent: 600,
          limitTokens: 100000,
          estimatedRequestCostMicros: 1000,
        ),
      );
      await pumpFrames(tester);
      expect(ctrl.contextBreakdown.value.totalSent, 900);
      expect(ctrl.contextBreakdown.value.estimatedRequestCostMicros, 9000);
    },
  );
}
