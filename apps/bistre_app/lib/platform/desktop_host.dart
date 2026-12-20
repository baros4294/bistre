import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' as core;
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'desktop_host_helpers.dart';
import 'desktop_window_bounds.dart';

export 'desktop_window_bounds.dart';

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
/// Largest pasted picture taken from the clipboard (bytes of PNG).
const int kMaxPastedImageBytes = 32 * 1024 * 1024;

/// Largest picture file Copy picture reads, in bytes.
const int kMaxCopiedPictureFileBytes = 64 * 1024 * 1024;

/// Longest side of a copied picture, in pixels; a larger one is scaled down to it (the
/// runners refuse more than its square).
const int kMaxCopiedPictureSidePx = 4096;

class BistreDesktopHost {
  BistreDesktopHost._();

  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');
  static final Set<VoidCallback> _systemThemeListeners = <VoidCallback>{};
  static final Set<void Function(DesktopWindowBounds bounds)>
  _windowBoundsListeners = <void Function(DesktopWindowBounds bounds)>{};
  static final Set<void Function(String pcmBase64)> _micPcmListeners =
      <void Function(String pcmBase64)>{};
  static final Set<void Function(List<String> paths)> _filesDroppedListeners =
      <void Function(List<String> paths)>{};
  static final Set<VoidCallback> _quickEntryListeners = <VoidCallback>{};
  static final Set<VoidCallback> _mediaPlaybackFailedListeners =
      <VoidCallback>{};
  static final Set<VoidCallback> _hostPasteListeners = <VoidCallback>{};
  static bool _channelHandlerAttached = false;
  static File? _chimeTempFile;
  static const String _kChimeTempPrefix = 'bistre_chime_';
  static const int _kMaxStaleChimeSweep = 32;
  static const int _kMaxTempDirScan = 512;

  /// True while the saved quick entry shortcut is on but Windows refused it (another app
  /// holds it); Settings > Shortcuts says so.
  static final ValueNotifier<bool> quickEntryRefused = ValueNotifier<bool>(
    false,
  );

  static void _logNonFatal(String tag, Object error) => debugPrint(
    '[bistre] non-fatal $tag: ${CrashRecorder.redactSecrets('$error')}',
  );

