import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'crash_recorder.dart';

Future<T> invokeHostMethod<T>(
  MethodChannel channel,
  String method, {
  Object? args,
  required T fallback,
}) async {
  try {
    return await channel.invokeMethod<T>(method, args) ?? fallback;
  } on PlatformException catch (e) {
    debugPrint(
      '[bistre] non-fatal $method: ${CrashRecorder.redactSecrets('$e')}',
    );
    return fallback;
  } on MissingPluginException {
    return fallback;
  }
}

/// Shared safe boolean MethodChannel invocation for platform host helpers.
Future<bool> invokeChannelBool(
  MethodChannel channel,
  String method, [
  Object? args,
]) => invokeHostMethod<bool>(channel, method, args: args, fallback: false);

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
}) async {
  if (wavBytes.isEmpty) return false;
  if (Platform.isLinux) {
    return playLinuxWavBytesImpl(
      wavBytes,
      waitForCompletion: waitForCompletion,
    );
  }
  if (!(Platform.isWindows || Platform.isAndroid)) return false;
  return invokeChannelBool(channel, 'playWavBytes', <String, Object?>{
    'bytes': Uint8List.fromList(wavBytes),
    'waitForCompletion': waitForCompletion,
  });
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
  return '[Desktop Entry]\n'
      'Type=Application\n'
      'Name=Bistre\n'
      'Exec="$quoted"\n'
      'X-GNOME-Autostart-enabled=true\n';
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
  if (Platform.isLinux) {
    try {
      final raw = await core.linuxHostCall(
        action: 'speak_text_aloud',
        argsJson: jsonEncode(payload),
      );
      return jsonDecode(raw) as bool? ?? false;
    } on Object catch (e) {
      debugPrint('[bistre] linuxSpeakTextAloud failed: $e');
      return false;
    }
  }
  if (!(Platform.isAndroid || Platform.isWindows)) return false;
  return invokeChannelBool(channel, 'speakTextAloud', payload);
}

Future<void> stopAudioPlaybackImpl(MethodChannel channel) async {
  _linuxWavGeneration++;
  _linuxWavQueued = 0;
  if (Platform.isLinux) {
    try {
      await core.linuxHostCall(action: 'stop_speaking', argsJson: '{}');
    } on Object catch (e) {
      debugPrint('[bistre] linuxStopSpeaking failed: $e');
    }
  }
  if (Platform.isWindows || Platform.isAndroid || Platform.isLinux) {
    await invokeChannelBool(channel, 'stopAudioPlayback');
  }
}

Future<Map<String, Object?>> runComputerUseActionImpl(
  MethodChannel desktopChannel,
  Map<String, Object?> action, {
  MethodChannel phoneUseChannel = _kPhoneUseChannel,
  String Function(L10nKey key)? translateKey,
}) async {
  String tr(L10nKey key) => translateKey?.call(key) ?? key.key;
  Map<String, Object?> fail(String msg) => <String, Object?>{
    'ok': false,
    'outputText': msg,
  };
  try {
    final res = Platform.isAndroid
        ? await phoneUseChannel.invokeMethod<Map<Object?, Object?>>(
            'phoneUse',
            action,
          )
        : await desktopChannel.invokeMethod<Map<Object?, Object?>>(
            'computerUse',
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
