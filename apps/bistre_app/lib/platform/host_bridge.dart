import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_icu_runtime.dart' show bidiIsolateAuto;
import '../l10n/l10n_keys.g.dart';
import 'calm_chime.dart' show NotificationCue;
import 'crash_recorder.dart';
import 'desktop_host_helpers.dart';
import 'desktop_window_bounds.dart';
import 'host_channel.dart';
import 'host_handoff_models.dart';
import 'host_memory.dart' show BoundedByteLruCache;
import 'target_platform.dart';

export 'calm_chime.dart' show NotificationCue;
export 'desktop_window_bounds.dart';
export 'host_channel.dart'
    show
        HostAudioError,
        clearLastHostAudioError,
        lastHostAudioError,
        recordHostAudioFailure;

/// Largest pasted picture taken from the clipboard (bytes of PNG).
const int kMaxPastedImageBytes = 32 * 1024 * 1024;

/// Largest picture file Copy picture reads, in bytes.
const int kHostMaxCopiedPictureFileBytes = 64 * 1024 * 1024;

/// Longest side of a copied picture, in pixels.
const int kHostMaxCopiedPictureSidePx = 4096;

/// Platform-neutral alert hooks shared across desktop and Android builds.
///
/// Desktop builds satisfy this via [DesktopHostDelegate]; Android builds
/// register a lightweight delegate without importing `desktop_host.dart`.
abstract interface class HostAlertDelegate {
  bool claimFailureAlert(String threadId, String key);
  void clearFailureAlertForThread(String threadId);
  String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  });
  Future<void> notifyIfUnfocused({
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
    bool Function()? shouldSkip,
  });
}

/// Shared alert body formatting and per-thread failure deduplication state.
class HostAlertBridge {
  HostAlertBridge._();

  static final BoundedByteLruCache<String, String> _lastFailureAlertKey =
      BoundedByteLruCache<String, String>(
        name: 'desktop_failure_alert_key',
        maxEntries: 128,
        maxBytes: 16 * 1024,
        evictOnIdle: false,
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

  static String formatAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  }) {
    final safeTitle = masked || threadTitle.trim().isEmpty
        ? 'Bistre'
        : threadTitle.trim();
    final isolatedTitle = bidiIsolateAuto(safeTitle);
    String format(L10nKey key, Map<String, Object?> args, String fallback) =>
        translateKey?.call(key, args) ?? fallback;
    if (kind == 'complete') {
      return format(L10nKey.desktopAlertReplyReady, <String, Object?>{
        'title': isolatedTitle,
      }, '$isolatedTitle: Reply ready');
    }
    if (kind == 'approval') {
      final cleanDetail = detail?.trim() ?? '';
      if (masked || cleanDetail.isEmpty) {
        return format(L10nKey.desktopAlertApprovalWaiting, <String, Object?>{
          'title': isolatedTitle,
        }, '$isolatedTitle: Action waiting for approval');
      }
      final isolatedDetail = bidiIsolateAuto(cleanDetail);
      return format(L10nKey.desktopAlertApprovalDetail, <String, Object?>{
        'title': isolatedTitle,
        'detail': isolatedDetail,
      }, '$isolatedTitle: $isolatedDetail');
    }
    return format(L10nKey.desktopAlertActionNeeded, <String, Object?>{
      'title': isolatedTitle,
    }, '$isolatedTitle: Action needed');
  }
}

/// Entrypoint-wired desktop-only host hooks.
///
/// Desktop entrypoints register the live implementation from `desktop_host.dart`.
/// Android entrypoints leave this unset so `BistreDesktopHost` is tree-shaken out
/// of Android AOT snapshots.
abstract interface class DesktopHostDelegate implements HostAlertDelegate {
  Future<void> setWindowTitle(String title);
  Future<DesktopWindowBounds?> readWindowBounds();
  Future<void> restoreWindowBounds(DesktopWindowBounds bounds);
  Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  });
  VoidCallback attachSystemThemeListener(VoidCallback callback);
  void detachSystemThemeListener(VoidCallback callback);
  Future<void> setTrayEnabled(bool enabled);
  Future<void> setTrayLabels({required String open, required String quit});
  Future<bool> setAutoStart(bool enabled);
  Future<void> presentWindow({String? activationToken});
  Future<void> quitWindow();
  Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  });
}

