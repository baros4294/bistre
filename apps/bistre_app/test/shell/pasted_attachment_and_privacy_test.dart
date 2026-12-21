import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:bistre_app/platform/pasted_file_staging.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

const MethodChannel _hostChannel = MethodChannel('bistre/desktop_host');

Future<void> _sendFromHost(String method, [Object? arguments]) async {
  const codec = StandardMethodCodec();
  final data = codec.encodeMethodCall(MethodCall(method, arguments));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(_hostChannel.name, data, (_) {});
}

void _mockHost(Future<Object?>? Function(MethodCall call) handler) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_hostChannel, handler);
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_hostChannel, null);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PastedFileStaging private staging and unlink hygiene', () {
    test(
      'stages randomized CSPRNG files under private dir, unlinks, and wipes',
      () async {
        final dataDir = Directory.systemTemp.createTempSync('bistre_stage_');
        addTearDown(() {
          if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
        });
        final staging = PastedFileStaging(dataDir: dataDir.path);
        final first = await staging.stageBytes(
          utf8.encode('secret clipboard alpha'),
          fileName: 'Pasted text.txt',
        );
        final second = await staging.stageBytes(
          utf8.encode('secret clipboard beta'),
          fileName: 'Pasted picture.png',
        );

        final stageDir = staging.stageDirPath!;
        expect(stageDir, endsWith('${Platform.pathSeparator}tmp_paste'));
        expect(File(first).existsSync(), isTrue);
        expect(File(second).existsSync(), isTrue);
        expect(first, isNot(equals(second)));
        final firstName = first.split(Platform.pathSeparator).last;
        expect(RegExp(r'^[0-9a-f]{32}\.txt$').hasMatch(firstName), isTrue);
        if (Platform.isLinux || Platform.isMacOS || Platform.isAndroid) {
          expect(FileStat.statSync(stageDir).mode & 0x1FF, 0x1C0);
          expect(FileStat.statSync(first).mode & 0x1FF, 0x180);
        }

        await staging.unlink(first);
        expect(File(first).existsSync(), isFalse);
        expect(staging.isStagedPath(first), isFalse);
        // Unlinking an already-deleted path succeeds cleanly without throwing.
        await staging.unlink(first);

        await staging.unlinkUnreferenced(<String>[second]);
        expect(File(second).existsSync(), isTrue);

        await staging.wipeAll();
        expect(File(second).existsSync(), isFalse);
        expect(Directory(stageDir).existsSync(), isFalse);
        expect(staging.trackedPaths, isEmpty);
      },
    );

    test(
      'FolioController unlinks pasted files on remove, send, and data wipe',
      () async {
        final dataDir = Directory.systemTemp.createTempSync('bistre_ctrl_');
        addTearDown(() {
          if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
        });
        var wipePending = false;
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<void>('requestDataWipe', (_) => wipePending = true)
          ..on<bool>('dataWipePending', (_) => wipePending);
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
          isDevEnvironment: true,
        );
        await ctrl.bootstrap(dataDir.path);
        addTearDown(() async {
          if (!ctrl.disposed) {
            ctrl.dispose();
            await PastedFileStaging.flushOwnerForTesting(ctrl);
          }
          await gw.shutdown();
        });

        final png = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 1, 2]);
        expect(
          await ctrl.attachInsertedImage(
            mimeType: 'image/png',
            bytes: png,
            imageFileName: 'Clipboard shot',
          ),
          isTrue,
        );
        final removedAtt = ctrl.attachments.single;
        expect(removedAtt.name, 'Clipboard shot.png');
        expect(File(removedAtt.path).existsSync(), isTrue);

        ctrl.removeAttachment(removedAtt.id);
        await PastedFileStaging.flushOwnerForTesting(ctrl);
        expect(File(removedAtt.path).existsSync(), isFalse);

        expect(
          await ctrl.attachInsertedImage(
            mimeType: 'image/png',
            bytes: png,
            imageFileName: 'Send shot',
          ),
          isTrue,
        );
        final sentPath = ctrl.attachments.single.path;
        expect(File(sentPath).existsSync(), isTrue);
        expect(await ctrl.submitPassage('Inspect image'), isTrue);
        await PastedFileStaging.flushOwnerForTesting(ctrl);
        expect(File(sentPath).existsSync(), isFalse);

        expect(
          await ctrl.attachInsertedImage(
            mimeType: 'image/png',
            bytes: png,
            imageFileName: 'Wipe shot',
          ),
          isTrue,
        );
        final wipePath = ctrl.attachments.single.path;
        final stageDir = File(wipePath).parent.path;
        await ctrl.requestDataWipe();
        await PastedFileStaging.flushOwnerForTesting(ctrl);
        expect(File(wipePath).existsSync(), isFalse);
        expect(Directory(stageDir).existsSync(), isFalse);
      },
    );
  });

  group('Bounded streaming file reads', () {
    test('readFileBytesCapped and readFileStringCapped accept within cap and reject overflow', () async {
      final tmp = Directory.systemTemp.createTempSync('bistre_cap_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final exactFile = File('${tmp.path}${Platform.pathSeparator}exact.txt')
        ..writeAsStringSync('0123456789');
      expect(await readFileBytesCapped(exactFile, 10), hasLength(10));
      expect(await readFileStringCapped(exactFile, 10), '0123456789');
      await expectLater(
        readFileBytesCapped(exactFile, 9),
        throwsA(isA<FileSizeLimitException>()),
      );
      await expectLater(
        readFileStringCapped(exactFile, 9),
        throwsA(
          isA<FileSizeLimitException>().having(
            (e) => e.message,
            'message',
            contains('diag.validation.invalid_input'),
          ),
        ),
      );

      final multiChunk = File('${tmp.path}${Platform.pathSeparator}big.bin')
        ..writeAsBytesSync(Uint8List(256 * 1024));
      await expectLater(
        readFileBytesCapped(multiChunk, 128 * 1024),
        throwsA(
          isA<FileSizeLimitException>().having(
            (e) => e.maxBytes,
            'maxBytes',
            128 * 1024,
          ),
        ),
      );
    });
  });

  group('CrashRecorder share-code redaction', () {
    test(
      'redacts ai-provider:v1 share codes alongside API keys and bearer tokens',
      () {
        final encoded = base64Url.encode(
          utf8.encode('{"base_url":"https://x.test","api_key":"secret"}'),
        );
        final shareCode = 'ai-provider:v1:$encoded';
        const bareCode = 'ai-provider:v1:AbCdEf0123456789+/=_-xyz';
        final raw =
            'Import failed for $shareCode and $bareCode '
            'with Bearer tok_9876543210';

        final cleaned = CrashRecorder.redactSecrets(raw);
        expect(cleaned, isNot(contains('ai-provider:v1:')));
        expect(cleaned, isNot(contains('AbCdEf0123456789')));
        expect(cleaned, isNot(contains('tok_9876543210')));
        expect(cleaned, contains('[REDACTED]'));

        final tmp = Directory.systemTemp.createTempSync('bistre_redact_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        CrashRecorder.recordSync(tmp.path, StateError(raw), null);
        final persisted = CrashRecorder.readAndClearPending(tmp.path);
        expect(persisted, isNotNull);
        expect(persisted, isNot(contains('ai-provider:v1:')));
        expect(persisted, contains('[REDACTED]'));
      },
    );
  });

  group('EngineSettings privacy masking bridge field', () {
    test('defaults maskWindowTitleAndNotifications to false, round-trips JSON, and checks equality', () {
      const defaults = EngineSettings();
      expect(defaults.maskWindowTitleAndNotifications, isFalse);
      expect(defaults.toJson()['mask_window_title_and_notifications'], isFalse);

      final fromEmpty = EngineSettings.fromJson(const <String, Object?>{});
      expect(fromEmpty.maskWindowTitleAndNotifications, isFalse);

      final masked = defaults.copyWith(maskWindowTitleAndNotifications: true);
      expect(masked.maskWindowTitleAndNotifications, isTrue);
      expect(masked, isNot(equals(defaults)));

      final json = masked.toJson();
      expect(json['mask_window_title_and_notifications'], isTrue);
      final decoded = EngineSettings.fromJson(json);
      expect(decoded.maskWindowTitleAndNotifications, isTrue);
      expect(decoded, equals(masked));
      expect(decoded.hashCode, equals(masked.hashCode));

      final withDisabled = masked.copyWith(
        disabledThinkingLevels: const <String>['low', 'max'],
      );
      final sameDisabled = masked.copyWith(
        disabledThinkingLevels: List<String>.of(const <String>['low', 'max']),
      );
      expect(withDisabled, equals(sameDisabled));
      expect(withDisabled.hashCode, equals(sameDisabled.hashCode));
    });

    test('maskWindowTitleAndNotifications masks effectiveWindowTitle and syncPrivacyWindowTitle', () async {
      const channel = MethodChannel('bistre/desktop_host');
      final sentTitles = <String>[];
      Completer<String>? nextTitle;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'setWindowTitle') {
              final args = call.arguments as Map<Object?, Object?>?;
              final title = args?['title'] as String?;
              if (title != null) {
                sentTitles.add(title);
                if (nextTitle != null && !nextTitle.isCompleted) {
                  nextTitle.complete(title);
                }
              }
              return true;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..seedThread(title: 'Confidential Contract', updatedAtMs: 2000);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      await ctrl.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      expect(
        ctrl.effectiveWindowTitle(appTitle: 'Bistre'),
        'Confidential Contract — Bistre',
      );
      await ctrl.applySettingsPatch(
        (s) => s.copyWith(maskWindowTitleAndNotifications: true),
      );
      expect(ctrl.effectiveWindowTitle(appTitle: 'Bistre'), 'Bistre');
      nextTitle = Completer<String>();
      ctrl.syncPrivacyWindowTitle(appTitle: 'Bistre');
      if (Platform.isWindows || Platform.isLinux) {
        expect(await nextTitle.future, 'Bistre');
        expect(sentTitles, contains('Bistre'));
      }

      await ctrl.applySettingsPatch(
        (s) => s.copyWith(maskWindowTitleAndNotifications: false),
      );
      expect(
        ctrl.effectiveWindowTitle(appTitle: 'Bistre'),
        'Confidential Contract — Bistre',
      );
      nextTitle = Completer<String>();
      ctrl.syncPrivacyWindowTitle(appTitle: 'Bistre');
      if (Platform.isWindows || Platform.isLinux) {
        expect(await nextTitle.future, 'Confidential Contract — Bistre');
        expect(sentTitles.last, 'Confidential Contract — Bistre');
      }
    });
  });

  group('BistreDesktopHost and BistreFontManager platform hygiene', () {
    test('clipboardAttachments handles PlatformException, MissingPluginException, and bad base64', () async {
      if (Platform.isWindows || Platform.isAndroid) {
        _mockHost((call) async {
          if (call.method == 'clipboardAttachments') {
            throw PlatformException(code: 'CLIP_ERR', message: 'busy');
          }
          return null;
        });
        final onErr = await BistreDesktopHost.clipboardAttachments();
        expect(onErr.files, isEmpty);
        expect(onErr.png, isNull);

        _mockHost((_) async => throw MissingPluginException('missing'));
        final onMissing = await BistreDesktopHost.clipboardAttachments();
        expect(onMissing.files, isEmpty);
        expect(onMissing.png, isNull);

        _mockHost(
          (_) async => <String, Object?>{
            'files': <Object?>['a.txt', '', 42],
            'png': 'not@@valid@@base64!!!',
          },
        );
        final onBadB64 = await BistreDesktopHost.clipboardAttachments();
        expect(onBadB64.files, <String>['a.txt']);
        expect(onBadB64.png, isNull);

        final rawPng = Uint8List.fromList(<int>[137, 80, 78, 71]);
        _mockHost(
          (_) async => <String, Object?>{
            'files': const <String>[],
            'png': base64Encode(rawPng),
          },
        );
        final onOk = await BistreDesktopHost.clipboardAttachments();
        expect(onOk.files, isEmpty);
        expect(onOk.png, rawPng);
      } else {
        final fallback = await BistreDesktopHost.clipboardAttachments();
        expect(fallback.files, isEmpty);
        expect(fallback.png, isNull);
      }
    });

    test('readWindowBounds ignores Wayland missing coordinates and host exceptions', () async {
      _mockHost(
        (call) async => call.method == 'getWindowBounds'
            ? <String, Object?>{
                'width': 1280,
                'height': 720,
                'maximized': false,
              }
            : null,
      );
      expect(await BistreDesktopHost.readWindowBounds(), isNull);

      _mockHost(
        (call) async => call.method == 'getWindowBounds'
            ? <String, Object?>{
                'x': 64,
                'y': 48,
                'width': 1280,
                'height': 720,
                'maximized': true,
              }
            : null,
      );
      final valid = await BistreDesktopHost.readWindowBounds();
      expect(valid, isNotNull);
      expect(valid!.x, 64);
      expect(valid.y, 48);
      expect(valid.width, 1280);
      expect(valid.maximized, isTrue);

      _mockHost((_) async => throw PlatformException(code: 'ERR'));
      expect(await BistreDesktopHost.readWindowBounds(), isNull);
    });

    test('host listeners support multiple subscribers, unsubscribe handles, and snapshot safety', () async {
      final events = <String>[];
      late VoidCallback offQuick1;
      offQuick1 = BistreDesktopHost.attachQuickEntryListener(() {
        events.add('quick1');
        offQuick1();
      });
      final offQuick2 = BistreDesktopHost.attachQuickEntryListener(
        () => events.add('quick2'),
      );
      addTearDown(offQuick1);
      addTearDown(offQuick2);

      final dropped = <List<String>>[];
      void onDropA(List<String> paths) => dropped.add(<String>['A', ...paths]);
      final offDropB = BistreDesktopHost.attachFilesDroppedListener(
        (paths) => dropped.add(<String>['B', ...paths]),
      );
      BistreDesktopHost.attachFilesDroppedListener(onDropA);
      addTearDown(() => BistreDesktopHost.detachFilesDroppedListener(onDropA));
      addTearDown(offDropB);

      final themeHits = <int>[];
      final offTheme1 = BistreDesktopHost.attachSystemThemeListener(
        () => themeHits.add(1),
      );
      final offTheme2 = BistreDesktopHost.attachSystemThemeListener(
        () => themeHits.add(2),
      );
      addTearDown(offTheme1);
      addTearDown(offTheme2);

      final micChunks = <String>[];
      void onMicA(String chunk) => micChunks.add('A:$chunk');
      void onMicB(String chunk) => micChunks.add('B:$chunk');
      BistreDesktopHost.attachMicPcmListener(onMicA);
      BistreDesktopHost.attachMicPcmListener(onMicB);
      addTearDown(BistreDesktopHost.detachMicPcmListener);

      await _sendFromHost('onQuickEntry');
      await _sendFromHost('onQuickEntry');
      expect(events, <String>['quick1', 'quick2', 'quick2']);

      await _sendFromHost('onFilesDropped', <Object?>['a.png', '', 7, 'b.pdf']);
      BistreDesktopHost.detachFilesDroppedListener(onDropA);
      await _sendFromHost('onFilesDropped', <Object?>['c.txt']);
      expect(dropped, <List<String>>[
        <String>['B', 'a.png', 'b.pdf'],
        <String>['A', 'a.png', 'b.pdf'],
        <String>['B', 'c.txt'],
      ]);

      await _sendFromHost('onSystemThemeChanged');
      offTheme1();
      await _sendFromHost('onSystemThemeChanged');
      expect(themeHits, <int>[1, 2, 2]);

      await _sendFromHost('onMicPcmChunk', 'AQID');
      BistreDesktopHost.detachMicPcmListener(onMicA);
      await _sendFromHost('onMicPcmChunk', 'BAUG');
      BistreDesktopHost.detachMicPcmListener();
      await _sendFromHost('onMicPcmChunk', 'BwgJ');
      expect(micChunks, <String>['A:AQID', 'B:AQID', 'B:BAUG']);
    });

    test('async safe-path checks allow regular files/folders and reject blocked targets or symlinks', () async {
      final dir = Directory.systemTemp.createTempSync('bistre_host_async_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final sep = Platform.pathSeparator;
      final note = File('${dir.path}${sep}note.txt')..writeAsStringSync('ok');
      final exe = File('${dir.path}${sep}run.exe')..writeAsStringSync('bin');

      expect(await BistreDesktopHost.isSafeLocalFileAsync(note.path), isTrue);
      expect(await BistreDesktopHost.isSafeLocalFolderAsync(dir.path), isTrue);
      expect(
        await BistreDesktopHost.isSafeLocalFolderAsync(note.path),
        isFalse,
      );
      expect(await BistreDesktopHost.isSafeLocalFileAsync(exe.path), isFalse);
      expect(
        await BistreDesktopHost.isSafeLocalFileAsync('${exe.path}.'),
        isFalse,
      );
      expect(
        await BistreDesktopHost.isSafeLocalFileAsync(r'\\server\share\a.txt'),
        isFalse,
      );
      expect(
        await BistreDesktopHost.isSafeLocalFileAsync(
          '${dir.path}${sep}missing.txt',
        ),
        isFalse,
      );

      final blockedLink = Link('${dir.path}${sep}disguised.txt');
      final safeLink = Link('${dir.path}${sep}alias.txt');
      try {
        blockedLink.createSync(exe.path);
        safeLink.createSync(note.path);
        expect(
          await BistreDesktopHost.isSafeLocalFileAsync(blockedLink.path),
          isFalse,
        );
        expect(
          await BistreDesktopHost.isSafeLocalFileAsync(safeLink.path),
          isTrue,
        );
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        debugPrint('[bistre] symlink test skipped on host (errno=$code)');
      }
    });

    test('BistreFontManager enforces bounded async font reads and rejects oversized files', () async {
      final dir = Directory.systemTemp.createTempSync('bistre_font_cap_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final sep = Platform.pathSeparator;

      final oversized = File('${dir.path}${sep}huge.ttf');
      final raf = oversized.openSync(mode: FileMode.write);
      try {
        raf.truncateSync(BistreFontManager.maxFontFileBytes + 1);
      } finally {
        raf.closeSync();
      }
      expect(await BistreFontManager.readBoundedFontBytes(oversized), isNull);
      expect(await BistreFontManager.loadFontFromFile(oversized.path), isNull);

      final tiny = File('${dir.path}${sep}tiny.ttf')
        ..writeAsBytesSync(List<int>.filled(32, 1));
      expect(await BistreFontManager.readBoundedFontBytes(tiny), isNull);
      expect(await BistreFontManager.loadFontFromFile(tiny.path), isNull);

      final wrongExt = File('${dir.path}${sep}notes.txt')
        ..writeAsBytesSync(List<int>.filled(128, 2));
      expect(await BistreFontManager.loadFontFromFile(wrongExt.path), isNull);

      final sample = File('${dir.path}${sep}sample.otf')
        ..writeAsBytesSync(List<int>.filled(128, 3));
      final loadedBytes = await BistreFontManager.readBoundedFontBytes(
        sample,
        maxBytes: 128,
      );
      expect(loadedBytes, isNotNull);
      expect(loadedBytes!.length, 128);
      expect(
        await BistreFontManager.readBoundedFontBytes(sample, maxBytes: 127),
        isNull,
      );
      expect(
        await BistreFontManager.loadFontFromFile('${dir.path}${sep}none.ttf'),
        isNull,
      );
    });
  });

  group('Branch-aware thread export entry points', () {
    test('export helpers map markdown, html, and json extensions/filters', () {
      expect(exportFileExtension('markdown'), 'md');
      expect(exportFileExtension('html'), 'html');
      expect(exportFileExtension('json'), 'json');
      expect(exportFileFilterKey('markdown'), L10nKey.fileFilterMarkdown);
      expect(exportFileFilterKey('html'), L10nKey.fileFilterHtml);
      expect(exportFileFilterKey('json'), L10nKey.fileFilterJson);
      expect(defaultExportFileName('My Chat!', 'markdown'), 'My-Chat.md');
      expect(defaultExportFileName('My Chat!', 'html'), 'My-Chat.html');
      expect(defaultExportFileName('My Chat!', 'json'), 'My-Chat.json');
    });

    testWidgets(
      'chat header overflow menu and command palette export md, html, json',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('bistre_hdr_export_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final saves = _captureSaveDialogs(tester, dir);
        final gw = _seedExportGateway();

        await withShell(tester, gw: gw, (s) async {
          final overflow = find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.bySemanticsLabel(
              s.t(L10nKey.shellHeaderChatActions),
            ),
          );
          await tapSettled(tester, overflow);
          expect(find.text(s.t(L10nKey.chatInspectorExportMd)), findsOneWidget);
          expect(
            find.text(s.t(L10nKey.chatInspectorExportHtml)),
            findsOneWidget,
          );
          expect(
            find.text(s.t(L10nKey.chatInspectorExportJson)),
            findsOneWidget,
          );

          await tapSettled(
            tester,
            find.text(s.t(L10nKey.chatInspectorExportHtml)),
          );
          expect(gw.callsTo('exportThread').last.named['format'], 'html');
          expect(saves.last['defaultName'], 'Export-Notes.html');
          expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterHtml));
          expect(saves.last['filterSpec'], '*.html');

          final written = await tester.runAsync(() async {
            await s.controller.exportActiveThreadToFileOrClipboard(
              'html',
              saveTitle: s.t(L10nKey.chatInspectorExportHtml),
              filterLabel: s.t(L10nKey.fileFilterHtml),
            );
            return File('${dir.path}/Export-Notes.html').readAsString();
          });
          expect(written, contains('<!DOCTYPE html>'));

          s.controller.toggleCommandPalette();
          await tester.pumpAndSettle();
          await tester.enterText(
            find.descendant(
              of: find.byType(CommandPalette),
              matching: find.byType(EditableText),
            ),
            'export',
          );
          await tester.pumpAndSettle();
          expect(find.text(s.t(L10nKey.paletteExportMarkdown)), findsOneWidget);
          expect(find.text(s.t(L10nKey.paletteExportHtml)), findsOneWidget);
          expect(find.text(s.t(L10nKey.paletteExportJson)), findsOneWidget);
          await tapSettled(
            tester,
            find.text(s.t(L10nKey.paletteExportMarkdown)),
          );
          expect(gw.callsTo('exportThread').last.named['format'], 'markdown');
          expect(saves.last['defaultName'], 'Export-Notes.md');
          expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterMarkdown));
        });
      },
    );

    testWidgets(
      'inspector drawer HTML export and Settings format-specific filters',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('bistre_set_export_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final saves = _captureSaveDialogs(tester, dir);
        final gw = _seedExportGateway();

        await withShell(tester, gw: gw, (s) async {
          s.controller.toggleInspector();
          await tester.pumpAndSettle();
          await tapVisible(
            tester,
            find.text(s.t(L10nKey.chatInspectorConversationActions)),
          );
          await tapVisible(
            tester,
            find.text(s.t(L10nKey.chatInspectorExportHtml)),
          );
          expect(gw.callsTo('exportThread').last.named['format'], 'html');
          expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterHtml));
          expect(saves.last['filterSpec'], '*.html');

          s.controller.openSettings(SettingsTab.updates);
          await tester.pumpAndSettle();
          await tapVisible(
            tester,
            find.text(s.t(L10nKey.settingsSubtabUpdatesStorageBackup)),
          );
          for (final fmt in ChatExportFormat.values) {
            await tapVisible(tester, find.text(s.t(fmt.settingsKey)));
            expect(saves.last['filterLabel'], s.t(fmt.filterKey));
            expect(saves.last['filterSpec'], '*.${fmt.ext}');
          }
        });
      },
    );
  });
}

RecordingStubGateway _seedExportGateway() {
  final gw = RecordingStubGateway();
  final t = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
  final u = gw.seedNode(threadId: t.id, role: 'user', content: 'Hello');
  gw.seedNode(
    threadId: t.id,
    parentId: u.id,
    role: 'assistant',
    content: 'World',
  );
  gw.on<String>('exportThread', (c) {
    final fmt = c.named['format'] as String? ?? 'markdown';
    if (fmt == 'html') return '<!DOCTYPE html><html><body>World</body></html>';
    if (fmt == 'json') return '{"format_version":2,"threads":[]}';
    return '# Export Notes\n\n## You\n\nHello\n';
  });
  return gw;
}

List<Map<String, Object?>> _captureSaveDialogs(
  WidgetTester tester,
  Directory dir,
) {
  final calls = <Map<String, Object?>>[];
  mockHostChannel(tester, (MethodCall call) {
    if (call.method == 'saveLocalFile') {
      final args = Map<String, Object?>.from(call.arguments as Map);
      calls.add(args);
      final name = args['defaultName'] as String? ?? 'out.txt';
      return '${dir.path}/$name';
    }
    if (call.method == 'commitSavedFile') return true;
    return null;
  });
  return calls;
}
