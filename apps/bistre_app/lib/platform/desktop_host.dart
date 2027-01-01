import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'desktop_host_helpers.dart';
import 'host_bridge.dart';
import 'target_platform.dart';

export 'calm_chime.dart' show NotificationCue;
export 'desktop_window_bounds.dart';
export 'host_bridge.dart' show kMaxPastedImageBytes;

/// Wires desktop-only host actions and MethodChannel callbacks into [BistreHostBridge].
void registerDesktopHostHooks() {
  BistreHostBridge.alerts = null;
  BistreHostBridge.desktop = const _LiveDesktopHostDelegate();
  BistreHostBridge.registerExtraHostCallHandler(
    BistreDesktopHost._handleDesktopOnlyHostCall,
  );
}

class _LiveDesktopHostDelegate implements DesktopHostDelegate {
  const _LiveDesktopHostDelegate();

  @override
  Future<void> setWindowTitle(String title) async {
    if (!kTargetIsDesktop || title.trim().isEmpty) return;
    await BistreHostBridge.invokeBool('setWindowTitle', {'title': title});
  }

  @override
  Future<DesktopWindowBounds?> readWindowBounds() =>
      BistreDesktopHost.readWindowBounds();

  @override
  Future<void> restoreWindowBounds(DesktopWindowBounds bounds) async {
    if (kTargetIsDesktop) {
      await BistreHostBridge.invokeBool('setWindowBounds', bounds.toHostMap());
    }
  }

  @override
  Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  }) async {
    if (!kTargetIsDesktop) return;
    await BistreHostBridge.invokeBool('setWindowTheme', {
      'isDark': isDark,
      'captionRgb': captionColor.toARGB32() & 0x00FFFFFF,
      'textRgb': textColor.toARGB32() & 0x00FFFFFF,
      'borderRgb': borderColor.toARGB32() & 0x00FFFFFF,
    });
  }

  @override
  VoidCallback attachSystemThemeListener(VoidCallback callback) =>
      BistreDesktopHost.attachSystemThemeListener(callback);

  @override
  void detachSystemThemeListener(VoidCallback callback) =>
      BistreDesktopHost._systemThemeListeners.remove(callback);

  @override
  Future<void> setTrayEnabled(bool enabled) async {
    if (kTargetIsWindows) {
      await BistreHostBridge.invokeBool('setTrayEnabled', {'enabled': enabled});
    }
  }

  @override
  Future<void> setTrayLabels({required String open, required String quit}) =>
      BistreDesktopHost.setTrayLabels(open: open, quit: quit);

  @override
  Future<bool> setAutoStart(bool enabled) async {
    if (kTargetIsLinux) {
      final xdg = (Platform.environment['XDG_CONFIG_HOME'] ?? '').trim();
      final config = xdg.isNotEmpty
          ? xdg
          : '${Platform.environment['HOME'] ?? ''}/.config';
      final content = enabled
          ? linuxAutostartEntryImpl(
              BistreDesktopHost._resolveLinuxAutostartExecutable(),
            )
          : null;
      return Isolate.run(
        () => BistreDesktopHost._writeLinuxAutostartSync(config, content),
      );
    }
    if (!kTargetIsWindows) return false;
    return BistreHostBridge.invokeBool('setAutoStart', {'enabled': enabled});
  }

  @override
  Future<void> presentWindow({String? activationToken}) async {
    if (!kTargetIsLinux) return;
    final token = activationToken?.trim() ?? '';
    await BistreHostBridge.invokeBool(
      'presentWindow',
      token.isNotEmpty ? <String, Object?>{'activationToken': token} : null,
    );
  }

  @override
  Future<void> quitWindow() async {
    if (!kTargetIsLinux) return;
    await BistreHostBridge.invokeBool('quitWindow');
  }

  @override
  Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) => DesktopHostNotifications.playNotificationSound(
    cue: cue,
    respectSystemQuiet: respectSystemQuiet,
  );
  @override
  bool claimFailureAlert(String threadId, String key) =>
      DesktopHostNotifications.claimFailureAlert(threadId, key);
  @override
  void clearFailureAlertForThread(String threadId) =>
      DesktopHostNotifications.clearFailureAlertForThread(threadId);
  @override
  String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  }) => DesktopHostNotifications.formatDesktopAlertBody(
    kind: kind,
    threadTitle: threadTitle,
    masked: masked,
    detail: detail,
    translateKey: translateKey,
  );
  @override
  Future<void> notifyIfUnfocused({
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
    bool Function()? shouldSkip,
  }) => BistreDesktopHost.notifyIfUnfocused(
    body: body,
    playSound: playSound,
    cue: cue,
    urgency: urgency,
    threadId: threadId,
    shouldSkip: shouldSkip,
  );
}

/// Thin native desktop host bridge (`bistre/desktop_host`).
///
/// Desktop-only window, tray, autostart, and notification hooks live here;
/// cross-platform bridge operations live directly on [BistreHostBridge].
class BistreDesktopHost {
  BistreDesktopHost._();

  static final _systemThemeListeners = <VoidCallback>{};
  static final _windowBoundsListeners = <void Function(DesktopWindowBounds)>{};
  static final _hostPasteListeners = <VoidCallback>{};

