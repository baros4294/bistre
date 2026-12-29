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

typedef DesktopPlayWavFn = Future<bool> Function(
  Uint8List wavBytes, {
  required bool waitForCompletion,
});
typedef DesktopStartMicFn = Future<bool> Function({
  required void Function(Uint8List pcm16, double rmsLevel) onFrame,
  required void Function(String error) onError,
});

@visibleForTesting
DesktopPlayWavFn? debugDesktopPlayWavOverride;

@visibleForTesting
Future<void> Function()? debugDesktopStopPlaybackOverride;

@visibleForTesting
DesktopStartMicFn? debugDesktopStartMicCaptureOverride;

@visibleForTesting
Future<void> Function()? debugDesktopStopMicCaptureOverride;

@visibleForTesting
Future<core.DesktopAudioVolume> Function({
  required double volume,
  required bool muted,
})?
debugDesktopSetVolumeOverride;

@visibleForTesting
Future<List<core.DesktopAudioDevice>> Function()?
debugDesktopListDevicesOverride;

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
  if (kTargetIsDesktop) {
    return playDesktopWavBytesImpl(
      wavBytes,
      waitForCompletion: waitForCompletion,
    );
  }
  if (kTargetIsAndroid) {
    return invokeChannelBool(channel, 'playWavBytes', <String, Object?>{
      'bytes': Uint8List.fromList(wavBytes),
      'waitForCompletion': waitForCompletion,
    });
  }
  recordHostAudioFailure('playWavBytes', 'unsupported_platform');
  return Future<bool>.value(false);
}

bool _desktopPlaybackActive = false;
bool _desktopMicActive = false;

Future<bool> playDesktopWavBytesImpl(
  List<int> wavBytes, {
  bool waitForCompletion = false,
}) async {
  if (wavBytes.isEmpty) return false;
  final bytes = wavBytes is Uint8List ? wavBytes : Uint8List.fromList(wavBytes);
  try {
    if (debugDesktopPlayWavOverride case final hook?) {
      final ok = await hook(bytes, waitForCompletion: waitForCompletion);
      if (!ok && lastHostAudioError == null) {
        recordHostAudioFailure('playWavBytes', 'playWavBytes_returned_false');
      }
      return ok;
    }
    _desktopPlaybackActive = true;
    await core.audioPlayWavBytes(
      wavBytes: bytes,
      waitForCompletion: waitForCompletion,
    );
    return true;
  } on Object catch (e) {
    recordHostAudioError('playWavBytes', e);
    debugPrint('[bistre] audioPlayWavBytes failed: $e');
    return false;
  }
}

Future<bool> startDesktopMicCaptureImpl({
  required void Function(String pcmBase64) onPcmBase64,
  required void Function(double rmsLevel) onLevel,
  required void Function(String error) onError,
}) async {
  void handleFrame(Uint8List pcm16, double rmsLevel) {
    onLevel(rmsLevel);
    if (pcm16.isNotEmpty) {
      onPcmBase64(base64Encode(pcm16));
    }
  }

  void handleError(String error) {
    recordHostAudioError('startMicCapture', error);
    onError(error);
  }

  try {
    if (debugDesktopStartMicCaptureOverride case final hook?) {
      final ok = await hook(onFrame: handleFrame, onError: handleError);
      if (!ok && lastHostAudioError == null) {
        recordHostAudioFailure(
          'startMicCapture',
          'startMicCapture_returned_false',
        );
      }
      return ok;
    }
    _desktopMicActive = true;
    await core.audioStartMicCapture(onFrame: handleFrame, onError: handleError);
    return true;
  } on Object catch (e) {
    _desktopMicActive = false;
    recordHostAudioError('startMicCapture', e);
    debugPrint('[bistre] audioStartMicCapture failed: $e');
    return false;
  }
}

Future<void> stopDesktopMicCaptureImpl() async {
  try {
    if (debugDesktopStopMicCaptureOverride case final hook?) {
      await hook();
      return;
    }
    if (!_desktopMicActive || !core.BistreNativeBridge.isInitialized) return;
    _desktopMicActive = false;
    await core.audioStopMicCapture();
  } on Object catch (e) {
    debugPrint('[bistre] audioStopMicCapture failed: $e');
  }
}

Future<core.DesktopAudioVolume?> setDesktopAudioVolumeImpl({
  required double volume,
  bool muted = false,
}) async {
  if (!kTargetIsDesktop) return null;
  try {
    if (debugDesktopSetVolumeOverride case final hook?) {
      return await hook(volume: volume, muted: muted);
    }
    return await core.audioSetVolume(volume: volume, muted: muted);
  } on Object catch (e) {
    recordHostAudioError('setAudioVolume', e);
    debugPrint('[bistre] audioSetVolume failed: $e');
    return null;
  }
}

Future<List<core.DesktopAudioDevice>> listDesktopAudioDevicesImpl() async {
  if (!kTargetIsDesktop) return const <core.DesktopAudioDevice>[];
  try {
    if (debugDesktopListDevicesOverride case final hook?) {
      return await hook();
    }
    return await core.audioListDevices();
  } on Object catch (e) {
    recordHostAudioError('listAudioDevices', e);
    debugPrint('[bistre] audioListDevices failed: $e');
    return const <core.DesktopAudioDevice>[];
  }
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
  if (kTargetIsDesktop) {
    try {
      if (debugDesktopStopPlaybackOverride case final hook?) {
        await hook();
      } else if (_desktopPlaybackActive &&
          core.BistreNativeBridge.isInitialized) {
        _desktopPlaybackActive = false;
        await core.audioStopPlayback();
      }
    } on Object catch (e) {
      debugPrint('[bistre] audioStopPlayback failed: $e');
    }
  }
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
