import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'desktop_host_helpers.dart';
import 'host_bridge.dart';
import 'target_platform.dart';

/// Desktop alert formatting, quiet-hours checks, notification dispatch, and
/// Linux chime temporary file lifecycle.
class DesktopHostNotifications {
  DesktopHostNotifications._();

  static const _kChimeTempPrefix = 'bistre_chime_';
  static const _kMaxStaleChimeSweep = 32;
  static const _kMaxTempDirScan = 512;

  static Directory? _chimeTempDir;
  static final Map<NotificationCue, File> _chimeTempFiles =
      <NotificationCue, File>{};
  static final Map<String, String> _lastFailureAlertKey = <String, String>{};

  static Future<bool> Function()? debugIsSystemQuietOverride;

  static void _logNonFatal(String tag, Object error) => debugPrint(
    '[bistre] non-fatal $tag: ${CrashRecorder.redactSecrets('$error')}',
  );

  static bool claimFailureAlert(String threadId, String key) {
    if (threadId.isEmpty) return false;
    final token = key.isEmpty ? 'error' : key;
    if (_lastFailureAlertKey[threadId] == token) return false;
    _lastFailureAlertKey[threadId] = token;
    return true;
  }

  static void clearFailureAlertForThread(String threadId) {
    _lastFailureAlertKey.remove(threadId);
  }

  static String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
  }) {
    final safeTitle = masked || threadTitle.trim().isEmpty
        ? 'Bistre'
        : threadTitle.trim();
    if (kind == 'complete') return '$safeTitle: Reply ready';
    if (kind == 'approval') {
      final cleanDetail = detail?.trim() ?? '';
      return masked || cleanDetail.isEmpty
          ? '$safeTitle: Action waiting for approval'
          : '$safeTitle: $cleanDetail';
    }
    return '$safeTitle: Action needed';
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

  /// Deletes the temporary Linux chime directory and cached cue files asynchronously.
  static Future<void> cleanupChimeTempFiles() async {
    final dir = _chimeTempDir;
    _chimeTempDir = null;
    _chimeTempFiles.clear();
    if (dir == null) return;
    await _runChimeIo('chime_cleanup', () => _deleteChimeDir(dir.path));
  }

  static Future<void> _runChimeIo(
    String tag,
    Future<void> Function() work,
  ) async {
    try {
      await work();
    } on FileSystemException catch (e) {
      _logNonFatal(tag, e);
    }
  }

  static Future<void> _deleteChimeDir(String dirPath) async {
    if ((await FileStat.stat(dirPath)).type == FileSystemEntityType.directory) {
      await Directory(dirPath).delete(recursive: true);
    }
  }

  static Future<void> _sweepStaleChimeDirs(String tempPath) async {
    var scanned = 0, swept = 0;
    await for (final entity in Directory(tempPath).list(followLinks: false)) {
      if (++scanned > _kMaxTempDirScan || swept >= _kMaxStaleChimeSweep) break;
      if (entity is! Directory) continue;
      final name = entity.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .lastOrNull;
      if (name == null || !name.startsWith(_kChimeTempPrefix)) continue;
      swept++;
      await _deleteChimeDir(entity.path);
    }
  }

  /// Plays Bistre's notification cue immediately. When [respectSystemQuiet] is
  /// true, suppresses playback during OS Quiet Hours or Do Not Disturb.
  static Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) async {
    if (respectSystemQuiet && await isSystemQuiet()) return false;
    final wav = CalmChime.wavBytes(cue);
    if (kTargetIsWindows || kTargetIsAndroid) {
      return BistreHostBridge.playWavBytes(wav);
    }
    if (!kTargetIsLinux) return false;
    try {
      if (await playLinuxWavBytesImpl(wav, waitForCompletion: true)) {
        return true;
      }
    } on Object catch (e) {
      _logNonFatal('linux_play_wav_bytes', e);
    }
    return _playLinuxChimeFallback(cue, wav);
  }

  static Future<bool> _playLinuxChimeFallback(
    NotificationCue cue,
    List<int> wav,
  ) async {
    try {
      var chimeFile = _chimeTempFiles[cue];
      if (chimeFile != null &&
          (await FileStat.stat(chimeFile.path)).type !=
              FileSystemEntityType.file) {
        _chimeTempFiles.remove(cue);
        chimeFile = null;
      }
      if (chimeFile == null) {
        var dir = _chimeTempDir;
        if (dir == null ||
            (await FileStat.stat(dir.path)).type !=
                FileSystemEntityType.directory) {
          final sysTemp = Directory.systemTemp;
          await _runChimeIo(
            'chime_sweep',
            () => _sweepStaleChimeDirs(sysTemp.path),
          );
          dir = await sysTemp.createTemp(_kChimeTempPrefix);
          _chimeTempDir = dir;
        }
        chimeFile = File('${dir.path}/bistre_cue_${cue.name}.wav');
        await chimeFile.writeAsBytes(wav, flush: true);
        _chimeTempFiles[cue] = chimeFile;
      }
      return await BistreHostBridge.invokeBool('playMediaFile', {
        'path': chimeFile.path,
        'title': 'Bistre',
        'video': false,
      });
    } on Object catch (e) {
      _logNonFatal('linux_chime_fallback', e);
      return false;
    }
  }
}
