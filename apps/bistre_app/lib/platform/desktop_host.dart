import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../l10n/l10n_keys.g.dart';
import 'desktop_host_helpers.dart';
import 'desktop_host_notifications.dart';
import 'host_bridge.dart';
import 'target_platform.dart';

export 'calm_chime.dart' show NotificationCue;
export 'desktop_host_notifications.dart' show DesktopHostNotifications;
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
    await DesktopHostNotifications.cleanupChimeTempFiles();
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
/// cross-platform bridge operations delegate directly to [BistreHostBridge].
class BistreDesktopHost {
  BistreDesktopHost._();

  static final _systemThemeListeners = <VoidCallback>{};
  static final _windowBoundsListeners = <void Function(DesktopWindowBounds)>{};
  static final _hostPasteListeners = <VoidCallback>{};

  @visibleForTesting
  static Future<bool> Function()? get debugIsSystemQuietOverride =>
      DesktopHostNotifications.debugIsSystemQuietOverride;

  @visibleForTesting
  static set debugIsSystemQuietOverride(Future<bool> Function()? value) =>
      DesktopHostNotifications.debugIsSystemQuietOverride = value;

  @visibleForTesting
  static Future<bool> Function(String action, Map<String, Object?> args)?
  get debugLinuxHostCallOverride => BistreHostBridge.debugLinuxHostCallOverride;

  @visibleForTesting
  static set debugLinuxHostCallOverride(
    Future<bool> Function(String action, Map<String, Object?> args)? value,
  ) => BistreHostBridge.debugLinuxHostCallOverride = value;

  @visibleForTesting
  static void Function(ui.ImmutableBuffer buffer)?
  get debugOnCopyPictureBuffer => BistreHostBridge.debugOnCopyPictureBuffer;

  @visibleForTesting
  static set debugOnCopyPictureBuffer(
    void Function(ui.ImmutableBuffer buffer)? value,
  ) => BistreHostBridge.debugOnCopyPictureBuffer = value;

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

  static Future<void> cleanupChimeTempFiles() =>
      DesktopHostNotifications.cleanupChimeTempFiles();

  static Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) => DesktopHostNotifications.playNotificationSound(
    cue: cue,
    respectSystemQuiet: respectSystemQuiet,
  );

  static VoidCallback attachHostPasteListener(VoidCallback callback) =>
      _addListener(_hostPasteListeners, callback);
  static void detachHostPasteListener(VoidCallback callback) =>
      _hostPasteListeners.remove(callback);
  static VoidCallback attachSystemThemeListener(VoidCallback callback) =>
      _addListener(_systemThemeListeners, callback);
  static VoidCallback attachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) => _addListener(_windowBoundsListeners, callback);
  static void detachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) => _windowBoundsListeners.remove(callback);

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

  static String linuxAutostartEntry(String executable) =>
      linuxAutostartEntryImpl(executable);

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

  // Active cross-platform delegates forwarded to BistreHostBridge.
  static VoidCallback attachFilesDroppedListener(
    void Function(List<String> paths) cb,
  ) => BistreHostBridge.attachFilesDroppedListener(cb);
  static void detachFilesDroppedListener(
    void Function(List<String> paths) cb,
  ) => BistreHostBridge.detachFilesDroppedListener(cb);
  static Future<({List<String> files, Uint8List? png})>
  clipboardAttachments() => BistreHostBridge.clipboardAttachments();
  static Future<String?> pickLocalFile({
    required String title,
    required String filterLabel,
    required String filterSpec,
  }) => BistreHostBridge.pickLocalFile(
    title: title,
    filterLabel: filterLabel,
    filterSpec: filterSpec,
  );
  static Future<String?> pickLocalFolder({required String title}) =>
      BistreHostBridge.pickLocalFolder(title: title);
  static Future<String?> saveLocalFile({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
  }) => BistreHostBridge.saveLocalFile(
    title: title,
    defaultName: defaultName,
    filterLabel: filterLabel,
    filterSpec: filterSpec,
  );
  static Future<bool> isSafeLocalFolderAsync(String rawPath) =>
      BistreHostBridge.isSafeLocalFolderAsync(rawPath);
  static bool isSafeLocalFile(String rawPath) =>
      BistreHostBridge.isSafeLocalFile(rawPath);
  static Future<bool> isSafeLocalFileAsync(String rawPath) =>
      BistreHostBridge.isSafeLocalFileAsync(rawPath);
  static String? webLink(String url) => BistreHostBridge.webLink(url);
  static Future<bool> copyPicture(String filePath) =>
      BistreHostBridge.copyPicture(filePath);
  static Future<bool> playWavBytes(
    List<int> wavBytes, {
    bool waitForCompletion = false,
  }) => BistreHostBridge.playWavBytes(
    wavBytes,
    waitForCompletion: waitForCompletion,
  );
  static Future<void> stopAudioPlayback() =>
      BistreHostBridge.stopAudioPlayback();
  static VoidCallback attachMicPcmListener(void Function(String) cb) =>
      BistreHostBridge.attachMicPcmListener(cb);
  static void detachMicPcmListener([void Function(String)? cb]) =>
      BistreHostBridge.detachMicPcmListener(cb);
  static bool get canCaptureMic => BistreHostBridge.canCaptureMic;
  static bool get canDictate => BistreHostBridge.canDictate;
  static bool get canDictateOrCaptureMic =>
      BistreHostBridge.canDictateOrCaptureMic;
  static Future<bool> startMicCapture() => BistreHostBridge.startMicCapture();
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action, {
    String Function(L10nKey key)? translateKey,
  }) =>
      BistreHostBridge.runComputerUseAction(action, translateKey: translateKey);
}