  static VoidCallback _addListener<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    ensureChannelHandler();
    return () => listeners.remove(callback);
  }

  static Future<void> _handleDesktopOnlyHostCall(MethodCall call) async {
    switch (call.method) {
      case 'onSystemThemeChanged':
        for (final l in List<VoidCallback>.of(_systemThemeListeners)) {
          l();
        }
      case 'onHostPaste':
        for (final l in List<VoidCallback>.of(_hostPasteListeners)) {
          l();
        }
      case 'onWindowBoundsChanged':
        if (DesktopWindowBounds.tryParseMap(call.arguments) case final b?) {
          for (final l in List.of(_windowBoundsListeners)) {
            l(b);
          }
        }
    }
  }

  static void ensureChannelHandler() {
    registerDesktopHostHooks();
    BistreHostBridge.ensureChannelHandler();
  }

  static Future<void> notifyIfUnfocused({
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
    bool Function()? shouldSkip,
  }) async {
    if (shouldSkip?.call() == true) return;
    if (await isWindowFocused()) return;
    if (shouldSkip?.call() == true) return;
    await DesktopHostNotifications.showNotification(
      title: 'Bistre',
      body: body,
      playSound: playSound,
      cue: cue,
      urgency: urgency,
      threadId: threadId,
    );
  }

  static VoidCallback attachHostPasteListener(VoidCallback callback) =>
      _addListener(_hostPasteListeners, callback);
  static VoidCallback attachSystemThemeListener(VoidCallback callback) =>
      _addListener(_systemThemeListeners, callback);
  static VoidCallback attachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) => _addListener(_windowBoundsListeners, callback);

  static Future<bool> isWindowFocused() async {
    if (!kTargetIsDesktop) {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    }
    return BistreHostBridge.invoke<bool>('isWindowFocused', true);
  }

  static String _resolveLinuxAutostartExecutable() {
    final appImage = (Platform.environment['APPIMAGE'] ?? '').trim();
    return appImage.startsWith('/') &&
            !appImage.startsWith('/tmp/.mount_') &&
            !RegExp(r'[\r\n\x00]').hasMatch(appImage)
        ? appImage
        : Platform.resolvedExecutable;
  }

  static bool _writeLinuxAutostartSync(String configDir, String? content) {
    final entry = File('$configDir/autostart/dev.bistre.bistre_app.desktop');
    final legacy = File('$configDir/autostart/bistre.desktop');
    try {
      if (legacy.existsSync()) legacy.deleteSync();
      if (content == null) {
        if (entry.existsSync()) entry.deleteSync();
      } else {
        entry.parent.createSync(recursive: true);
        entry.writeAsStringSync(content);
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static Future<void> setTrayLabels({
    required String open,
    required String quit,
  }) async {
    if (kTargetIsWindows) {
      await BistreHostBridge.invokeBool('setTrayLabels', {
        'open': open,
        'quit': quit,
      });
    }
  }

  static Future<DesktopWindowBounds?> readWindowBounds() async =>
      kTargetIsDesktop
      ? DesktopWindowBounds.tryParseMap(
          await BistreHostBridge.invoke<Object?>('getWindowBounds', null),
        )
      : null;
}

/// Desktop alert formatting, quiet-hours checks, and notification dispatch.
class DesktopHostNotifications {
  DesktopHostNotifications._();

  static Future<bool> Function()? debugIsSystemQuietOverride;

  static bool claimFailureAlert(String threadId, String key) =>
      HostAlertBridge.claimFailureAlert(threadId, key);

  static void clearFailureAlertForThread(String threadId) =>
      HostAlertBridge.clearFailureAlertForThread(threadId);

  static String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  }) => HostAlertBridge.formatAlertBody(
    kind: kind,
    threadTitle: threadTitle,
    masked: masked,
    detail: detail,
    translateKey: translateKey,
  );

  static Future<bool> isSystemQuiet() async {
    if (debugIsSystemQuietOverride case final override?) return override();
    if (kTargetIsWindows) {
      return BistreHostBridge.invoke<bool>('isSystemQuiet', false);
    }
    if (!kTargetIsLinux) return false;
    try {
      final raw = await core.linuxHostCall(
        action: 'is_system_quiet',
        argsJson: '{}',
      );
      return jsonDecode(raw) as bool? ?? false;
    } on Object catch (e) {
      debugPrint(
        '[bistre] non-fatal linux_is_system_quiet: ${CrashRecorder.redactSecrets('$e')}',
      );
      return false;
    }
  }

  static Future<void> showNotification({
    required String title,
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
  }) async {
    final level = urgency == 'critical' ? 'critical' : 'normal';
    if (kTargetIsWindows || kTargetIsAndroid) {
      await BistreHostBridge.invokeBool('showNotification', <String, Object?>{
        'title': title,
        'body': body,
        'playSound': kTargetIsAndroid && playSound,
        'urgency': level,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      });
      if (kTargetIsWindows && playSound) {
        unawaited(playNotificationSound(cue: cue, respectSystemQuiet: true));
      }
      return;
    }
    if (!kTargetIsLinux) return;
    if (level == 'critical') {
      await BistreHostBridge.invokeBool('setWindowUrgent', {'urgent': true});
    }
    await BistreHostBridge.invokeHostOrLinux('showNotification', 'notify', {
      'title': title,
      'body': body,
      'play_sound': false,
      'urgency': level,
    });
    if (playSound) {
      unawaited(playNotificationSound(cue: cue, respectSystemQuiet: true));
    }
  }

  static Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) async {
    if (respectSystemQuiet && await isSystemQuiet()) return false;
    final wav = CalmChime.wavBytes(cue);
    return (kTargetIsDesktop || kTargetIsAndroid) &&
        await BistreHostBridge.playWavBytes(
          wav,
          waitForCompletion: kTargetIsLinux,
        );
  }
}
