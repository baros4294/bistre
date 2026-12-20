import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/pasted_file_staging.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';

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
}
