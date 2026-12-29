import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'host_channel.dart';
import 'target_platform.dart';

/// Shared safe boolean MethodChannel invocation for platform host helpers.
Future<bool> invokeChannelBool(
  MethodChannel channel,
  String method, [
  Object? args,
]) async {
  final ok = await invokeHostChannel<bool>(
    channel,
    method,
    false,
    args: args,
    onPlatformError: (e) {
      if (isAudioHostMethod(method)) recordHostAudioError(method, e);
      debugPrint(
        '[bistre] $method failed: code=${e.code} message=${e.message} details=${e.details}',
      );
    },
    onMissingPlugin: (e) {
      if (isAudioHostMethod(method)) recordHostAudioError(method, e);
      debugPrint('[bistre] $method missing plugin: ${e.message}');
    },
  );
  if (!ok && isAudioHostMethod(method) && lastHostAudioError == null) {
    recordHostAudioFailure(method, '${method}_returned_false');
  }
  return ok;
}

typedef LinuxPlayWavFn = Future<bool> Function(Uint8List wavBytes);

@visibleForTesting
LinuxPlayWavFn? debugLinuxPlayWavOverride;

int _linuxWavGeneration = 0;
Future<void> _linuxWavTail = Future<void>.value();
int _linuxWavQueued = 0;
const int _kMaxLinuxQueuedWavChunks = 64;
const MethodChannel _kPhoneUseChannel = MethodChannel('bistre/phone_use');

Future<bool> playWavBytesImpl(
  MethodChannel channel,
  List<int> wavBytes, {
  bool waitForCompletion = false,
}) {
  clearLastHostAudioError();
  if (wavBytes.isEmpty) {
    recordHostAudioFailure('playWavBytes', 'wav_empty');
    return Future<bool>.value(false);
  }
  if (kTargetIsLinux) {
    return playLinuxWavBytesImpl(
      wavBytes,
      waitForCompletion: waitForCompletion,
    );
  }
  if (kTargetIsWindows || kTargetIsAndroid) {
    return invokeChannelBool(channel, 'playWavBytes', <String, Object?>{
      'bytes': Uint8List.fromList(wavBytes),
      'waitForCompletion': waitForCompletion,
    });
  }
  recordHostAudioFailure('playWavBytes', 'unsupported_platform');
  return Future<bool>.value(false);
}

Future<bool> playLinuxWavBytesImpl(
  List<int> wavBytes, {
  bool waitForCompletion = false,
}) async {
  if (wavBytes.isEmpty) return false;
  final bytes = wavBytes is Uint8List ? wavBytes : Uint8List.fromList(wavBytes);
  final play =
      debugLinuxPlayWavOverride ??
      (Uint8List data) => core.linuxPlayWavBytes(wavBytes: data);
  if (waitForCompletion) {
    final gen = ++_linuxWavGeneration;
    _linuxWavQueued = 0;
    try {
      return await play(bytes) && _linuxWavGeneration == gen;
    } on Object catch (e) {
      recordHostAudioError('playWavBytes', e);
      debugPrint('[bistre] linuxPlayWavBytes failed: $e');
      return false;
    }
  }
  if (_linuxWavQueued >= _kMaxLinuxQueuedWavChunks) return false;
  final gen = _linuxWavGeneration;
  _linuxWavQueued++;
  _linuxWavTail = _linuxWavTail.then((_) async {
    _linuxWavQueued = (_linuxWavQueued - 1).clamp(0, _kMaxLinuxQueuedWavChunks);
    if (_linuxWavGeneration != gen) return;
    try {
      await play(bytes);
    } on Object catch (e) {
      recordHostAudioError('playWavBytes', e);
      debugPrint('[bistre] linuxPlayWavBytes failed: $e');
    }
  });
  return true;
}

String linuxAutostartEntryImpl(String executable) {
  // Desktop Entry `Exec` quoting: the path in double quotes; `"`, `` ` `` and `$` take a
  // backslash, and a backslash is written four times (string escaping, then quoting).
  final quoted = executable.replaceAllMapped(
    RegExp(r'["`$\\]'),
    (m) => m[0] == '\\' ? r'\\\\' : '\\${m[0]}',
  );
  return '[Desktop Entry]\nType=Application\nName=Bistre\n'
      'Exec="$quoted"\nX-GNOME-Autostart-enabled=true\n';
}

