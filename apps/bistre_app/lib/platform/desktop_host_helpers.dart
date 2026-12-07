part of 'desktop_host.dart';

String _linuxAutostartEntryImpl(String executable) {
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

Future<bool> _speakTextAloudImpl(MethodChannel channel, String text) async {
  final clean = text.trim();
  if (clean.isEmpty) return true;
  final bounded = clean.characters.take(4000).toString();
  if (Platform.isLinux) {
    try {
      return await core.linuxSpeakTextAloud(text: bounded);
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

Future<Map<String, Object?>> _runComputerUseActionImpl(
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
