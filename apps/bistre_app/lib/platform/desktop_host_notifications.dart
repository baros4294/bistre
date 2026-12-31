import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'host_bridge.dart';
import 'host_memory.dart' show BoundedByteLruCache;
import 'target_platform.dart';

/// Desktop alert formatting, quiet-hours checks, and notification dispatch.
class DesktopHostNotifications {
  DesktopHostNotifications._();

  static final BoundedByteLruCache<String, String> _lastFailureAlertKey =
      BoundedByteLruCache<String, String>(
        name: 'desktop_failure_alert_key',
        maxEntries: 128,
        maxBytes: 16 * 1024,
        evictOnIdle: false,
      );

  static Future<bool> Function()? debugIsSystemQuietOverride;

  static void _logNonFatal(String tag, Object error) => debugPrint(
    '[bistre] non-fatal $tag: ${CrashRecorder.redactSecrets('$error')}',
  );

  static bool claimFailureAlert(String threadId, String key) {
    if (threadId.isEmpty) return false;
    final token = key.isEmpty ? 'error' : key;
    if (_lastFailureAlertKey.get(threadId) == token) return false;
    _lastFailureAlertKey.put(
      threadId,
      token,
      bytes: (threadId.length + token.length) * 2 + 32,
    );
    return true;
  }

  static void clearFailureAlertForThread(String threadId) {
    _lastFailureAlertKey.removeWhere((k) => k == threadId);
  }

  static String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key)? translateKey,
  }) {
    final safeTitle = masked || threadTitle.trim().isEmpty
        ? 'Bistre'
        : threadTitle.trim();
    String label(L10nKey key, String fallback) =>
        translateKey?.call(key) ?? fallback;
    if (kind == 'complete') {
      return '$safeTitle: ${label(L10nKey.desktopAlertReplyReady, 'Reply ready')}';
    }
    if (kind == 'approval') {
      final cleanDetail = detail?.trim() ?? '';
      return masked || cleanDetail.isEmpty
          ? '$safeTitle: ${label(L10nKey.desktopAlertApprovalWaiting, 'Action waiting for approval')}'
          : '$safeTitle: $cleanDetail';
    }
    return '$safeTitle: ${label(L10nKey.desktopAlertActionNeeded, 'Action needed')}';
  }

  /// Whether the OS currently suppresses notification audio (Windows Focus
  /// Assist / Quiet Hours / Presentation Mode, or Linux Do Not Disturb).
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
      _logNonFatal('linux_is_system_quiet', e);
      return false;
    }
  }

  /// Sends a native OS notification (Windows tray balloon, Android
  /// notification, or Linux `notify-send`).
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
      // Windows silences the legacy balloon beep (NIIF_NOSOUND) and plays Bistre's cue.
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

  /// No-op retained for desktop lifecycle shutdown compatibility; chime playback
  /// now runs in memory over Rust FFI without writing temporary WAV files.
  static Future<void> cleanupChimeTempFiles() async {}

  /// Plays Bistre's notification cue immediately. When [respectSystemQuiet] is
  /// true, suppresses playback during OS Quiet Hours or Do Not Disturb.
  static Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) async {
    if (respectSystemQuiet && await isSystemQuiet()) return false;
    final wav = CalmChime.wavBytes(cue);
    if (kTargetIsDesktop || kTargetIsAndroid) {
      return BistreHostBridge.playWavBytes(
        wav,
        waitForCompletion: kTargetIsLinux,
      );
    }
    return false;
  }
}
