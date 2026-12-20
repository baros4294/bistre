import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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

  test(
    'readWindowBounds ignores Wayland missing coordinates and host exceptions',
    () async {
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
    },
  );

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
    expect(await BistreDesktopHost.isSafeLocalFolderAsync(note.path), isFalse);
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
}