Future<bool> speakTextAloudImpl(
  MethodChannel channel,
  String text, {
  String? locale,
}) async {
  final clean = text.trim();
  if (clean.isEmpty) return true;
  final bounded = clean.characters.take(4000).toString();
  final lang = (locale ?? ui.PlatformDispatcher.instance.locale.toLanguageTag())
      .trim();
  final payload = <String, Object?>{
    'text': bounded,
    if (lang.isNotEmpty) 'locale': lang,
  };
  clearLastHostAudioError();
  if (kTargetIsLinux) {
    try {
      final raw = await core.linuxHostCall(
        action: 'speak_text_aloud',
        argsJson: jsonEncode(payload),
      );
      return jsonDecode(raw) as bool? ?? false;
    } on Object catch (e) {
      recordHostAudioError('speakTextAloud', e);
      debugPrint('[bistre] linuxSpeakTextAloud failed: $e');
      return false;
    }
  }
  if (!(kTargetIsAndroid || kTargetIsWindows)) return false;
  return invokeChannelBool(channel, 'speakTextAloud', payload);
}

Future<void> stopAudioPlaybackImpl(MethodChannel channel) async {
  _linuxWavGeneration++;
  _linuxWavQueued = 0;
  if (kTargetIsLinux) {
    try {
      await core.linuxHostCall(action: 'stop_speaking', argsJson: '{}');
    } on Object catch (e) {
      debugPrint('[bistre] linuxStopSpeaking failed: $e');
    }
  }
  if (kTargetIsWindows || kTargetIsAndroid || kTargetIsLinux) {
    await invokeChannelBool(channel, 'stopAudioPlayback');
  }
}

Future<Map<String, Object?>> runComputerUseActionImpl(
  MethodChannel desktopChannel,
  Map<String, Object?> action, {
  MethodChannel phoneUseChannel = _kPhoneUseChannel,
  String Function(L10nKey key)? translateKey,
}) async {
  String tr(L10nKey key) => translateKey?.call(key) ?? '#${key.index}';
  Map<String, Object?> fail(String msg) => <String, Object?>{
    'ok': false,
    'outputText': msg,
  };
  try {
    final res = await (kTargetIsAndroid ? phoneUseChannel : desktopChannel)
        .invokeMethod<Map<Object?, Object?>>(
          kTargetIsAndroid ? 'phoneUse' : 'computerUse',
          action,
        );
    if (res == null) return fail(tr(L10nKey.hostActionNoResult));
    return <String, Object?>{
      'ok': res['ok'] as bool? ?? false,
      'outputText': res['outputText'] as String? ?? '',
      if (res['imageBase64'] is String)
        'imageBase64': res['imageBase64'] as String,
    };
  } on PlatformException catch (e) {
    return fail(e.message ?? tr(L10nKey.hostActionFailed));
  } on MissingPluginException {
    return fail(tr(L10nKey.hostActionScreenBridgeUnavailable));
  }
}

/// The normalized link when [url] is `http(s)` with a host and no login, the only links
/// Bistre hands to a browser; `null` otherwise.
String? webLinkImpl(String url) {
  final u = Uri.tryParse(url.trim());
  return u != null &&
          (u.scheme == 'http' || u.scheme == 'https') &&
          u.host.isNotEmpty &&
          u.userInfo.isEmpty
      ? u.toString()
      : null;
}

Future<bool> copyPictureImpl(
  MethodChannel channel,
  String safePath, {
  required int maxFileBytes,
  required int maxSidePx,
  void Function(ui.ImmutableBuffer buffer)? onBuffer,
}) async {
  if (kTargetIsAndroid) {
    return invokeChannelBool(channel, 'copyPicture', {'path': safePath});
  }
  final file = File(safePath);
  if (await file.length() > maxFileBytes) return false;
  final buffer = await ui.ImmutableBuffer.fromUint8List(
    await file.readAsBytes(),
  );
  onBuffer?.call(buffer);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
    } on Exception catch (e) {
      debugPrint('[bistre] copyPicture decode failed: $e');
      return false;
    }
    final w = descriptor.width, h = descriptor.height;
    final side = w > h ? w : h;
    final scale = side > maxSidePx ? maxSidePx / side : 1.0;
    int dim(int d) => side <= 0 ? d : (d * scale).round().clamp(1, maxSidePx);
    codec = await descriptor.instantiateCodec(
      targetWidth: dim(w),
      targetHeight: dim(h),
    );
    image = (await codec.getNextFrame()).image;
    final rgba = await image.toByteData(
      format: ui.ImageByteFormat.rawStraightRgba,
    );
    final png = kTargetIsWindows
        ? await image.toByteData(format: ui.ImageByteFormat.png)
        : null;
    if (rgba == null) return false;
    return await invokeChannelBool(channel, 'copyPicture', {
      'rgba': rgba.buffer.asUint8List(),
      'width': image.width,
      'height': image.height,
      if (png != null) 'png': png.buffer.asUint8List(),
    });
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}