/// Periodic playback progress payload emitted by native hosts.
typedef HostMediaPlaybackProgress = ({
  int positionMs,
  int durationMs,
  bool isPlaying,
});

/// Decoded audio duration and normalized amplitude peaks from native or WAV probing.
typedef HostAudioProbeResult = ({int durationMs, List<double> peaks});

/// Cross-platform native host bridge (`bistre/desktop_host` MethodChannel) shared
/// by Android and Desktop builds without pulling desktop-only chrome, tray, window
/// bounds, or calm-chime code into Android AOT snapshots.
class BistreHostBridge {
  BistreHostBridge._();

  static const MethodChannel channel = MethodChannel(kBistreHostChannelName);
  static DesktopHostDelegate? _desktop;
  static HostAlertDelegate? _alerts;

  static DesktopHostDelegate? get desktop => _desktop;
  static set desktop(DesktopHostDelegate? value) => _desktop = value;

  static HostAlertDelegate? get alerts => _alerts ?? _desktop;
  static set alerts(HostAlertDelegate? value) {
    _alerts = identical(value, _desktop) ? null : value;
  }

  static final List<Future<void> Function(MethodCall call)> _extraHandlers = [];
  static final _micPcmListeners = <void Function(String)>{};
  static final _dictationPartialListeners = <void Function(String)>{};
  static final _filesDroppedListeners = <void Function(List<String>)>{};
  static final _mediaPlaybackFailedListeners = <void Function(String?)>{};
  static final _mediaPlaybackProgressListeners =
      <void Function(HostMediaPlaybackProgress)>{};
  static final _mediaPlaybackCompletedListeners = <void Function(int)>{};
  static double _lastMicInputLevel = 0.0;
  static bool _channelHandlerAttached = false;

  /// Latest normalized microphone input RMS level (`0.0..=1.0`) from capture frames.
  static double get lastMicInputLevel => _lastMicInputLevel;

  static Future<bool> Function(String action, Map<String, Object?> args)?
  debugLinuxHostCallOverride;

  static void Function(ui.ImmutableBuffer buffer)? debugOnCopyPictureBuffer;

  static bool get _isDesktop => kTargetIsDesktop;
  static bool get _isWinOrAndroid => kTargetIsWindows || kTargetIsAndroid;
  static bool get _isSupportedHost => _isDesktop || kTargetIsAndroid;

  static void registerExtraHostCallHandler(
    Future<void> Function(MethodCall call) handler,
  ) {
    if (!_extraHandlers.contains(handler)) _extraHandlers.add(handler);
  }

  static void ensureChannelHandler() {
    if (_channelHandlerAttached || !_isSupportedHost) return;
    _channelHandlerAttached = true;
    channel.setMethodCallHandler(_handleHostCall);
  }

