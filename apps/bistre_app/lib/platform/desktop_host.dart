import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'desktop_host_helpers.dart';
import 'host_bridge.dart';
import 'host_channel.dart';
import 'target_platform.dart';

export 'calm_chime.dart' show NotificationCue;
export 'desktop_window_bounds.dart';
export 'host_bridge.dart' show kMaxPastedImageBytes;

/// Wires desktop-only host actions and MethodChannel callbacks into [BistreHostBridge].
void registerDesktopHostHooks() {
  BistreHostBridge.desktop = const _LiveDesktopHostDelegate();
  BistreHostBridge.registerExtraHostCallHandler(
    BistreDesktopHost._handleDesktopOnlyHostCall,
  );
}

class _LiveDesktopHostDelegate implements DesktopHostDelegate {
  const _LiveDesktopHostDelegate();

  @override
  Future<void> setWindowTitle(String title) =>
      BistreDesktopHost.setWindowTitle(title);
  @override
  Future<DesktopWindowBounds?> readWindowBounds() =>
      BistreDesktopHost.readWindowBounds();
  @override
  Future<void> restoreWindowBounds(DesktopWindowBounds bounds) =>
      BistreDesktopHost.restoreWindowBounds(bounds);
  @override
  Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  }) => BistreDesktopHost.syncWindowTheme(
    isDark: isDark,
    captionColor: captionColor,
    textColor: textColor,
    borderColor: borderColor,
  );
  @override
  VoidCallback attachSystemThemeListener(VoidCallback callback) =>
      BistreDesktopHost.attachSystemThemeListener(callback);
  @override
  void detachSystemThemeListener(VoidCallback callback) =>
      BistreDesktopHost.detachSystemThemeListener(callback);
  @override
  Future<void> setTrayEnabled(bool enabled) =>
      BistreDesktopHost.setTrayEnabled(enabled);
  @override
  Future<void> setTrayLabels({required String open, required String quit}) =>
      BistreDesktopHost.setTrayLabels(open: open, quit: quit);
  @override
  Future<bool> setAutoStart(bool enabled) =>
      BistreDesktopHost.setAutoStart(enabled);
  @override
  Future<void> quitWindow() => BistreDesktopHost.quitWindow();
  @override
  Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) => BistreDesktopHost.playNotificationSound(
    cue: cue,
    respectSystemQuiet: respectSystemQuiet,
  );
  @override
  bool claimFailureAlert(String threadId, String key) =>
      BistreDesktopHost.claimFailureAlert(threadId, key);
  @override
  void clearFailureAlertForThread(String threadId) =>
      BistreDesktopHost.clearFailureAlertForThread(threadId);
  @override
  String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
  }) => BistreDesktopHost.formatDesktopAlertBody(
    kind: kind,
    threadTitle: threadTitle,
    masked: masked,
    detail: detail,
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
/// On Windows, communicates directly with `FlutterWindow` in `windows/runner/`
/// (zero third-party Flutter plugins) for:
/// - Windows 11 native DWM caption/text/border tinting & rounded corners
/// - Native `IFileOpenDialog` / `IFileSaveDialog`
/// - `ShellExecuteW` folder opening
/// - Multi-monitor-safe window geometry persistence
///
/// Safely degrades to no-op on Android, Linux, or widget tests.
/// Largest picture file Copy picture reads, in bytes.
const int kMaxCopiedPictureFileBytes = 64 * 1024 * 1024;

/// Longest side of a copied picture, in pixels; a larger one is scaled down to it (the
/// runners refuse more than its square).
const int kMaxCopiedPictureSidePx = 4096;

class BistreDesktopHost {
  BistreDesktopHost._();

  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');
  static final _systemThemeListeners = <VoidCallback>{};
  static final _windowBoundsListeners = <void Function(DesktopWindowBounds)>{};
  static final _hostPasteListeners = <VoidCallback>{};
  static Directory? _chimeTempDir;
  static final Map<NotificationCue, File> _chimeTempFiles =
      <NotificationCue, File>{};
  static const _kChimeTempPrefix = 'bistre_chime_';
  static const _kMaxStaleChimeSweep = 32, _kMaxTempDirScan = 512;

  @visibleForTesting
  static Future<bool> Function()? debugIsSystemQuietOverride;

  static final Map<String, String> _lastFailureAlertKey = <String, String>{};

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
      return masked
          ? '$safeTitle: Action waiting for approval'
          : '$safeTitle: ${detail?.trim().isNotEmpty == true ? detail!.trim() : 'Action waiting for approval'}';
    }
    return '$safeTitle: Action needed';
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
    await showNotification(
      title: 'Bistre',
      body: body,
      playSound: playSound,
      cue: cue,
      urgency: urgency,
      threadId: threadId,
    );
  }

  static Uint8List? decodeScreenshotPayload(Object? raw) {
    if (raw is Uint8List) {
      return raw.isEmpty || raw.length > kMaxPastedImageBytes ? null : raw;
    }
    if (raw is List<int>) {
      if (raw.isEmpty || raw.length > kMaxPastedImageBytes) return null;
      return Uint8List.fromList(raw);
    }
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = base64Decode(raw);
        return decoded.isEmpty || decoded.length > kMaxPastedImageBytes
            ? null
            : decoded;
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  static void _logNonFatal(String tag, Object error) => debugPrint(
    '[bistre] non-fatal $tag: ${CrashRecorder.redactSecrets('$error')}',
  );

  static VoidCallback _addListener<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    ensureChannelHandler();
    return () => listeners.remove(callback);
  }

  static void _notifyVoid(Set<VoidCallback> ls) {
    for (final l in List<VoidCallback>.of(ls)) l();
  }

  static void _notify<T>(Set<void Function(T)> listeners, T value) =>
      List<void Function(T)>.of(listeners).forEach((l) => l(value));

  static Future<void> _handleDesktopOnlyHostCall(MethodCall call) async {
    switch (call.method) {
      case 'onSystemThemeChanged':
        _notifyVoid(_systemThemeListeners);
      case 'onHostPaste':
        _notifyVoid(_hostPasteListeners);
      case 'onWindowBoundsChanged':
        if (DesktopWindowBounds.tryParseMap(call.arguments) case final b?) {
          _notify(_windowBoundsListeners, b);
        }
    }
  }

  static bool get _isDesktop => kTargetIsDesktop;
  static bool get _isWinOrAndroid => kTargetIsWindows || kTargetIsAndroid;
  static bool get _isSupportedHost => _isDesktop || kTargetIsAndroid;

  static void ensureChannelHandler() {
    registerDesktopHostHooks();
    BistreHostBridge.ensureChannelHandler();
  }

  /// A file [playMediaFile] started could not be decoded. Returns an unsubscribe callback.
  static VoidCallback attachMediaPlaybackFailedListener(
    VoidCallback callback,
  ) => BistreHostBridge.attachMediaPlaybackFailedListener(callback);

  /// Removes [callback] from playback-failure listeners.
  static void detachMediaPlaybackFailedListener(VoidCallback callback) =>
      BistreHostBridge.detachMediaPlaybackFailedListener(callback);

  /// Synthetic host paste (such as Windows Win+V Clipboard History click-to-paste).
  static VoidCallback attachHostPasteListener(VoidCallback callback) =>
      _addListener(_hostPasteListeners, callback);

  /// Removes [callback] from host-paste listeners.
  static void detachHostPasteListener(VoidCallback callback) =>
      _hostPasteListeners.remove(callback);

  static Future<T> _invoke<T>(String method, T fallback, [Object? args]) =>
      invokeHostChannel<T>(
        _channel,
        method,
        fallback,
        args: args,
        onPlatformError: (e) => _logNonFatal(
          method,
          'code=${e.code} message=${e.message} details=${e.details}',
        ),
      );

  static Future<bool> _invokeBool(String method, [Object? args]) =>
      _invoke<bool>(method, false, args);

  /// Plays a local sound or video file in Bistre's player: Media Foundation on Windows,
  /// GStreamer on Linux (when installed), `MediaPlayer` and a video screen on Android.
  /// `false` when the player cannot start it.
  static Future<bool> playMediaFile({
    required String path,
    required String title,
    required bool video,
  }) async =>
      _isSupportedHost &&
      await _invokeBool('playMediaFile', {
        'path': path,
        'title': title,
        'video': video,
      });

  /// Files dragged onto the window (Windows, Linux) or the app (Android); the host keeps at
  /// most 16 per drop (Android copies each into the app's cache first).
  static VoidCallback attachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) => BistreHostBridge.attachFilesDroppedListener(callback);

  /// Removes [callback] from drop listeners.
  static void detachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) => BistreHostBridge.detachFilesDroppedListener(callback);

  /// The files or the picture (PNG/JPEG/WebP bytes, at most [kMaxPastedImageBytes]) copied to the
  /// clipboard: Windows and Android through the host, Linux through core (`wl-paste` or
  /// `xclip`); empty on error or unsupported hosts.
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
    final raw = await _invoke<Object?>('clipboardAttachments', null);
    if (raw is! Map<Object?, Object?>) return empty;
    final files = [
      if (raw['files'] case final List<Object?> listed)
        ...listed.whereType<String>().where((p) => p.isNotEmpty),
    ];
    return (files: files, png: decodeScreenshotPayload(raw['png']));
  }

  static VoidCallback attachSystemThemeListener(VoidCallback callback) =>
      _addListener(_systemThemeListeners, callback);

  /// Removes [callback] from system-theme listeners.
  static void detachSystemThemeListener(VoidCallback callback) =>
      _systemThemeListeners.remove(callback);

  static VoidCallback attachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) => _addListener(_windowBoundsListeners, callback);

  static void detachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) => _windowBoundsListeners.remove(callback);

  /// Syncs Windows 11 native title bar colors cleanly to Bistre's active theme.
  static Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  }) async {
    if (!_isDesktop) return;
    await _invokeBool('setWindowTheme', {
      'isDark': isDark,
      'captionRgb': captionColor.toARGB32() & 0x00FFFFFF,
      'textRgb': textColor.toARGB32() & 0x00FFFFFF,
      'borderRgb': borderColor.toARGB32() & 0x00FFFFFF,
    });
  }

  /// Sets the native window caption (`<chat title> - Bistre`, live run progress included).
  static Future<void> setWindowTitle(String title) async {
    if (!_isDesktop || title.trim().isEmpty) return;
    await _invokeBool('setWindowTitle', {'title': title});
  }

  /// Total physical memory in bytes on Windows (`0` when unknown).
  static Future<int> totalMemoryBytes() async =>
      kTargetIsWindows ? _invoke<int>('getTotalMemoryBytes', 0) : 0;

  /// Whether this platform has the native open and save file dialogs (Windows
  /// `IFileDialog`, Linux GTK, Android SAF); elsewhere [pickLocalFile] and [saveLocalFile] return null.
  static bool get canSaveFiles => _isSupportedHost;

  static Future<String?> _fileDialog(
    String method,
    Map<String, Object?> args,
  ) => _isSupportedHost ? _invoke<String?>(method, null, args) : Future.value();

  /// Opens a native OS file picker for local fonts (`.ttf`/`.otf`) or custom icons.
  static Future<String?> pickLocalFile({
    required String title,
    required String filterLabel,
    required String filterSpec,
  }) => _fileDialog('pickLocalFile', {
    'title': title,
    'filterLabel': filterLabel,
    'filterSpec': filterSpec,
  });

  /// Opens a native OS folder picker (Windows `IFileOpenDialog` `FOS_PICKFOLDERS`,
  /// Android `ACTION_OPEN_DOCUMENT_TREE`, Linux parent-attached `GtkFileChooserNative`).
  static Future<String?> pickLocalFolder({required String title}) async {
    final chosen = (await _fileDialog('pickLocalFolder', {
      'title': title,
    }))?.trim();
    return chosen != null && chosen.isNotEmpty ? chosen : null;
  }

  /// Whether the native desktop window is currently the OS foreground window.
  static Future<bool> isWindowFocused() async {
    // Elsewhere the embedder reports focus through the app lifecycle (inactive = unfocused).
    if (!_isDesktop) {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    }
    return _invoke<bool>('isWindowFocused', true);
  }

  /// Whether the OS currently suppresses notification audio (Windows Focus Assist /
  /// Quiet Hours / Presentation Mode, or Linux Do Not Disturb).
  static Future<bool> isSystemQuiet() async {
    if (debugIsSystemQuietOverride case final override?) return override();
    if (kTargetIsWindows) return _invoke<bool>('isSystemQuiet', false);
    if (kTargetIsLinux) {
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
    return false;
  }

  /// Sends a native OS notification (Windows tray balloon / Android notification / Linux `notify-send`).
  static Future<void> showNotification({
    required String title,
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
  }) async {
    final level = urgency == 'critical' ? 'critical' : 'normal';
    if (kTargetIsWindows) {
      // Silence the legacy Windows balloon beep (NIIF_NOSOUND) and play Bistre's editorial cue.
      await _invokeBool('showNotification', {
        'title': title,
        'body': body,
        'playSound': false,
        'urgency': level,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      });
      if (playSound) {
        unawaited(playNotificationSound(cue: cue, respectSystemQuiet: true));
      }
    } else if (kTargetIsAndroid) {
      await _invokeBool('showNotification', {
        'title': title,
        'body': body,
        'playSound': playSound,
        'urgency': level,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      });
    } else if (kTargetIsLinux) {
      if (level == 'critical') {
        await _invokeBool('setWindowUrgent', {'urgent': true});
      }
      // Core runs notify-send contained with suppress-sound:true; Bistre plays its own cue.
      await _invokeHostOrLinux('showNotification', 'notify', {
        'title': title,
        'body': body,
        'play_sound': false,
        'urgency': level,
      });
      if (playSound) {
        unawaited(playNotificationSound(cue: cue, respectSystemQuiet: true));
      }
    }
  }

  /// Resolves the Linux autostart executable path, preferring a validated absolute
  /// `APPIMAGE` path over `Platform.resolvedExecutable` so AppImage installs never
  /// record ephemeral `/tmp/.mount_*` paths.
  static String resolveLinuxAutostartExecutable({
    Map<String, String>? environment,
    String? resolvedExecutable,
  }) {
    final appImage = ((environment ?? Platform.environment)['APPIMAGE'] ?? '')
        .trim();
    return appImage.startsWith('/') &&
            !appImage.startsWith('/tmp/.mount_') &&
            !RegExp(r'[\r\n\x00]').hasMatch(appImage)
        ? appImage
        : (resolvedExecutable ?? Platform.resolvedExecutable);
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

  /// Registers or unregisters run-on-startup (`HKCU\...\Run` on Windows, an XDG
  /// `~/.config/autostart/dev.bistre.bistre_app.desktop` entry on Linux).
  static Future<bool> setAutoStart(bool enabled) async {
    if (kTargetIsLinux) {
      final xdg = (Platform.environment['XDG_CONFIG_HOME'] ?? '').trim();
      final config = xdg.isNotEmpty
          ? xdg
          : '${Platform.environment['HOME'] ?? ''}/.config';
      final content = enabled
          ? linuxAutostartEntry(resolveLinuxAutostartExecutable())
          : null;
      return Isolate.run(() => _writeLinuxAutostartSync(config, content));
    }
    if (!kTargetIsWindows) return false;
    return _invokeBool('setAutoStart', {'enabled': enabled});
  }

  /// The XDG autostart entry that starts [executable] at sign-in.
  static String linuxAutostartEntry(String executable) =>
      linuxAutostartEntryImpl(executable);

  /// The tray menu's labels (Open, Quit) in the app's language.
  static Future<void> setTrayLabels({
    required String open,
    required String quit,
  }) async {
    if (kTargetIsWindows) {
      await _invokeBool('setTrayLabels', {'open': open, 'quit': quit});
    }
  }

  /// Enables or disables the native system tray icon.
  static Future<void> setTrayEnabled(bool enabled) async {
    if (kTargetIsWindows)
      await _invokeBool('setTrayEnabled', {'enabled': enabled});
  }

  /// Opens a native OS save-file dialog (for SQLite backups or Markdown/JSON chat export).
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

  /// Extensions never handed to the OS "open" verb (mirrors Rust
  /// `process_util::BLOCKED_OPEN_EXTENSIONS` and Windows runner `IsBlockedOpenExtension`).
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

  /// `true` only for an existing local directory that is neither a Windows UNC network path
  /// (probing one sends SMB credentials) nor named like an executable or shortcut.
  static bool isSafeLocalFolder(String rawPath) =>
      _resolveSafeLocalEntity(rawPath, isDir: true) != null;

  /// Async off-UI-isolate equivalent of [isSafeLocalFolder].
  static Future<bool> isSafeLocalFolderAsync(String rawPath) async =>
      await _resolveSafeLocalEntityAsync(rawPath, isDir: true) != null;

  /// Opens `dirPath` in the native OS file explorer (safe local folders only).
  static Future<void> openFolder(String dirPath) async {
    final safePath = await _resolveSafeLocalEntityAsync(dirPath, isDir: true);
    if (safePath == null || !_isDesktop) return;
    await _invokeHostOrLinux('openFolder', 'open_folder', {'path': safePath});
  }

  /// `true` for an existing local file that is neither a Windows UNC network path nor named
  /// like an executable, script, or shortcut (after stripping trailing dots/spaces and
  /// resolving symlinks).
  static bool isSafeLocalFile(String rawPath) =>
      _resolveSafeLocalEntity(rawPath, isDir: false) != null;

  /// Async off-UI-isolate equivalent of [isSafeLocalFile].
  static Future<bool> isSafeLocalFileAsync(String rawPath) async =>
      await _resolveSafeLocalEntityAsync(rawPath, isDir: false) != null;

  /// Whether this platform can hand a file to its default app (on Android, the app the
  /// user picks).
  static bool get canOpenFiles => _isSupportedHost;

  /// The normalized link when [url] is `http(s)` with a host and no login, the only links
  /// Bistre hands to a browser; `null` otherwise.
  static String? webLink(String url) => webLinkImpl(url);

  /// Opens a web page in the default browser; `false` when it was not opened.
  static Future<bool> openWebLink(String url) async {
    final link = webLink(url);
    return link != null &&
        await _invokeHostOrLinux('openWebLink', 'open_web_link', {'url': link});
  }

  /// Android: opens the system installer on the verified update APK core staged; `false`
  /// when it did not open.
  static Future<bool> installUpdate(String apkPath) async =>
      kTargetIsAndroid && await _invokeBool('installUpdate', {'path': apkPath});

  /// Opens `filePath` in its default app (safe local files only); `false` when it was not
  /// opened.
  static Future<bool> openFile(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    return safePath != null &&
        await _invokeHostOrLinux('openFile', 'open_file', {'path': safePath});
  }

  @visibleForTesting
  static Future<bool> Function(String action, Map<String, Object?> args)?
  get debugLinuxHostCallOverride => BistreHostBridge.debugLinuxHostCallOverride;

  @visibleForTesting
  static set debugLinuxHostCallOverride(
    Future<bool> Function(String action, Map<String, Object?> args)? value,
  ) => BistreHostBridge.debugLinuxHostCallOverride = value;

  static Future<bool> _invokeHostOrLinux(
    String method,
    String action,
    Map<String, Object?> args,
  ) async {
    if (_isWinOrAndroid) return _invokeBool(method, args);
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

  /// Whether this platform can put a picture on the clipboard.
  static bool get canCopyPictures => _isSupportedHost;

  @visibleForTesting
  static void Function(ui.ImmutableBuffer buffer)?
  get debugOnCopyPictureBuffer => BistreHostBridge.debugOnCopyPictureBuffer;

  @visibleForTesting
  static set debugOnCopyPictureBuffer(
    void Function(ui.ImmutableBuffer buffer)? value,
  ) => BistreHostBridge.debugOnCopyPictureBuffer = value;

  /// Puts the picture at [filePath] on the clipboard; `false` when it was not copied. Android
  /// shares the file itself; a desktop gets its pixels (and on Windows a PNG as well), decoded
  /// here at most [kMaxCopiedPictureSidePx] on a side. A file that does not decode throws.
  static Future<bool> copyPicture(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    if (safePath == null || !canCopyPictures) return false;
    return copyPictureImpl(
      _channel,
      safePath,
      maxFileBytes: kMaxCopiedPictureFileBytes,
      maxSidePx: kMaxCopiedPictureSidePx,
      onBuffer: debugOnCopyPictureBuffer,
    );
  }

  static Future<DesktopWindowBounds?> readWindowBounds() async => _isDesktop
      ? DesktopWindowBounds.tryParseMap(
          await _invoke<Object?>('getWindowBounds', null),
        )
      : null;

  static Future<void> restoreWindowBounds(DesktopWindowBounds bounds) async {
    if (_isDesktop) await _invokeBool('setWindowBounds', bounds.toHostMap());
  }

  /// Deletes the temporary Linux chime directory and cached cue files off the UI isolate.
  static Future<void> cleanupChimeTempFiles() async {
    final dir = _chimeTempDir;
    _chimeTempDir = null;
    _chimeTempFiles.clear();
    if (dir == null) return;
    await _runChimeIo('chime_cleanup', () => _deleteChimeDirSync(dir.path));
  }

  static Future<void> _runChimeIo(String tag, void Function() work) async {
    try {
      await Isolate.run(work);
    } on FileSystemException catch (e) {
      _logNonFatal(tag, e);
    }
  }

  static void _deleteChimeDirSync(String dirPath) {
    final dir = Directory(dirPath);
    if (dir.existsSync() && !FileSystemEntity.isLinkSync(dirPath))
      dir.deleteSync(recursive: true);
  }

  static void _sweepStaleChimeDirsSync(String tempPath) {
    var scanned = 0, swept = 0;
    for (final entity in Directory(tempPath).listSync(followLinks: false)) {
      if (++scanned > _kMaxTempDirScan || swept >= _kMaxStaleChimeSweep) break;
      if (entity is! Directory || FileSystemEntity.isLinkSync(entity.path)) {
        continue;
      }
      final name = entity.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .lastOrNull;
      if (name == null || !name.startsWith(_kChimeTempPrefix)) continue;
      swept++;
      _deleteChimeDirSync(entity.path);
    }
  }

  /// Plays Bistre's editorial notification cue immediately (Settings Preview and background
  /// alerts). When [respectSystemQuiet] is true, suppresses playback during OS Quiet Hours /
  /// Do Not Disturb. Never falls back to harsh OS system beeps.
  static Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) async {
    if (respectSystemQuiet && await isSystemQuiet()) return false;
    final wav = CalmChime.wavBytes(cue);
    if (_isWinOrAndroid) return playWavBytes(wav);
    if (!kTargetIsLinux) return false;
    try {
      if (await playLinuxWavBytesImpl(wav, waitForCompletion: true)) {
        return true;
      }
    } on Object catch (e) {
      _logNonFatal('linux_play_wav_bytes', e);
    }
    // Fallback to in-process GStreamer playbin if no CLI audio player is installed.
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
            () => _sweepStaleChimeDirsSync(sysTemp.path),
          );
          dir = await sysTemp.createTemp(_kChimeTempPrefix);
          _chimeTempDir = dir;
        }
        chimeFile = File('${dir.path}/bistre_cue_${cue.name}.wav');
        await chimeFile.writeAsBytes(wav, flush: true);
        _chimeTempFiles[cue] = chimeFile;
      }
      return await _invokeBool('playMediaFile', {
        'path': chimeFile.path,
        'title': 'Bistre',
        'video': false,
      });
    } on Object catch (e) {
      _logNonFatal('linux_chime_fallback', e);
      return false;
    }
  }

  /// Plays WAV audio bytes natively (Windows WASAPI, Android `MediaPlayer`, Linux audio CLI).
  static Future<bool> playWavBytes(
    List<int> wavBytes, {
    bool waitForCompletion = false,
  }) => playWavBytesImpl(
    _channel,
    wavBytes,
    waitForCompletion: waitForCompletion,
  );

  /// Stops any playing sound or video, and OS speech synthesis.
  static Future<void> stopAudioPlayback() => stopAudioPlaybackImpl(_channel);

  /// Registers a listener for 16 kHz 16-bit mono PCM mic chunks (base64) during Live Voice.
  static VoidCallback attachMicPcmListener(
    void Function(String pcmBase64) callback,
  ) => BistreHostBridge.attachMicPcmListener(callback);

  /// Removes [callback] from mic PCM listeners, or clears all when [callback] is omitted.
  static void detachMicPcmListener([void Function(String)? callback]) =>
      BistreHostBridge.detachMicPcmListener(callback);

  /// Live Voice and dictation fallback need the host's microphone stream (Windows, Linux, Android).
  static bool get canCaptureMic => _isSupportedHost;

  /// Whether the host platform implements OS speech-to-text dictation (Android `SpeechRecognizer`).
  /// Desktop (Windows and Linux) routes dictation through shared mic capture + STT transcription.
  static bool get canDictate => kTargetIsAndroid;

  /// Whether the host can dictate via native OS dictation or shared mic capture + STT fallback.
  static bool get canDictateOrCaptureMic => canDictate || canCaptureMic;

  static Future<bool> startMicCapture() async =>
      canCaptureMic && await _invokeBool('startMicCapture');

  static Future<void> stopMicCapture() async =>
      canCaptureMic ? await _invokeBool('stopMicCapture') : null;

  /// Native OS speech-to-text dictation (Windows SAPI, Android `SpeechRecognizer`).
  static Future<String?> dictateVoiceOnce() => canDictate
      ? _invoke<String?>('dictateVoiceOnce', null)
      : Future<String?>.value();

  /// Ends a dictation early so it completes with what was heard so far.
  static Future<void> stopVoiceDictation() async =>
      canDictate ? await _invokeBool('stopVoiceDictation') : null;

  /// Reads [text] with the system voice (Windows SAPI, Android TextToSpeech, Linux `spd-say` /
  /// `espeak-ng` / `espeak`); returns whether a system voice accepted the utterance.
  static Future<bool> speakTextAloud(String text, {String? locale}) =>
      speakTextAloudImpl(_channel, text, locale: locale);

  /// Cleans up temporary chime files and asks the Linux desktop host to close the window.
  static Future<void> quitWindow() async {
    if (!kTargetIsLinux) return;
    await cleanupChimeTempFiles();
    await _invokeBool('quitWindow');
  }

  /// Requests native host heap compaction and working-set / Impeller memory trim
  /// during the post-settle idle pass (Linux `malloc_trim(0)`, Windows `_heapmin` +
  /// `HeapCompact` + `EmptyWorkingSet`, Android Dart/Impeller low-memory trim).
  static Future<bool> trimHostMemory() => BistreHostBridge.trimHostMemory();

  /// Executes one approved `computer_use` (desktop) or `phone_use` (Android) host action
  /// through the native platform bridge and returns `{ok, outputText, imageBase64?}`.
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action, {
    String Function(L10nKey key)? translateKey,
  }) => runComputerUseActionImpl(_channel, action, translateKey: translateKey);
}
