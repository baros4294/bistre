import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;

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

Future<bool> speakTextAloudImpl(MethodChannel channel, String text) async {
  final clean = text.trim();
  if (clean.isEmpty) return true;
  final bounded = clean.characters.take(4000).toString();
  if (Platform.isLinux) {
    try {
      final raw = await core.linuxHostCall(
        action: 'speak_text_aloud',
        argsJson: jsonEncode(<String, Object?>{'text': bounded}),
      );
      return jsonDecode(raw) as bool? ?? false;
    } catch (e) {
      debugPrint('[bistre] linuxSpeakTextAloud failed: $e');
      return false;
    }
  }
  if (!(Platform.isAndroid || Platform.isWindows)) return false;
  try {
    return await channel.invokeMethod<bool>('speakTextAloud', <String, Object?>{
          'text': bounded,
        }) ??
        false;
  } on PlatformException catch (e) {
    debugPrint('[bistre] speakTextAloud failed: ${e.code}');
    return false;
  } on MissingPluginException {
    return false;
  }
}

Future<void> stopAudioPlaybackImpl(MethodChannel channel) async {
  if (Platform.isLinux) {
    try {
      await core.linuxHostCall(action: 'stop_speaking', argsJson: '{}');
    } catch (e) {
      debugPrint('[bistre] linuxStopSpeaking failed: $e');
    }
  }
  if (Platform.isWindows || Platform.isAndroid || Platform.isLinux) {
    try {
      await channel.invokeMethod<bool>('stopAudioPlayback');
    } on PlatformException catch (e) {
      debugPrint('[bistre] stopAudioPlayback failed: ${e.code}');
    } on MissingPluginException {
      // Headless test runner without platform channel.
    }
  }
}

Future<T?> invokeVoiceChannel<T>(
  MethodChannel channel,
  String method, {
  required bool supported,
}) async {
  if (!supported) return null;
  try {
    return await channel.invokeMethod<T>(method);
  } on PlatformException catch (e) {
    debugPrint('[bistre] $method failed: ${e.code}');
    return null;
  } on MissingPluginException {
    return null;
  }
}

Future<Map<String, Object?>> runComputerUseActionImpl(
  MethodChannel desktopChannel,
  MethodChannel phoneUseChannel,
  Map<String, Object?> action,
) async {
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
    if (res == null) {
      return const <String, Object?>{
        'ok': false,
        'outputText': 'Native host bridge returned no result.',
      };
    }
    return <String, Object?>{
      'ok': res['ok'] as bool? ?? false,
      'outputText': res['outputText'] as String? ?? '',
      if (res['imageBase64'] is String)
        'imageBase64': res['imageBase64'] as String,
    };
  } on PlatformException catch (e) {
    return <String, Object?>{
      'ok': false,
      'outputText': e.message ?? 'Host action failed.',
    };
  } on MissingPluginException {
    return const <String, Object?>{
      'ok': false,
      'outputText': 'Native screen-control bridge is unavailable on this host.',
    };
  }
}