  static Future<void> _handleHostCall(MethodCall call) async {
    switch (call.method) {
      case 'onMediaPlaybackFailed':
        final detail = switch (call.arguments) {
          final String s when s.trim().isNotEmpty => s.trim(),
          final Map<Object?, Object?> m => (m['message'] as String?)?.trim(),
          _ => null,
        };
        for (final l in List<void Function(String?)>.of(
          _mediaPlaybackFailedListeners,
        )) {
          l(detail);
        }
      case 'onMediaPlaybackProgress':
        if (call.arguments case final Map<Object?, Object?> raw) {
          final posMs = (raw['positionMs'] as num?)?.toInt() ?? 0;
          final durMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
          final playing = raw['isPlaying'] == true;
          final progress = (
            positionMs: posMs < 0 ? 0 : posMs,
            durationMs: durMs < 0 ? 0 : durMs,
            isPlaying: playing,
          );
          for (final l in List<void Function(HostMediaPlaybackProgress)>.of(
            _mediaPlaybackProgressListeners,
          )) {
            l(progress);
          }
        }
      case 'onMediaPlaybackCompleted':
        final durMs = switch (call.arguments) {
          final Map<Object?, Object?> m =>
            ((m['durationMs'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
          final num n => n.toInt().clamp(0, 1 << 30),
          _ => 0,
        };
        for (final l in List<void Function(int)>.of(
          _mediaPlaybackCompletedListeners,
        )) {
          l(durMs);
        }
      case 'onFilesDropped':
        if (call.arguments case final List<Object?> raw) {
          final paths = raw
              .whereType<String>()
              .where((p) => p.isNotEmpty)
              .toList();
          for (final l in List.of(_filesDroppedListeners)) {
            l(paths);
          }
        }
      case 'onMicPcmChunk':
        if (call.arguments case final String b64 when b64.isNotEmpty) {
          for (final l in List.of(_micPcmListeners)) {
            l(b64);
          }
        }
      case 'onDictationPartial':
        if (call.arguments case final String text when text.isNotEmpty) {
          for (final l in List.of(_dictationPartialListeners)) {
            l(text);
          }
        }
      default:
        for (final handler in List.of(_extraHandlers)) {
          await handler(call);
        }
    }
  }

  static void _logNonFatal(String tag, Object error) => debugPrint(
    '[bistre] non-fatal $tag: ${CrashRecorder.redactSecrets('$error')}',
  );

  static Future<T> invoke<T>(String method, T fallback, [Object? args]) =>
      invokeHostChannel<T>(
        channel,
        method,
        fallback,
        args: args,
        onPlatformError: (e) {
          if (isAudioHostMethod(method)) recordHostAudioError(method, e);
          _logNonFatal(
            method,
            'code=${e.code} message=${e.message} details=${e.details}',
          );
        },
        onMissingPlugin: (e) {
          if (isAudioHostMethod(method)) recordHostAudioError(method, e);
          _logNonFatal(method, 'missing_plugin=${e.message}');
        },
      );

  static Future<bool> invokeBool(String method, [Object? args]) async {
    final ok = await invoke<bool>(method, false, args);
    if (!ok && isAudioHostMethod(method) && lastHostAudioError == null) {
      recordHostAudioFailure(method, '${method}_returned_false');
    }
    return ok;
  }

  static Future<bool> invokeHostOrLinux(
    String method,
    String action,
    Map<String, Object?> args,
  ) async {
    if (_isWinOrAndroid) return invokeBool(method, args);
    if (!kTargetIsLinux) return false;
    if (debugLinuxHostCallOverride case final hook?) return hook(action, args);
    try {
      await core.linuxHostCall(action: action, argsJson: jsonEncode(args));
      return true;
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal linux_$action: $e');
      return false;
    }
  }

  static VoidCallback _attachListener<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    ensureChannelHandler();
    return () => listeners.remove(callback);
  }

  static VoidCallback attachMediaPlaybackFailedListener(
    void Function(String? detail) cb,
  ) => _attachListener(_mediaPlaybackFailedListeners, cb);

  static void detachMediaPlaybackFailedListener(
    void Function(String? detail) cb,
  ) => _mediaPlaybackFailedListeners.remove(cb);

  static VoidCallback attachMediaPlaybackProgressListener(
    void Function(HostMediaPlaybackProgress progress) cb,
  ) => _attachListener(_mediaPlaybackProgressListeners, cb);

  static void detachMediaPlaybackProgressListener(
    void Function(HostMediaPlaybackProgress progress) cb,
  ) => _mediaPlaybackProgressListeners.remove(cb);

  static VoidCallback attachMediaPlaybackCompletedListener(
    void Function(int durationMs) cb,
  ) => _attachListener(_mediaPlaybackCompletedListeners, cb);

  static void detachMediaPlaybackCompletedListener(
    void Function(int durationMs) cb,
  ) => _mediaPlaybackCompletedListeners.remove(cb);

  static VoidCallback attachFilesDroppedListener(
    void Function(List<String> paths) cb,
  ) => _attachListener(_filesDroppedListeners, cb);

  static void detachFilesDroppedListener(
    void Function(List<String> paths) cb,
  ) => _filesDroppedListeners.remove(cb);

  static VoidCallback attachMicPcmListener(
    void Function(String pcmBase64) cb,
  ) => _attachListener(_micPcmListeners, cb);

  static void detachMicPcmListener([void Function(String)? cb]) =>
      cb == null ? _micPcmListeners.clear() : _micPcmListeners.remove(cb);

  static VoidCallback attachDictationPartialListener(
    void Function(String partialText) cb,
  ) => _attachListener(_dictationPartialListeners, cb);

  static Uint8List? _boundedBytes(Uint8List bytes) =>
      bytes.isEmpty || bytes.length > kMaxPastedImageBytes ? null : bytes;

  static Uint8List? decodeScreenshotPayload(Object? raw) {
    if (raw is Uint8List) return _boundedBytes(raw);
    if (raw is List<int>) {
      return raw.isEmpty || raw.length > kMaxPastedImageBytes
          ? null
          : Uint8List.fromList(raw);
    }
    if (raw is String && raw.isNotEmpty) {
      try {
        return _boundedBytes(base64Decode(raw));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  static Future<({List<String> files, Uint8List? png})>
  clipboardAttachments() async {
    const empty = (files: <String>[], png: null);
    if (kTargetIsLinux) {
      try {
        final got = await core.linuxClipboardAttachments();
        final png = got.png;
        return (
          files: got.files,
          png: png != null && png.length <= kMaxPastedImageBytes ? png : null,
        );
      } on Object catch (e) {
        _logNonFatal('linux_clipboard', e);
        return empty;
      }
    }
    if (!_isWinOrAndroid) return empty;
    final raw = await invoke<Object?>('clipboardAttachments', null);
    if (raw is! Map<Object?, Object?>) return empty;
    final files = [
      if (raw['files'] case final List<Object?> listed)
        ...listed.whereType<String>().where((p) => p.isNotEmpty),
    ];
    return (files: files, png: decodeScreenshotPayload(raw['png']));
  }

  static Future<int> totalMemoryBytes() async =>
      kTargetIsWindows ? invoke<int>('getTotalMemoryBytes', 0) : 0;

  static bool get canSaveFiles => _isSupportedHost;
  static bool get canOpenFiles => _isSupportedHost;
  static bool get canCopyPictures => _isSupportedHost;
  static bool get canCaptureMic => _isSupportedHost;
  static bool get canDictate => kTargetIsAndroid;
  static bool get canDictateOrCaptureMic => canDictate || canCaptureMic;

  static Future<String?> _fileDialog(
    String method,
    Map<String, Object?> args,
  ) => _isSupportedHost ? invoke<String?>(method, null, args) : Future.value();

  static Future<String?> pickLocalFile({
    required String title,
    required String filterLabel,
    required String filterSpec,
  }) => _fileDialog('pickLocalFile', {
    'title': title,
    'filterLabel': filterLabel,
    'filterSpec': filterSpec,
  });

  static Future<String?> pickLocalFolder({required String title}) async {
    final chosen = (await _fileDialog('pickLocalFolder', {
      'title': title,
    }))?.trim();
    return chosen != null && chosen.isNotEmpty ? chosen : null;
  }

  static Future<String?> saveLocalFile({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
  }) => _fileDialog('saveLocalFile', {
    'title': title,
    'defaultName': defaultName,
    'filterLabel': filterLabel,
    'filterSpec': filterSpec,
  });

  static const Set<String> blockedOpenExtensions = <String>{
    'exe', 'com', 'bat', 'cmd', 'ps1', 'psm1', 'vbs', 'vbe', 'js', 'jse', //
    'wsf', 'wsh', 'msi', 'msp', 'scr', 'pif', 'cpl', 'hta', 'jar', 'lnk',
    'url', 'reg', 'inf', 'dll', 'sys', 'drv', 'msc', 'sh', 'appimage',
    'desktop', 'command', 'pkg', 'dmg', 'apk', 'msix', 'appx', 'py', 'rb',
    'pl', 'scf', 'svg', 'chm',
  };

  static bool _isUncOrBlocked(String path) {
    final unix = path.replaceAll(r'\', '/');
    if (unix.startsWith('//')) return true;
    final name = unix
        .replaceFirst(RegExp(r'[\.\s]+$'), '')
        .split('/')
        .where((p) => p.isNotEmpty)
        .lastOrNull;
    if (name == null) return true;
    final dot = name.lastIndexOf('.');
    return dot > 0 &&
        blockedOpenExtensions.contains(name.substring(dot + 1).toLowerCase());
  }

  static String? _resolveSafeLocalEntity(
    String rawPath, {
    required bool isDir,
  }) {
    final path = rawPath.trim();
    bool matches(String p) => isDir
        ? FileSystemEntity.isDirectorySync(p)
        : FileSystemEntity.isFileSync(p);
    if (path.isEmpty || _isUncOrBlocked(path) || !matches(path)) return null;
    try {
      final resolved = (isDir ? Directory(path) : File(path))
          .resolveSymbolicLinksSync();
      return _isUncOrBlocked(resolved) || !matches(resolved) ? null : resolved;
    } on FileSystemException {
      return null;
    }
  }

  static Future<String?> _resolveSafeLocalEntityAsync(
    String rawPath, {
    required bool isDir,
  }) async {
    final path = rawPath.trim();
    if (path.isEmpty || _isUncOrBlocked(path)) return null;
    final expected = isDir
        ? FileSystemEntityType.directory
        : FileSystemEntityType.file;
    if ((await FileStat.stat(path)).type != expected) return null;
    try {
      final entity = isDir ? Directory(path) : File(path);
      final resolved = await entity.resolveSymbolicLinks();
      if (_isUncOrBlocked(resolved)) return null;
      return (await FileStat.stat(resolved)).type == expected ? resolved : null;
    } on FileSystemException {
      return null;
    }
  }

  static bool isSafeLocalFolder(String rawPath) =>
      _resolveSafeLocalEntity(rawPath, isDir: true) != null;
  static Future<bool> isSafeLocalFolderAsync(String rawPath) async =>
      await _resolveSafeLocalEntityAsync(rawPath, isDir: true) != null;
  static bool isSafeLocalFile(String rawPath) =>
      _resolveSafeLocalEntity(rawPath, isDir: false) != null;
  static Future<bool> isSafeLocalFileAsync(String rawPath) async =>
      await _resolveSafeLocalEntityAsync(rawPath, isDir: false) != null;
  static String? webLink(String url) => webLinkImpl(url);

  static Future<bool> openWebLink(String url) async {
    final link = webLink(url);
    return link != null &&
        await invokeHostOrLinux('openWebLink', 'open_web_link', {'url': link});
  }

  static Future<bool> installUpdate(String apkPath) async =>
      kTargetIsAndroid && await invokeBool('installUpdate', {'path': apkPath});

  static Future<bool> openFile(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    return safePath != null &&
        await invokeHostOrLinux('openFile', 'open_file', {'path': safePath});
  }

  static Future<void> openFolder(String dirPath) async {
    final safePath = await _resolveSafeLocalEntityAsync(dirPath, isDir: true);
    if (safePath == null || !_isDesktop) return;
    await invokeHostOrLinux('openFolder', 'open_folder', {'path': safePath});
  }

  static Future<bool> copyPicture(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    if (safePath == null || !canCopyPictures) return false;
    return copyPictureImpl(
      channel,
      safePath,
      maxFileBytes: kHostMaxCopiedPictureFileBytes,
      maxSidePx: kHostMaxCopiedPictureSidePx,
      onBuffer: debugOnCopyPictureBuffer,
    );
  }

  static Future<bool> playMediaFile({
    required String path,
    required String title,
    required bool video,
    int startPositionMs = 0,
    double playbackRate = 1.0,
  }) async {
    clearLastHostAudioError();
    return _isSupportedHost &&
        await invokeBool('playMediaFile', {
          'path': path,
          'title': title,
          'video': video,
          'startPositionMs': startPositionMs < 0 ? 0 : startPositionMs,
          'playbackRate': playbackRate,
        });
  }

  static Future<bool> pauseAudioPlayback() async =>
      _isSupportedHost && await invokeBool('pauseAudioPlayback');

  static Future<bool> resumeAudioPlayback() async =>
      _isSupportedHost && await invokeBool('resumeAudioPlayback');

  static Future<bool> seekAudioPlayback(Duration position) async {
    final ms = position.inMilliseconds;
    return _isSupportedHost &&
        await invokeBool('seekAudioPlayback', {'positionMs': ms < 0 ? 0 : ms});
  }

  static Future<bool> setAudioPlaybackRate(double rate) async =>
      _isSupportedHost &&
      await invokeBool('setAudioPlaybackRate', {'rate': rate});

  static Future<HostAudioProbeResult?> probeAudioFile({
    required String path,
    int barCount = 44,
  }) async {
    if (!_isSupportedHost || path.trim().isEmpty) return null;
    final raw = await invoke<Map<Object?, Object?>?>('probeAudioFile', null, {
      'path': path,
      'barCount': barCount,
    });
    if (raw == null) return null;
    final durMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
    final rawPeaks = raw['peaks'];
    if (durMs <= 0 || rawPeaks is! List<Object?> || rawPeaks.isEmpty) {
      return null;
    }
    final peaks = <double>[
      for (final item in rawPeaks)
        if (item is num && item.isFinite) item.toDouble().clamp(0.16, 1.0),
    ];
    if (peaks.isEmpty) return null;
    return (durationMs: durMs, peaks: List<double>.unmodifiable(peaks));
  }

  static Future<bool> playWavBytes(
    List<int> wavBytes, {
    bool waitForCompletion = false,
  }) =>
      playWavBytesImpl(channel, wavBytes, waitForCompletion: waitForCompletion);
  static Future<void> stopAudioPlayback() => stopAudioPlaybackImpl(channel);
  static Future<core.DesktopAudioVolume?> setAudioVolume({
    required double volume,
    bool muted = false,
  }) => setDesktopAudioVolumeImpl(volume: volume, muted: muted);
  static Future<List<core.DesktopAudioDevice>> listAudioDevices() =>
      listDesktopAudioDevicesImpl();
  static Future<bool> startMicCapture() async {
    clearLastHostAudioError();
    _lastMicInputLevel = 0.0;
    if (!canCaptureMic) return false;
    if (kTargetIsDesktop) {
      return startDesktopMicCaptureImpl(
        onPcmBase64: (b64) {
          for (final listener in List.of(_micPcmListeners)) {
            listener(b64);
          }
        },
        onLevel: (level) => _lastMicInputLevel = level,
        onError: (err) => _logNonFatal('mic_capture', err),
      );
    }
    return invokeBool('startMicCapture');
  }

  static Future<void> stopMicCapture() async {
    _lastMicInputLevel = 0.0;
    if (!canCaptureMic) return;
    if (kTargetIsDesktop) {
      await stopDesktopMicCaptureImpl();
      return;
    }
    await invokeBool('stopMicCapture');
  }

  static Future<String?> dictateVoiceOnce() => canDictate
      ? invoke<String?>('dictateVoiceOnce', null)
      : Future<String?>.value();
  static Future<void> stopVoiceDictation() async =>
      canDictate ? await invokeBool('stopVoiceDictation') : null;
  static Future<bool> speakTextAloud(String text, {String? locale}) =>
      speakTextAloudImpl(channel, text, locale: locale);
  static Future<bool> trimHostMemory() async =>
      _isSupportedHost && await invokeBool('trimHostMemory');
  static Future<List<HostHandoff>> consumePendingHandoffs({
    MethodChannel channel = BistreHostBridge.channel,
    bool? isSupportedOverride,
  }) async => !(isSupportedOverride ?? (kTargetIsAndroid || kTargetIsLinux))
      ? const <HostHandoff>[]
      : HostHandoff.parseList(
          await invokeHostChannel<Object?>(
            channel,
            'consumePendingHandoffs',
            null,
          ),
        );
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action, {
    String Function(L10nKey key)? translateKey,
  }) => runComputerUseActionImpl(channel, action, translateKey: translateKey);
}