  static VoidCallback _addListener<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    _ensureChannelHandler();
    return () => listeners.remove(callback);
  }

  static void _notifyVoid(Set<VoidCallback> listeners) {
    for (final listener in List<VoidCallback>.of(listeners)) {
      listener();
    }
  }

  static void _notify<T>(Set<void Function(T)> listeners, T value) {
    for (final listener in List<void Function(T)>.of(listeners)) {
      listener(value);
    }
  }

  static DesktopWindowBounds? _parseWindowBounds(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final x = (raw['x'] as num?)?.toInt();
    final y = (raw['y'] as num?)?.toInt();
    final w = (raw['width'] as num?)?.toInt();
    final h = (raw['height'] as num?)?.toInt();
    if (x == null || y == null || w == null || h == null) return null;
    if (w < 720 || h < 520) return null;
    return DesktopWindowBounds(
      x: x,
      y: y,
      width: w,
      height: h,
      maximized: raw['maximized'] as bool? ?? false,
    );
  }

  static Future<void> _handleHostCall(MethodCall call) async {
    switch (call.method) {
      case 'onSystemThemeChanged':
        _notifyVoid(_systemThemeListeners);
      case 'onHostPaste':
        _notifyVoid(_hostPasteListeners);
      case 'onMediaPlaybackFailed':
        _notifyVoid(_mediaPlaybackFailedListeners);
      case 'onQuickEntry':
        _notifyVoid(_quickEntryListeners);
      case 'onFilesDropped':
        final raw = call.arguments;
        if (raw is List) {
          _notify(_filesDroppedListeners, <String>[
            for (final p in raw)
              if (p is String && p.isNotEmpty) p,
          ]);
        }
      case 'onMicPcmChunk':
        final b64 = call.arguments;
        if (b64 is String && b64.isNotEmpty) _notify(_micPcmListeners, b64);
      case 'onWindowBoundsChanged':
        final bounds = _parseWindowBounds(call.arguments);
        if (bounds != null) _notify(_windowBoundsListeners, bounds);
    }
  }

  static void _ensureChannelHandler() {
    // Windows sends theme, bounds, mic, paste, and drops; Android and Linux send drops.
    if (_channelHandlerAttached ||
        !(Platform.isWindows || Platform.isAndroid || Platform.isLinux)) {
      return;
    }
    _channelHandlerAttached = true;
    _channel.setMethodCallHandler(_handleHostCall);
  }

  /// A file [playMediaFile] started could not be decoded. Returns an unsubscribe callback.
  static VoidCallback attachMediaPlaybackFailedListener(
    VoidCallback callback,
  ) => _addListener(_mediaPlaybackFailedListeners, callback);

  /// Removes [callback] from playback-failure listeners.
  static void detachMediaPlaybackFailedListener(VoidCallback callback) =>
      _mediaPlaybackFailedListeners.remove(callback);

  /// Synthetic host paste (such as Windows Win+V Clipboard History click-to-paste).
  static VoidCallback attachHostPasteListener(VoidCallback callback) =>
      _addListener(_hostPasteListeners, callback);

  /// Removes [callback] from host-paste listeners.
  static void detachHostPasteListener(VoidCallback callback) =>
      _hostPasteListeners.remove(callback);

  static Future<T> _invoke<T>(
    String method, {
    Object? args,
    required T fallback,
  }) async {
    try {
      return await _channel.invokeMethod<T>(method, args) ?? fallback;
    } on PlatformException catch (e) {
      _logNonFatal(method, e);
      return fallback;
    } on MissingPluginException {
      return fallback;
    }
  }

  /// Plays a local sound or video file in Bistre's player: Media Foundation on Windows,
  /// GStreamer on Linux (when installed), `MediaPlayer` and a video screen on Android.
  /// `false` when the player cannot start it.
  static Future<bool> playMediaFile({
    required String path,
    required String title,
    required bool video,
  }) async {
    if (!(Platform.isWindows || Platform.isAndroid || Platform.isLinux)) {
      return false;
    }
    return _invoke<bool>(
      'playMediaFile',
      args: <String, Object?>{'path': path, 'title': title, 'video': video},
      fallback: false,
    );
  }

  /// Files dragged onto the window (Windows, Linux) or the app (Android); the host keeps at
  /// most 16 per drop (Android copies each into the app's cache first).
  static VoidCallback attachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) => _addListener(_filesDroppedListeners, callback);

  /// Removes [callback] from drop listeners.
  static void detachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) => _filesDroppedListeners.remove(callback);

  /// The quick entry shortcut was pressed in any app (Windows); the host has already
  /// brought the window to the front.
  static VoidCallback attachQuickEntryListener(VoidCallback callback) =>
      _addListener(_quickEntryListeners, callback);

  /// Removes [callback] from quick entry listeners.
  static void detachQuickEntryListener(VoidCallback callback) =>
      _quickEntryListeners.remove(callback);

  /// Registers [combo] (the saved `Ctrl+Alt+B` form) as the system-wide quick entry
  /// shortcut, replacing the previous one; `''` turns it off. Windows only; elsewhere
  /// nothing is registered.
  static Future<void> setQuickEntryHotkey(String combo) async {
    if (!Platform.isWindows) return;
    final ok = await _invoke<bool?>(
      'setQuickEntryHotkey',
      args: <String, Object?>{'combo': combo},
      fallback: null,
    );
    // Only the host's `false` means another app holds the combo; the notice says so.
    quickEntryRefused.value = combo.isNotEmpty && ok == false;
  }

  /// The files or the picture (PNG/JPEG/WebP bytes, at most [kMaxPastedImageBytes]) copied to the
  /// clipboard: Windows and Android through the host, Linux through core (`wl-paste` or
  /// `xclip`); empty on error or unsupported hosts.
  static Future<({List<String> files, Uint8List? png})>
  clipboardAttachments() async {
    if (Platform.isLinux) {
      try {
        final got = await core.linuxClipboardAttachments();
        final png = got.png;
        return (
          files: got.files,
          png: png != null && png.length <= kMaxPastedImageBytes ? png : null,
        );
      } on Object catch (e) {
        _logNonFatal('linux_clipboard', e);
        return (files: const <String>[], png: null);
      }
    }
    if (!Platform.isWindows && !Platform.isAndroid) {
      return (files: const <String>[], png: null);
    }
    final raw = await _invoke<Object?>('clipboardAttachments', fallback: null);
    final files = <String>[];
    Uint8List? png;
    if (raw is Map<Object?, Object?>) {
      final listed = raw['files'];
      if (listed is List) {
        for (final p in listed) {
          if (p is String && p.isNotEmpty) files.add(p);
        }
      }
      final b64 = raw['png'];
      // Base64 holds 3 bytes in every 4 characters.
      if (b64 is String &&
          b64.isNotEmpty &&
          b64.length ~/ 4 * 3 <= kMaxPastedImageBytes) {
        try {
          png = base64Decode(b64);
        } on FormatException catch (e) {
          _logNonFatal('clipboard_base64', e.message);
        }
      }
    }
    return (files: files, png: png);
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
    if (!Platform.isWindows && !Platform.isLinux) return;
    await _invoke<bool>(
      'setWindowTheme',
      args: <String, Object?>{
        'isDark': isDark,
        'captionRgb': captionColor.toARGB32() & 0x00FFFFFF,
        'textRgb': textColor.toARGB32() & 0x00FFFFFF,
        'borderRgb': borderColor.toARGB32() & 0x00FFFFFF,
      },
      fallback: false,
    );
  }

  /// Sets the native window caption (`<chat title> - Bistre`, live run progress included).
  static Future<void> setWindowTitle(String title) async {
    if ((!Platform.isWindows && !Platform.isLinux) || title.trim().isEmpty) {
      return;
    }
    await _invoke<bool>(
      'setWindowTitle',
      args: <String, Object?>{'title': title},
      fallback: false,
    );
  }

  /// Total physical memory in bytes on Windows (`0` when unknown).
  static Future<int> totalMemoryBytes() async {
    if (!Platform.isWindows) return 0;
    return _invoke<int>('getTotalMemoryBytes', fallback: 0);
  }

  /// Whether this platform has the native open and save file dialogs (Windows
  /// `IFileDialog`, Linux GTK, Android SAF); elsewhere [pickLocalFile] and [saveLocalFile] return null.
  static bool get canSaveFiles =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  /// Opens a native OS file picker for local fonts (`.ttf`/`.otf`) or custom icons.
  static Future<String?> pickLocalFile({
    required String title,
    required String filterLabel,
    required String filterSpec,
  }) async {
    if (!canSaveFiles) return null;
    return _invoke<String?>(
      'pickLocalFile',
      args: <String, Object?>{
        'title': title,
        'filterLabel': filterLabel,
        'filterSpec': filterSpec,
      },
      fallback: null,
    );
  }

  /// Opens a native OS folder picker (Windows `IFileOpenDialog` `FOS_PICKFOLDERS`,
  /// Android `ACTION_OPEN_DOCUMENT_TREE`, Linux parent-attached `GtkFileChooserNative`).
  static Future<String?> pickLocalFolder({required String title}) async {
    if (!canSaveFiles) return null;
    final chosen = await _invoke<String?>(
      'pickLocalFolder',
      args: <String, Object?>{'title': title},
      fallback: null,
    );
    return chosen != null && chosen.trim().isNotEmpty ? chosen.trim() : null;
  }

  /// Whether the native desktop window is currently the OS foreground window.
  static Future<bool> isWindowFocused() async {
    // Elsewhere the embedder reports focus through the app lifecycle (inactive = unfocused).
    if (!Platform.isWindows && !Platform.isLinux) {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    }
    return _invoke<bool>('isWindowFocused', fallback: true);
  }

  /// Sends a native OS desktop notification (Windows tray balloon / Linux `notify-send`).
  /// OS notification sounds stay suppressed so Bistre plays its own custom calm chime.
  static Future<void> showNotification({
    required String title,
    required String body,
    bool playSound = false,
  }) async {
    if (Platform.isWindows) {
      final shown = await _invoke<bool>(
        'showNotification',
        args: <String, Object?>{'title': title, 'body': body},
        fallback: false,
      );
      if (shown && playSound) unawaited(playNotificationSound());
      return;
    }
    if (Platform.isLinux) {
      // Core runs notify-send contained with suppress-sound:true; Bistre plays its own calm chime.
      try {
        await core.linuxHostCall(
          action: 'notify',
          argsJson: jsonEncode(<String, Object?>{
            'title': title,
            'body': body,
            'play_sound': false,
          }),
        );
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_notify: $e');
      }
      if (playSound) unawaited(playNotificationSound());
    }
  }

  /// Resolves the Linux autostart executable path, preferring a validated absolute
  /// `APPIMAGE` path over `Platform.resolvedExecutable` so AppImage installs never
  /// record ephemeral `/tmp/.mount_*` paths.
  static String resolveLinuxAutostartExecutable({
    Map<String, String>? environment,
    String? resolvedExecutable,
  }) {
    final env = environment ?? Platform.environment;
    final appImage = (env['APPIMAGE'] ?? '').trim();
    if (appImage.isNotEmpty &&
        appImage.startsWith('/') &&
        !appImage.startsWith('/tmp/.mount_') &&
        !RegExp(r'[\r\n\x00]').hasMatch(appImage)) {
      return appImage;
    }
    return resolvedExecutable ?? Platform.resolvedExecutable;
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
    if (Platform.isLinux) {
      final xdg = (Platform.environment['XDG_CONFIG_HOME'] ?? '').trim();
      final config = xdg.isNotEmpty
          ? xdg
          : '${Platform.environment['HOME'] ?? ''}/.config';
      final content = enabled
          ? linuxAutostartEntry(resolveLinuxAutostartExecutable())
          : null;
      return Isolate.run(() => _writeLinuxAutostartSync(config, content));
    }
    if (!Platform.isWindows) return false;
    return _invoke<bool>(
      'setAutoStart',
      args: <String, Object?>{'enabled': enabled},
      fallback: false,
    );
  }

  /// The XDG autostart entry that starts [executable] at sign-in.
  static String linuxAutostartEntry(String executable) =>
      linuxAutostartEntryImpl(executable);

  /// The tray menu's labels (Open, Quit) in the app's language.
  static Future<void> setTrayLabels({
    required String open,
    required String quit,
  }) async {
    if (Platform.isLinux) {
      try {
        await core.rpcCall(
          method: 'set_kv_meta',
          paramsJson: jsonEncode(<Object?>[
            'settings.tray_labels',
            jsonEncode(<String, String>{'open': open, 'quit': quit}),
          ]),
        );
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_tray_labels: $e');
      }
      return;
    }
    if (!Platform.isWindows) return;
    await _invoke<bool>(
      'setTrayLabels',
      args: <String, Object?>{'open': open, 'quit': quit},
      fallback: false,
    );
  }

  /// Brings the desktop window to the foreground (Linux GTK honors Wayland [activationToken]).
  static Future<void> presentWindow({String? activationToken}) async {
    if (!Platform.isLinux) return;
    await _invoke<bool>(
      'presentWindow',
      args: <String, Object?>{
        if (activationToken != null && activationToken.isNotEmpty)
          'activationToken': activationToken,
      },
      fallback: false,
    );
  }

  /// Requests a clean exit of the Linux GTK application window (triggered by tray Quit).
  static Future<void> quitWindow() async {
    if (!Platform.isLinux) return;
    await cleanupChimeTempFiles();
    await _invoke<bool>('quitWindow', fallback: false);
  }

  /// Enables or disables the native system tray icon.
  static Future<void> setTrayEnabled(bool enabled) async {
    if (!Platform.isWindows) return;
    await _invoke<bool>(
      'setTrayEnabled',
      args: <String, Object?>{'enabled': enabled},
      fallback: false,
    );
  }

  /// Opens a native OS save-file dialog (for SQLite backups or Markdown/JSON chat export).
  static Future<String?> saveLocalFile({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
  }) async {
    if (!canSaveFiles) return null;
    return _invoke<String?>(
      'saveLocalFile',
      args: <String, Object?>{
        'title': title,
        'defaultName': defaultName,
        'filterLabel': filterLabel,
        'filterSpec': filterSpec,
      },
      fallback: null,
    );
  }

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
    if (safePath == null) return;
    if (Platform.isWindows) {
      await _invoke<bool>(
        'openFolder',
        args: <String, Object?>{'path': safePath},
        fallback: false,
      );
      return;
    }
    if (Platform.isLinux) {
      await _invokeHostOrLinux('openFolder', 'open_folder', <String, Object?>{
        'path': safePath,
      });
    }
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
  static bool get canOpenFiles =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  /// The normalized link when [url] is `http(s)` with a host and no login, the only links
  /// Bistre hands to a browser; `null` otherwise.
  static String? webLink(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri.toString();
  }

  /// Opens a web page in the default browser; `false` when it was not opened.
  static Future<bool> openWebLink(String url) async {
    final link = webLink(url);
    return link != null &&
        await _invokeHostOrLinux('openWebLink', 'open_web_link', {'url': link});
  }

  /// Android: opens the system installer on the verified update APK core staged; `false`
  /// when it did not open.
  static Future<bool> installUpdate(String apkPath) async =>
      Platform.isAndroid &&
      await _invoke<bool>(
        'installUpdate',
        args: {'path': apkPath},
        fallback: false,
      );

  /// Opens `filePath` in its default app (safe local files only); `false` when it was not
  /// opened.
  static Future<bool> openFile(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    return safePath != null &&
        await _invokeHostOrLinux('openFile', 'open_file', {'path': safePath});
  }

  @visibleForTesting
  static Future<bool> Function(String action, Map<String, Object?> args)?
  debugLinuxHostCallOverride;

  static Future<bool> _invokeHostOrLinux(
    String method,
    String action,
    Map<String, Object?> args,
  ) async {
    if (Platform.isWindows || Platform.isAndroid) {
      return _invoke<bool>(method, args: args, fallback: false);
    }
    if (!Platform.isLinux) return false;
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
  static bool get canCopyPictures =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  @visibleForTesting
  static void Function(ui.ImmutableBuffer buffer)? debugOnCopyPictureBuffer;

  /// Puts the picture at [filePath] on the clipboard; `false` when it was not copied. Android
  /// shares the file itself; a desktop gets its pixels (and on Windows a PNG as well), decoded
  /// here at most [kMaxCopiedPictureSidePx] on a side. A file that does not decode throws.
  static Future<bool> copyPicture(String filePath) async {
    final safePath = await _resolveSafeLocalEntityAsync(filePath, isDir: false);
    if (safePath == null || !canCopyPictures) return false;
    if (Platform.isAndroid) {
      return _invoke<bool>(
        'copyPicture',
        args: <String, Object?>{'path': safePath},
        fallback: false,
      );
    }
    final file = File(safePath);
    if (await file.length() > kMaxCopiedPictureFileBytes) return false;
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await file.readAsBytes(),
    );
    debugOnCopyPictureBuffer?.call(buffer);
    final ui.Image image;
    try {
      final ui.ImageDescriptor descriptor;
      try {
        descriptor = await ui.ImageDescriptor.encoded(buffer);
      } on Exception {
        return false;
      }
      try {
        final w = descriptor.width;
        final h = descriptor.height;
        final side = w > h ? w : h;
        final scale = side > kMaxCopiedPictureSidePx
            ? kMaxCopiedPictureSidePx / side
            : 1.0;
        final codec = await descriptor.instantiateCodec(
          targetWidth: side <= 0
              ? w
              : (w * scale).round().clamp(1, kMaxCopiedPictureSidePx),
          targetHeight: side <= 0
              ? h
              : (h * scale).round().clamp(1, kMaxCopiedPictureSidePx),
        );
        try {
          image = (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
    try {
      final rgba = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      final png = Platform.isWindows
          ? await image.toByteData(format: ui.ImageByteFormat.png)
          : null;
      if (rgba == null) return false;
      return await _invoke<bool>(
        'copyPicture',
        args: <String, Object?>{
          'rgba': rgba.buffer.asUint8List(),
          'width': image.width,
          'height': image.height,
          if (png != null) 'png': png.buffer.asUint8List(),
        },
        fallback: false,
      );
    } finally {
      image.dispose();
    }
  }

  static Future<DesktopWindowBounds?> readWindowBounds() async {
    if (!Platform.isWindows && !Platform.isLinux) return null;
    final raw = await _invoke<Object?>('getWindowBounds', fallback: null);
    return _parseWindowBounds(raw);
  }

  static Future<void> restoreWindowBounds(DesktopWindowBounds bounds) async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    await _invoke<bool>(
      'setWindowBounds',
      args: <String, Object?>{
        'x': bounds.x,
        'y': bounds.y,
        'width': bounds.width,
        'height': bounds.height,
        'maximized': bounds.maximized,
      },
      fallback: false,
    );
  }

  /// Deletes the temporary Linux chime file and its `bistre_chime_*` parent directory off
  /// the UI isolate.
  static Future<void> cleanupChimeTempFiles() async {
    final file = _chimeTempFile;
    _chimeTempFile = null;
    if (file == null) return;
    final dirPath = file.parent.path;
    await _runChimeIo('chime_cleanup', () => _deleteChimeDirSync(dirPath));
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
    if (dir.existsSync() && !FileSystemEntity.isLinkSync(dirPath)) {
      dir.deleteSync(recursive: true);
    }
  }

  static void _sweepStaleChimeDirsSync(String tempPath) {
    var scanned = 0;
    var swept = 0;
    for (final entity in Directory(tempPath).listSync(followLinks: false)) {
      if (++scanned > _kMaxTempDirScan || swept >= _kMaxStaleChimeSweep) break;
      if (entity is! Directory || FileSystemEntity.isLinkSync(entity.path)) {
        continue;
      }
      final segs = entity.uri.pathSegments.where((s) => s.isNotEmpty);
      final name = segs.lastOrNull;
      if (name == null || !name.startsWith(_kChimeTempPrefix)) continue;
      swept++;
      _deleteChimeDirSync(entity.path);
    }
  }

  /// Plays Bistre's custom calm notification chime immediately (Settings → Preview sound
  /// and completion alerts). Never falls back to the harsh OS system alert beep.
  static Future<void> playNotificationSound() async {
    final wav = CalmChime.wavBytes();
    if (Platform.isWindows || Platform.isAndroid) {
      await playWavBytes(wav);
      return;
    }
    if (Platform.isLinux) {
      try {
        if (await core.linuxPlayWavBytes(wavBytes: wav)) return;
      } on Object catch (e) {
        _logNonFatal('linux_play_wav_bytes', e);
      }
      // Fallback to in-process GStreamer playbin if no CLI audio player is installed.
      try {
        var chimeFile = _chimeTempFile;
        if (chimeFile != null &&
            (await FileStat.stat(chimeFile.path)).type !=
                FileSystemEntityType.file) {
          await cleanupChimeTempFiles();
          chimeFile = null;
        }
        if (chimeFile == null) {
          final tempPath = Directory.systemTemp.path;
          await _runChimeIo(
            'chime_sweep',
            () => _sweepStaleChimeDirsSync(tempPath),
          );
          final chimeDir = await Directory.systemTemp.createTemp(
            _kChimeTempPrefix,
          );
          chimeFile = File('${chimeDir.path}/bistre_calm_chime.wav');
          await chimeFile.writeAsBytes(wav, flush: true);
          _chimeTempFile = chimeFile;
        }
        await _invoke<bool>(
          'playMediaFile',
          args: <String, Object?>{
            'path': chimeFile.path,
            'title': 'Bistre',
            'video': false,
          },
          fallback: false,
        );
      } on Object catch (e) {
        _logNonFatal('linux_chime_fallback', e);
      }
    }
  }

  /// Plays WAV audio bytes natively (Win32 `waveOut` / Android `MediaPlayer`).
  static Future<void> playWavBytes(
    List<int> wavBytes, {
    bool waitForCompletion = false,
  }) async {
    if (wavBytes.isEmpty || !(Platform.isWindows || Platform.isAndroid)) return;
    await _invoke<bool>(
      'playWavBytes',
      args: <String, Object?>{
        'bytes': Uint8List.fromList(wavBytes),
        'waitForCompletion': waitForCompletion,
      },
      fallback: false,
    );
  }

  /// Stops any playing sound or video, and OS speech synthesis.
  static Future<void> stopAudioPlayback() => stopAudioPlaybackImpl(_channel);

  /// Registers a listener for 16 kHz 16-bit mono PCM mic chunks (base64) during Live Voice.
  static VoidCallback attachMicPcmListener(
    void Function(String pcmBase64) callback,
  ) => _addListener(_micPcmListeners, callback);

  /// Removes [callback] from mic PCM listeners, or clears all when [callback] is omitted.
  static void detachMicPcmListener([
    void Function(String pcmBase64)? callback,
  ]) {
    if (callback == null) {
      _micPcmListeners.clear();
    } else {
      _micPcmListeners.remove(callback);
    }
  }

  /// Live Voice needs the host's microphone stream (Windows and Linux desktop runners).
  static bool get canCaptureMic => Platform.isWindows || Platform.isLinux;

  /// Whether the host platform implements OS speech-to-text dictation.
  static bool get canDictate => Platform.isWindows || Platform.isAndroid;

  static Future<bool> startMicCapture() async =>
      canCaptureMic && await _invoke<bool>('startMicCapture', fallback: false);

  static Future<void> stopMicCapture() async {
    if (canCaptureMic) await _invoke<bool>('stopMicCapture', fallback: false);
  }

  /// Native OS speech-to-text dictation (Windows SAPI, Android `SpeechRecognizer`).
  static Future<String?> dictateVoiceOnce() => canDictate
      ? _invoke<String?>('dictateVoiceOnce', fallback: null)
      : Future<String?>.value();

  /// Ends a dictation early so it completes with what was heard so far.
  static Future<void> stopVoiceDictation() async {
    if (canDictate) await _invoke<bool>('stopVoiceDictation', fallback: false);
  }

  /// Reads [text] with the system voice (Windows SAPI, Android TextToSpeech, Linux `spd-say` /
  /// `espeak-ng` / `espeak`); returns whether a system voice accepted the utterance.
  static Future<bool> speakTextAloud(String text, {String? locale}) =>
      speakTextAloudImpl(_channel, text, locale: locale);

  static const MethodChannel _phoneUseChannel = MethodChannel(
    'bistre/phone_use',
  );

  /// Executes one approved `computer_use` (desktop) or `phone_use` (Android) host action
  /// through the native platform bridge and returns `{ok, outputText, imageBase64?}`.
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action,
  ) => runComputerUseActionImpl(_channel, _phoneUseChannel, action);
}
