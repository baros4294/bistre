import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'read aloud uses speech model or system voice, strips Markdown, checks Live Voice host',
    (tester) async {
      final spoken = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method == 'speakTextAloud') {
          spoken.add((call.arguments as Map)['text'] as String);
          return false;
        }
        return call.method == 'stopAudioPlayback' ? true : null;
      });
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        final p = ctrl.providers.first;
        await ctrl.setActiveProviderAndModel(p.id, kTestTtsModel);
        expect(
          (ctrl.activeModelId, ctrl.readAloudModel),
          (kTestTtsModel, null),
        );
        expect(
          iconButtonByLabel(shell.t(L10nKey.composerLiveVoicePill)),
          (Platform.isWindows || Platform.isLinux)
              ? findsWidgets
              : findsNothing,
        );
        await ctrl.speakAssistantMessage('n1', '**Bold** and `code` reply');
        if (Platform.isWindows || Platform.isAndroid)
          expect(spoken, ['Bold and code reply']);
        expect(ctrl.toast.value?.key, L10nKey.toastReadAloudUnavailable);
        ctrl.openSettings();
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        final sys = shell.t(L10nKey.settingsDefaultModelsSystemVoice);
        final drop = find.byKey(
          const ValueKey<String>('default_models_speech_provider_dropdown'),
        );
        await scrollSettingsTo(tester, drop);
        expect(
          find.descendant(of: drop, matching: find.text(sys)),
          findsOneWidget,
        );
        await ctrl.saveDefaultModels(
          ctrl.defaultModels.copyWith(
            speechProviderId: p.id,
            speechModelId: 'speech-model',
          ),
        );
        expect(
          (ctrl.readAloudModel?.provider.id, ctrl.readAloudModel?.modelId),
          (p.id, 'speech-model'),
        );
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        await tester.tap(drop);
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
        await tester.tap(find.descendant(of: menu, matching: find.text(sys)));
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(
          (ctrl.readAloudModel, ctrl.defaultModels.speechModelId),
          (null, ''),
        );
      });
    },
  );

  testWidgets('live voice handles mic failure, transcript, and error key', (
    t,
  ) async {
    var micStarts = false;
    mockHostChannel(t, (c) => c.method == 'startMicCapture' ? micStarts : null);
    await withShell(t, (s) async {
      final c = s.controller;
      await c.toggleLiveVoiceSession();
      await t.pump();
      expect(
        (c.liveVoiceActive, c.liveVoiceError),
        (false, 'diag.voice.mic_unavailable'),
      );
      expect(s.gateway.callsTo('stopLiveVoiceSession'), isNotEmpty);
      await c.stopLiveVoice();
      expect(c.liveVoiceError, isNull);
      if (Platform.isWindows || Platform.isLinux) {
        micStarts = true;
        await c.toggleLiveVoiceSession();
        await t.pump();
        final sid = c.liveVoiceSessionId!;
        s.gateway
          ..emit(
            LiveVoiceTranscriptEvent(
              sessionId: sid,
              role: 'user',
              text: 'Hello there',
              isFinal: true,
            ),
          )
          ..emit(
            LiveVoiceStateEvent(
              sessionId: sid,
              state: 'error',
              detail: 'diag.provider.request_failed (live_ws_connect)',
            ),
          );
        await t.pumpAndSettle();
        expect(
          (
            c.liveVoiceTranscript,
            c.liveVoiceTranscriptIsUser,
            c.liveVoiceError,
          ),
          ('Hello there', true, 'diag.provider.request_failed'),
        );
        expect(
          find.textContaining(s.l10n.tRawKey('diag.provider.request_failed')),
          findsOneWidget,
        );
      }
    });
  });

  testWidgets(
    'FloatingVoicePill capsule across layouts/RTL/200%, stack, and cycle',
    (t) async {
      Completer<String?>? dictate;
      mockHostChannel(t, (call) {
        if (call.method == 'dictateVoiceOnce') {
          return (dictate = Completer<String?>()).future;
        }
        if (call.method == 'stopVoiceDictation') {
          final pending = dictate;
          if (pending != null && !pending.isCompleted) pending.complete(null);
          return true;
        }
        return null;
      });
      await withShell(t, layout: ShellLayout.phone, (s) async {
        for (final (lo, lc, sc) in const [
          (ShellLayout.phone, 'en', 1.0),
          (ShellLayout.desktop, 'en', 1.0),
          (ShellLayout.phone, 'en', 2.0),
          (ShellLayout.phone, 'ar', 1.0),
        ]) {
          t.view.physicalSize = lo.size;
          t.platformDispatcher.textScaleFactorTestValue = sc;
          s.l10n.setLocale(lc);
          await s.controller.pauseDictation();
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          final pill = find.byType(FloatingVoicePill);
          expect(pill, findsOneWidget);
          expect(
            t.getRect(pill).height,
            lessThanOrEqualTo(sc > 1.5 ? 72.0 : 54.0),
          );
          for (final k in const [
            L10nKey.voicePillPaused,
            L10nKey.voicePillResumeMic,
          ]) {
            expect(find.text(s.t(k)), findsOneWidget);
          }
          expect(find.text(s.t(L10nKey.voicePillContinue)), findsNothing);
          expect(
            iconButtonByLabel(s.t(L10nKey.voicePillStartLive)),
            findsOneWidget,
          );
          await t.tap(iconButtonByLabel(s.t(L10nKey.voicePillStop)));
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          expect(pill, findsNothing);
          expect(t.takeException(), isNull);
        }

        t.view.physicalSize = ShellLayout.phone.size;
        t.platformDispatcher.textScaleFactorTestValue = 1.0;
        s.l10n.setLocale('en');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        if (Platform.isWindows || Platform.isAndroid) {
          unawaited(s.controller.dictateVoiceOnce());
          await pumpFrames(t, 4);
          expect(
            t.getRect(find.byType(FloatingVoicePill)).height,
            lessThanOrEqualTo(54.0),
          );
          expect(find.text(s.t(L10nKey.voicePillListening)), findsOneWidget);
          await t.tap(find.text(s.t(L10nKey.voicePillPauseMic)));
          await pumpFrames(t, 4);
          expect(find.text(s.t(L10nKey.voicePillPaused)), findsOneWidget);
          await t.tap(iconButtonByLabel(s.t(L10nKey.voicePillStop)));
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          expect(find.byType(FloatingVoicePill), findsNothing);
        }

        await t.runAsync(s.controller.pauseDictation);
        final stack = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            JumpToLatestPill(
              visible: true,
              reduceMotionOverride: true,
              onPressed: () {},
            ),
            const SizedBox(height: BistreSpacing.s8),
            FloatingVoicePill(controller: s.controller),
          ],
        );
        await pumpFresh(
          t,
          SizedBox(
            width: 480,
            height: 400,
            child: Align(
              alignment: AlignmentDirectional.bottomCenter,
              child: stack,
            ),
          ),
        );
        final vr = t.getRect(find.byType(FloatingVoicePill));
        expect(t.getRect(find.byType(JumpToLatestPill)).overlaps(vr), isFalse);
        expect(vr.height, lessThanOrEqualTo(54.0));
        expect(find.text('Resume Mic'), findsOneWidget);
      });
    },
  );

  test('catalog prices exact, filename keeps extension, UNC rejected', () {
    const prices = {
      75000: '0.075',
      18750: '0.01875',
      2500000: '2.50',
      15000000: '15.00',
      1: '0.000001',
      0: '0.00',
    };
    prices.forEach(
      (m, w) =>
          expect(formatMicrosUsd(m, exact: true, includeSymbol: false), w),
    );
    final short = middleEllipsis('quarterly-report-final-version-2.pdf');
    expect(short.length, lessThanOrEqualTo(28));
    expect(short, allOf(contains('…'), endsWith('.pdf')));
    expect(
      (
        middleEllipsis('notes.txt'),
        attachmentIconFor('text/csv', 'a.csv'),
        BistreDesktopHost.isSafeLocalFile(r'\\server\share\a.png'),
        BistreDesktopHost.isSafeLocalFile('//server/share/a.png'),
      ),
      ('notes.txt', BistreUiIcon.tableGrid, false, false),
    );
    final dir = Directory.systemTemp.createTempSync('bistre_safe_file_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}${Platform.pathSeparator}a.png')
      ..writeAsBytesSync([0]);
    expect(BistreDesktopHost.isSafeLocalFile(f.path), isTrue);
    if (Platform.isWindows) {
      expect(BistreDesktopHost.isSafeLocalFile('\\\\?\\${f.path}'), isFalse);
    }
  });

  testWidgets('AttachmentViewerModal actions, zoom, pixel copy, text slice', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('bistre_viewer_test_');
    addTearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      await tester.runAsync(() async {
        await Future<void>.delayed(Duration.zero);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
    });
    final png = File('${dir.path}${Platform.pathSeparator}dot.png')
      ..writeAsBytesSync(base64Decode(kTinyPngBase64));
    final md = File('${dir.path}/notes.md')
      ..writeAsStringSync('# Title\n${'x' * (kMaxViewerTextBytes + 10)}');
    ComposerAttachment att(
      String id,
      String n,
      String m,
      String p, [
      int s = 1,
      bool img = false,
    ]) => ComposerAttachment(
      id: id,
      name: n,
      mimeType: m,
      path: p,
      sizeBytes: s,
      isImage: img,
    );
    var opened = 0, copiedPic = 0, copyCount = 0;
    await pumpAttachmentViewer(
      tester,
      att('v', 'clip.mp4', 'video/mp4', 'clip.mp4', 10),
      onOpenInApp: () => opened++,
      onOpenFolder: () {},
    );
    expect(find.text('Open in default app'), findsOneWidget);
    expect(find.text('Open folder'), findsOneWidget);
    expect(find.text('Play'), findsNothing);
    expect(find.text('Save a copy'), findsNothing);
    await tester.tap(find.text('Open in default app'));
    expect(opened, 1);
    await tester.runAsync(() async {
      await pumpAttachmentViewer(
        tester,
        att('p', 'dot.png', 'image/png', png.path, png.lengthSync(), true),
        onCopyPicture: () => copiedPic++,
      );
    });
    await pumpUntilFound(tester, find.byType(InteractiveViewer), 100);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.text('Copy picture'));
    expect(copiedPic, 1);
    await pumpAttachmentViewer(
      tester,
      att('p0', 'p.png', 'image/png', '', 1, true),
    );
    expect(find.byType(EngravedButton), findsNothing);
    final calls = <MethodCall>[];
    mockHostChannel(tester, (c) {
      calls.add(c);
      return true;
    });
    expect(
      await tester.runAsync(() => BistreDesktopHost.copyPicture(png.path)),
      isTrue,
    );
    final a = calls.single.arguments as Map<Object?, Object?>;
    expect(
      (
        calls.single.method,
        a['width'],
        a['height'],
        (a['rgba']! as Uint8List).length,
      ),
      ('copyPicture', 1, 1, 4),
    );
    final writes = mockClipboard(tester);
    await tester.runAsync(() async {
      await pumpAttachmentViewer(
        tester,
        att('t', 'notes.md', 'text/markdown', md.path, md.lengthSync()),
        onCopied: () => copyCount++,
      );
    });
    await pumpUntilFound(tester, find.textContaining('# Title'));
    final l10n = loadShellCatalogs();
    expect(find.textContaining('# Title'), findsOneWidget);
    final cut = l10n.t(L10nKey.viewerTextCut, {
      'size': l10n.fileSize(kMaxViewerTextBytes),
    });
    expect(find.text(cut), findsOneWidget);
    await tester.tap(iconButtonByIcon(BistreUiIcon.copy));
    await tester.pump();
    expect((writes.single.length, copyCount), (kMaxViewerTextBytes, 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'ResizeImage decode cap, platform file actions, playback fallback',
    (tester) async {
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        ctrl.openSentAttachment(
          const EngineNodeAttachment(
            name: 'photo.jpg',
            mimeType: 'image/jpeg',
            sizeBytes: 12000000,
            blobRelPath: 'attachments/photo.jpg',
          ),
        );
        await pumpFrames(tester);
        final resized =
            tester.widget<Image>(find.byType(Image).last).image as ResizeImage;
        expect(
          (resized.width, resized.policy),
          (kMaxPreviewDecodePx, ResizeImagePolicy.fit),
        );
        ctrl.closeAttachmentPreview();
        await pumpFrames(tester);

        ComposerAttachment f(String n, String m) =>
            ComposerAttachment(id: n, name: n, mimeType: m, path: n);
        final d = Platform.isWindows || Platform.isLinux;
        final p = d || Platform.isAndroid;
        expect(
          [
            ctrl.canOpenFolderOf(f('p.png', 'image/png')),
            ctrl.canOpenInAppOf(f('report.pdf', 'application/pdf')),
            ctrl.canOpenInAppOf(f('run.bat', 'text/plain')),
            ctrl.canPlayOf(f('voice.wav', 'audio/wav')),
            ctrl.canPlayOf(f('song.mp3', 'audio/mpeg')),
            ctrl.canPlayOf(f('clip.mp4', 'video/mp4')),
            ctrl.canPlayOf(f('p.png', 'image/png')),
            ctrl.canSaveCopyOf(f('a.txt', 'text/plain')),
          ],
          [d, d, false, p, p, p, false, d],
        );
        if (Platform.isWindows || Platform.isLinux) {
          final dir = Directory.systemTemp.createTempSync('bistre_play_');
          addTearDown(() => dir.deleteSync(recursive: true));
          final p = '${dir.path}${Platform.pathSeparator}song.mp3';
          File(p).writeAsBytesSync(const [0]);
          final song = ComposerAttachment(
            id: 'song',
            name: 'song.mp3',
            mimeType: 'audio/mpeg',
            path: p,
          );
          final calls = <String>[];
          var starts = false;
          Completer<void>? openDone;
          mockHostChannel(tester, (c) {
            calls.add(c.method);
            if (c.method == 'openFile' &&
                openDone != null &&
                !openDone!.isCompleted) {
              openDone!.complete();
            }
            return c.method == 'playMediaFile' ? starts : true;
          });
          BistreDesktopHost.debugLinuxHostCallOverride = (action, _) async {
            final method = action == 'open_file' ? 'openFile' : action;
            calls.add(method);
            if (method == 'openFile' &&
                openDone != null &&
                !openDone!.isCompleted) {
              openDone!.complete();
            }
            return true;
          };
          addTearDown(
            () => BistreDesktopHost.debugLinuxHostCallOverride = null,
          );
          await tester.runAsync(() => ctrl.playOf(song));
          expect(calls, ['playMediaFile', 'openFile']);
          calls.clear();
          starts = true;
          await tester.runAsync(() => ctrl.playOf(song));
          expect(calls, ['playMediaFile']);
          await tester.runAsync(() {
            final done = Completer<void>();
            openDone = done;
            ctrl.onMediaPlaybackFailed();
            return done.future.timeout(const Duration(seconds: 2));
          });
          expect(calls, ['playMediaFile', 'openFile']);
          calls.clear();
          await tester.runAsync(() {
            ctrl.onMediaPlaybackFailed();
            return Future<void>.delayed(Duration.zero);
          });
          expect(calls, isEmpty);
        }
      });
    },
  );

  testWidgets(
    'copyPicture disposes ui.ImmutableBuffer across 20 calls and corrupt inputs',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('bistre_copy_pic_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      // Valid 1x1 transparent PNG.
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
      );
      final validPng = File('${tmp.path}/sample.png')
        ..writeAsBytesSync(pngBytes);
      final corruptPng = File('${tmp.path}/corrupt.png')
        ..writeAsBytesSync(const <int>[1, 2, 3, 4, 5]);
      final seen = <ui.ImmutableBuffer>[];
      BistreDesktopHost.debugOnCopyPictureBuffer = seen.add;
      addTearDown(() => BistreDesktopHost.debugOnCopyPictureBuffer = null);
      mockHostChannel(
        tester,
        (call) => call.method == 'copyPicture' || call.method == 'copy_picture',
      );

      await tester.runAsync(() async {
        for (var i = 0; i < 20; i++) {
          final ok = await BistreDesktopHost.copyPicture(validPng.path);
          expect(ok, isTrue);
        }
        final badOk = await BistreDesktopHost.copyPicture(corruptPng.path);
        expect(badOk, isFalse);
      });
      expect(seen.length, 21);
      expect(seen.every((b) => b.debugDisposed), isTrue);
    },
  );

  testWidgets(
    'stopDictation preserves dictationSeq while pauseDictation and thread switch invalidate it',
    (tester) async {
      mockHostChannel(tester, (_) => true);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final first = gw.seedThread(title: 'First chat');
      final other = gw.seedThread(title: 'Other chat');
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final targetId = ctrl.activeThread?.id == first.id
            ? other.id
            : first.id;
        final seq0 = ctrl.session.chatState.dictationSeq;

        await ctrl.stopDictation();
        expect(ctrl.session.chatState.dictationSeq, seq0);
        expect(BistreDesktopHost.canCaptureMic, isTrue);

        await ctrl.pauseDictation();
        expect(ctrl.session.chatState.dictationSeq, seq0 + 1);

        await ctrl.selectThread(targetId);
        expect(ctrl.session.chatState.dictationSeq, seq0 + 2);
      });
    },
  );

  testWidgets(
    'PassageItem toggles Listen to Stop via voiceState and falls back when playWavBytes returns false',
    (tester) async {
      final synthGate = Completer<Uint8List>();
      final spoken = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method == 'playWavBytes') return false;
        if (call.method == 'speakTextAloud') {
          spoken.add((call.arguments as Map)['text'] as String);
          return true;
        }
        return true;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Read aloud');
      gw.seedNode(threadId: thread.id, role: 'user', content: 'Hi');
      final reply = gw.seedNode(
        threadId: thread.id,
        role: 'assistant',
        content: 'Hello from Bistre',
      );
      gw.on<Uint8List>('synthesizeSpeech', (_) => synthGate.future);
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        await ctrl.selectThread(thread.id);
        await tester.pumpAndSettle();
        await ctrl.saveDefaultModels(
          ctrl.defaultModels.copyWith(
            speechProviderId: ctrl.providers.first.id,
            speechModelId: kTestTtsModel,
          ),
        );
        expect(
          iconButtonByLabel(shell.t(L10nKey.chatActionListen)),
          findsOneWidget,
        );

        final speakFuture = ctrl.speakAssistantMessage(
          reply.id,
          'Hello from Bistre',
        );
        await tester.pump();
        expect(ctrl.speakingNodeId, reply.id);
        expect(
          iconButtonByLabel(shell.t(L10nKey.chatActionStop)),
          findsOneWidget,
        );

        synthGate.complete(Uint8List.fromList(const <int>[82, 73, 70, 70]));
        await tester.runAsync(() => speakFuture);
        await tester.pump();
        expect(ctrl.speakingNodeId, isNull);
        expect(
          iconButtonByLabel(shell.t(L10nKey.chatActionListen)),
          findsOneWidget,
        );
        if (Platform.isWindows || Platform.isAndroid) {
          expect(spoken, ['Hello from Bistre']);
        }
      });
    },
  );

  testWidgets(
    'FolioComposer debounces draft breakdown updates and ignores out-of-order responses',
    (tester) async {
      final first = Completer<EngineContextBreakdown>();
      final second = Completer<EngineContextBreakdown>();
      final seen = <String>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineContextBreakdown>('contextBreakdown', (call) {
          final draft = (call.named['draft'] as String?) ?? '';
          if (draft.isEmpty) {
            return const EngineContextBreakdown(
              totalSent: 500,
              limitTokens: 100000,
            );
          }
          seen.add(draft);
          if (draft == 'first') return first.future;
          if (draft == 'second') return second.future;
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
      expect(seen, const <String>['first']);
      await tester.enterText(input, 'second');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seen, const <String>['first', 'second']);
      second.complete(
        const EngineContextBreakdown(
          totalSent: 900,
          limitTokens: 100000,
          estimatedRequestCostMicros: 9000,
        ),
      );
      await pumpFrames(tester);
      first.complete(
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
