import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../bridge/api/harness.dart' as harness;
import '../bridge/api/media.dart' as core;
import 'calm_chime.dart';
import 'crash_recorder.dart';
import 'desktop_window_bounds.dart';

export 'desktop_window_bounds.dart';

part 'desktop_host_helpers.dart';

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
  static VoidCallback? _onSystemThemeChanged;
  static void Function(DesktopWindowBounds bounds)? _onWindowBoundsChanged;
  static void Function(String pcmBase64)? _onMicPcmChunk;
  static void Function(List<String> paths)? _onFilesDropped;
  static VoidCallback? _onQuickEntry;
  static VoidCallback? _onMediaPlaybackFailed;
  static VoidCallback? _onHostPaste;
  static bool _channelHandlerAttached = false;
  static File? _chimeTempFile;

  /// True while the saved quick entry shortcut is on but Windows refused it (another app
  /// holds it); Settings > Shortcuts says so.
  static final ValueNotifier<bool> quickEntryRefused = ValueNotifier<bool>(
    false,
  );

  static void _ensureChannelHandler() {
    // Windows sends theme, bounds, mic, paste, and drops; Android and Linux send drops.
    if (_channelHandlerAttached ||
        !(Platform.isWindows || Platform.isAndroid || Platform.isLinux)) {
      return;
    }
    _channelHandlerAttached = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSystemThemeChanged') {
        _onSystemThemeChanged?.call();
      } else if (call.method == 'onHostPaste') {
        _onHostPaste?.call();
      } else if (call.method == 'onMediaPlaybackFailed') {
        _onMediaPlaybackFailed?.call();
      } else if (call.method == 'onQuickEntry') {
        _onQuickEntry?.call();
      } else if (call.method == 'onFilesDropped') {
        final raw = call.arguments;
        if (raw is List) {
          _onFilesDropped?.call(<String>[
            for (final p in raw)
              if (p is String && p.isNotEmpty) p,
          ]);
        }
      } else if (call.method == 'onMicPcmChunk') {
        final b64 = call.arguments;
        if (b64 is String && b64.isNotEmpty) {
          _onMicPcmChunk?.call(b64);
        }
      } else if (call.method == 'onWindowBoundsChanged') {
        final raw = call.arguments;
        if (raw is Map<Object?, Object?>) {
          final x = (raw['x'] as num?)?.toInt();
          final y = (raw['y'] as num?)?.toInt();
          final w = (raw['width'] as num?)?.toInt();
          final h = (raw['height'] as num?)?.toInt();
          final max = raw['maximized'] as bool? ?? false;
          if (x != null &&
              y != null &&
              w != null &&
              h != null &&
              w >= 720 &&
              h >= 520) {
            _onWindowBoundsChanged?.call(
              DesktopWindowBounds(
                x: x,
                y: y,
                width: w,
                height: h,
                maximized: max,
              ),
            );
          }
        }
      }
    });
  }

  /// A file [playMediaFile] started could not be decoded.
  static void attachMediaPlaybackFailedListener(VoidCallback callback) {
    _onMediaPlaybackFailed = callback;
    _ensureChannelHandler();
  }

  /// Removes [callback] if it is the registered playback-failure listener.
  static void detachMediaPlaybackFailedListener(VoidCallback callback) {
    if (_onMediaPlaybackFailed == callback) _onMediaPlaybackFailed = null;
  }

  /// Synthetic host paste (such as Windows Win+V Clipboard History click-to-paste).
  static void attachHostPasteListener(VoidCallback callback) {
    _onHostPaste = callback;
    _ensureChannelHandler();
  }

  /// Removes [callback] if it is the registered host-paste listener.
  static void detachHostPasteListener(VoidCallback callback) {
    if (_onHostPaste == callback) _onHostPaste = null;
  }

  static Future<T> _invoke<T>(
    String method, {
    Object? args,
    required T fallback,
  }) async {
    try {
      final result = await _channel.invokeMethod<T>(method, args);
      return result ?? fallback;
    } on PlatformException catch (e) {
      debugPrint(
        '[bistre] non-fatal $method: ${CrashRecorder.redactSecrets('$e')}',
      );
      return fallback;
    } on MissingPluginException catch (e) {
      debugPrint(
        '[bistre] non-fatal $method: ${CrashRecorder.redactSecrets('$e')}',
      );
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
  static void attachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) {
    _onFilesDropped = callback;
    _ensureChannelHandler();
  }

  /// Removes [callback] if it is the registered drop listener.
  static void detachFilesDroppedListener(
    void Function(List<String> paths) callback,
  ) {
    if (_onFilesDropped == callback) _onFilesDropped = null;
  }

  /// The quick entry shortcut was pressed in any app (Windows); the host has already
  /// brought the window to the front.
  static void attachQuickEntryListener(VoidCallback callback) {
    _onQuickEntry = callback;
    _ensureChannelHandler();
  }

  /// Removes [callback] if it is the registered quick entry listener.
  static void detachQuickEntryListener(VoidCallback callback) {
    if (_onQuickEntry == callback) _onQuickEntry = null;
  }

  /// Registers [combo] (the saved `Ctrl+Alt+B` form) as the system-wide quick entry
  /// shortcut, replacing the previous one; `''` turns it off. Windows only; elsewhere
  /// nothing is registered.
  static Future<void> setQuickEntryHotkey(String combo) async {
    if (!Platform.isWindows) return;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'setQuickEntryHotkey',
        <String, Object?>{'combo': combo},
      );
      // Only the host's `false` means another app holds the combo; the notice says so.
      quickEntryRefused.value = combo.isNotEmpty && ok == false;
    } on PlatformException catch (e) {
      quickEntryRefused.value = false;
      debugPrint('[bistre] non-fatal quick_entry_hotkey: $e');
    } on MissingPluginException catch (e) {
      quickEntryRefused.value = false;
      debugPrint('[bistre] non-fatal quick_entry_hotkey: $e');
    }
  }

  /// The files or the picture (PNG bytes, at most [kMaxPastedImageBytes]) copied to the
  /// clipboard: Windows and Android through the host, Linux through core (`wl-paste` or
  /// `xclip`); none elsewhere.
  static Future<({List<String> files, Uint8List? png})>
  clipboardAttachments() async {
    if (Platform.isLinux) {
      final got = await core.linuxClipboardAttachments();
      final png = got.png;
      return (
        files: got.files,
        png: png != null && png.length <= kMaxPastedImageBytes ? png : null,
      );
    }
    if (!Platform.isWindows && !Platform.isAndroid) {
      return (files: const <String>[], png: null);
    }
    final raw = await _channel.invokeMethod<Object?>('clipboardAttachments');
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
        png = base64Decode(b64);
      }
    }
    return (files: files, png: png);
  }

  static void attachSystemThemeListener(VoidCallback callback) {
    _onSystemThemeChanged = callback;
    _ensureChannelHandler();
  }

  /// Removes [callback] if it is the registered system-theme listener.
  static void detachSystemThemeListener(VoidCallback callback) {
    if (_onSystemThemeChanged == callback) _onSystemThemeChanged = null;
  }

  static void attachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) {
    _onWindowBoundsChanged = callback;
    _ensureChannelHandler();
  }

  static void detachWindowBoundsListener(
    void Function(DesktopWindowBounds bounds) callback,
  ) {
    if (_onWindowBoundsChanged == callback) _onWindowBoundsChanged = null;
  }

  /// Syncs Windows 11 native title bar colors cleanly to Bistre's active theme.
  static Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  }) async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    try {
      await _channel.invokeMethod<bool>('setWindowTheme', <String, Object?>{
        'isDark': isDark,
        'captionRgb': captionColor.toARGB32() & 0x00FFFFFF,
        'textRgb': textColor.toARGB32() & 0x00FFFFFF,
        'borderRgb': borderColor.toARGB32() & 0x00FFFFFF,
      });
    } on PlatformException {
      // Safe fallback in headless tests or older Windows hosts.
    } on MissingPluginException {
      // Safe fallback in widget tests.
    }
  }

  /// Sets the native window caption (`<chat title> - Bistre`, live run progress included).
  static Future<void> setWindowTitle(String title) async {
    if ((!Platform.isWindows && !Platform.isLinux) || title.trim().isEmpty) {
      return;
    }
    try {
      await _channel.invokeMethod<bool>('setWindowTitle', <String, Object?>{
        'title': title,
      });
    } on PlatformException {
      // Headless tests or hosts without the runner channel.
    } on MissingPluginException {
      // Widget tests.
    }
  }

  /// Total physical memory in bytes on Windows (`0` when unknown).
  static Future<int> totalMemoryBytes() async {
    if (!Platform.isWindows) return 0;
    try {
      return await _channel.invokeMethod<int>('getTotalMemoryBytes') ?? 0;
    } on PlatformException {
      return 0;
    } on MissingPluginException {
      return 0;
    }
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
    try {
      return await _channel.invokeMethod<String>(
        'pickLocalFile',
        <String, Object?>{
          'title': title,
          'filterLabel': filterLabel,
          'filterSpec': filterSpec,
        },
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Opens a native OS folder picker (Windows `IFileOpenDialog` `FOS_PICKFOLDERS`,
  /// Android `ACTION_OPEN_DOCUMENT_TREE`, Linux `zenity`/`kdialog`).
  static Future<String?> pickLocalFolder({required String title}) async {
    if (Platform.isWindows || Platform.isAndroid) {
      try {
        final chosen = await _channel.invokeMethod<String>(
          'pickLocalFolder',
          <String, Object?>{'title': title},
        );
        if (chosen == null || chosen.trim().isEmpty) return null;
        return chosen.trim();
      } on PlatformException {
        return null;
      } on MissingPluginException {
        return null;
      }
    }
    if (Platform.isLinux) {
      // Core runs zenity/kdialog contained, like every other child process.
      try {
        return await core.linuxPickFolder(title: title);
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_pick_folder: $e');
        return null;
      }
    }
    return null;
  }

  /// Whether the native desktop window is currently the OS foreground window.
  static Future<bool> isWindowFocused() async {
    // Elsewhere the embedder reports focus through the app lifecycle (inactive = unfocused).
    if (!Platform.isWindows && !Platform.isLinux) {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    }
    try {
      return await _channel.invokeMethod<bool>('isWindowFocused') ?? true;
    } on PlatformException {
      return true;
    } on MissingPluginException {
      return true;
    }
  }

  /// Sends a native OS desktop notification (Windows tray balloon / Linux `notify-send`).
  /// OS notification sounds stay suppressed so Bistre plays its own custom calm chime.
  static Future<void> showNotification({
    required String title,
    required String body,
    bool playSound = false,
  }) async {
    if (Platform.isWindows) {
      try {
        await _channel.invokeMethod<bool>('showNotification', <String, Object?>{
          'title': title,
          'body': body,
        });
      } on PlatformException {
        return;
      } on MissingPluginException {
        return;
      }
      if (playSound) {
        unawaited(playNotificationSound());
      }
      return;
    }
    if (Platform.isLinux) {
      // Core runs notify-send contained with suppress-sound:true; Bistre plays its own calm chime.
      try {
        await core.linuxNotify(title: title, body: body, playSound: false);
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_notify: $e');
      }
      if (playSound) {
        unawaited(playNotificationSound());
      }
    }
  }

  /// Registers or unregisters run-on-startup (`HKCU\...\Run` on Windows, an XDG
  /// `~/.config/autostart/bistre.desktop` entry on Linux).
  static Future<bool> setAutoStart(bool enabled) async {
    if (Platform.isLinux) {
      final config =
          Platform.environment['XDG_CONFIG_HOME'] ??
          '${Platform.environment['HOME'] ?? ''}/.config';
      final entry = File('$config/autostart/bistre.desktop');
      try {
        if (!enabled) {
          if (entry.existsSync()) entry.deleteSync();
          return true;
        }
        entry.parent.createSync(recursive: true);
        entry.writeAsStringSync(
          linuxAutostartEntry(Platform.resolvedExecutable),
        );
        return true;
      } on FileSystemException {
        return false;
      }
    }
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setAutoStart',
            <String, Object?>{'enabled': enabled},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// The XDG autostart entry that starts [executable] at sign-in.
  static String linuxAutostartEntry(String executable) =>
      _linuxAutostartEntryImpl(executable);

  /// The tray menu's labels (Open, Quit) in the app's language.
  static Future<void> setTrayLabels({
    required String open,
    required String quit,
  }) async {
    if (Platform.isLinux) {
      try {
        await harness.setKvMeta(
          key: 'settings.tray_labels',
          value: jsonEncode(<String, String>{'open': open, 'quit': quit}),
        );
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_tray_labels: $e');
      }
      return;
    }
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<bool>('setTrayLabels', <String, Object?>{
        'open': open,
        'quit': quit,
      });
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  /// Brings the desktop window to the foreground (Linux GTK honors Wayland [activationToken]).
  static Future<void> presentWindow({String? activationToken}) async {
    if (!Platform.isLinux) return;
    try {
      await _channel.invokeMethod<bool>('presentWindow', <String, Object?>{
        if (activationToken != null && activationToken.isNotEmpty)
          'activationToken': activationToken,
      });
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal present_window: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal present_window: $e');
    }
  }

  /// Requests a clean exit of the Linux GTK application window (triggered by tray Quit).
  static Future<void> quitWindow() async {
    if (!Platform.isLinux) return;
    try {
      await _channel.invokeMethod<bool>('quitWindow');
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal quit_window: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal quit_window: $e');
    }
  }

  /// Enables or disables the native system tray icon.
  static Future<void> setTrayEnabled(bool enabled) async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<bool>('setTrayEnabled', <String, Object?>{
        'enabled': enabled,
      });
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  /// Opens a native OS save-file dialog (for SQLite backups or Markdown/JSON chat export).
  static Future<String?> saveLocalFile({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
  }) async {
    if (!canSaveFiles) return null;
    try {
      return await _channel.invokeMethod<String>(
        'saveLocalFile',
        <String, Object?>{
          'title': title,
          'defaultName': defaultName,
          'filterLabel': filterLabel,
          'filterSpec': filterSpec,
        },
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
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
    final stripped = unix.replaceFirst(RegExp(r'[\.\s]+$'), '');
    final name =
        stripped.split('/').where((p) => p.isNotEmpty).lastOrNull ?? '';
    if (name.isEmpty) return true;
    final dot = name.lastIndexOf('.');
    if (dot > 0 &&
        blockedOpenExtensions.contains(name.substring(dot + 1).toLowerCase())) {
      return true;
    }
    return false;
  }

  static String? _resolveSafeLocalFolder(String rawPath) {
    final path = rawPath.trim();
    if (path.isEmpty || _isUncOrBlocked(path)) return null;
    if (!FileSystemEntity.isDirectorySync(path)) return null;
    try {
      final resolved = Directory(path).resolveSymbolicLinksSync();
      if (_isUncOrBlocked(resolved) ||
          !FileSystemEntity.isDirectorySync(resolved)) {
        return null;
      }
      return resolved;
    } on FileSystemException {
      return null;
    }
  }

  /// `true` only for an existing local directory that is neither a Windows UNC network path
  /// (probing one sends SMB credentials) nor named like an executable or shortcut.
  static bool isSafeLocalFolder(String rawPath) =>
      _resolveSafeLocalFolder(rawPath) != null;

  /// Opens `dirPath` in the native OS file explorer (safe local folders only).
  static Future<void> openFolder(String dirPath) async {
    final safePath = _resolveSafeLocalFolder(dirPath);
    if (safePath == null) return;
    if (Platform.isWindows) {
      try {
        await _channel.invokeMethod<bool>('openFolder', <String, Object?>{
          'path': safePath,
        });
        return;
      } on PlatformException {
        return;
      } on MissingPluginException {
        return;
      }
    }
    if (Platform.isLinux) {
      try {
        await core.linuxOpenFolder(path: safePath);
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_open_folder: $e');
      }
    }
  }

  static String? _resolveSafeLocalFile(String rawPath) {
    final path = rawPath.trim();
    if (path.isEmpty || _isUncOrBlocked(path)) return null;
    if (!FileSystemEntity.isFileSync(path)) return null;
    try {
      final resolved = File(path).resolveSymbolicLinksSync();
      if (_isUncOrBlocked(resolved) || !FileSystemEntity.isFileSync(resolved)) {
        return null;
      }
      return resolved;
    } on FileSystemException {
      return null;
    }
  }

  /// `true` for an existing local file that is neither a Windows UNC network path nor named
  /// like an executable, script, or shortcut (after stripping trailing dots/spaces and
  /// resolving symlinks).
  static bool isSafeLocalFile(String rawPath) =>
      _resolveSafeLocalFile(rawPath) != null;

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
    if (link == null) return false;
    try {
      if (Platform.isWindows || Platform.isAndroid) {
        return await _channel.invokeMethod<bool>(
              'openWebLink',
              <String, Object?>{'url': link},
            ) ??
            false;
      }
      if (Platform.isLinux) {
        await core.linuxOpenWebLink(url: link);
        return true;
      }
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal open_web_link: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal open_web_link: $e');
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal linux_open_web_link: $e');
    }
    return false;
  }

  /// Android: opens the system installer on the verified update APK core staged; `false`
  /// when it did not open.
  static Future<bool> installUpdate(String apkPath) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'installUpdate',
            <String, Object?>{'path': apkPath},
          ) ??
          false;
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal install_update: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal install_update: $e');
    }
    return false;
  }

  /// Opens `filePath` in its default app (safe local files only); `false` when it was not
  /// opened.
  static Future<bool> openFile(String filePath) async {
    final safePath = _resolveSafeLocalFile(filePath);
    if (safePath == null) return false;
    try {
      if (Platform.isWindows || Platform.isAndroid) {
        return await _channel.invokeMethod<bool>('openFile', <String, Object?>{
              'path': safePath,
            }) ??
            false;
      }
      if (Platform.isLinux) {
        await core.linuxOpenFile(path: safePath);
        return true;
      }
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal open_file: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal open_file: $e');
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal linux_open_file: $e');
    }
    return false;
  }

  /// Whether this platform can put a picture on the clipboard.
  static bool get canCopyPictures =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  /// Puts the picture at [filePath] on the clipboard; `false` when it was not copied. Android
  /// shares the file itself; a desktop gets its pixels (and on Windows a PNG as well), decoded
  /// here at most [kMaxCopiedPictureSidePx] on a side. A file that does not decode throws.
  static Future<bool> copyPicture(String filePath) async {
    if (!isSafeLocalFile(filePath) || !canCopyPictures) return false;
    if (Platform.isAndroid) {
      return _invokeCopyPicture(<String, Object?>{'path': filePath});
    }
    final file = File(filePath);
    if (await file.length() > kMaxCopiedPictureFileBytes) return false;
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await file.readAsBytes(),
    );
    final codec = await ui.instantiateImageCodecWithSize(
      buffer,
      getTargetSize: (w, h) {
        final side = w > h ? w : h;
        if (side <= kMaxCopiedPictureSidePx) {
          return ui.TargetImageSize(width: w, height: h);
        }
        final scale = kMaxCopiedPictureSidePx / side;
        return ui.TargetImageSize(
          width: (w * scale).round().clamp(1, kMaxCopiedPictureSidePx),
          height: (h * scale).round().clamp(1, kMaxCopiedPictureSidePx),
        );
      },
    );
    final ui.Image image;
    try {
      image = (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
    try {
      final rgba = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      final png = Platform.isWindows
          ? await image.toByteData(format: ui.ImageByteFormat.png)
          : null;
      if (rgba == null) return false;
      return await _invokeCopyPicture(<String, Object?>{
        'rgba': rgba.buffer.asUint8List(),
        'width': image.width,
        'height': image.height,
        if (png != null) 'png': png.buffer.asUint8List(),
      });
    } finally {
      image.dispose();
    }
  }

  static Future<bool> _invokeCopyPicture(Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<bool>('copyPicture', args) ?? false;
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal copy_picture: $e');
    } on MissingPluginException catch (e) {
      debugPrint('[bistre] non-fatal copy_picture: $e');
    }
    return false;
  }

  static Future<DesktopWindowBounds?> readWindowBounds() async {
    if (!Platform.isWindows && !Platform.isLinux) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'getWindowBounds',
      );
      if (raw == null) return null;
      final x = (raw['x'] as num?)?.toInt();
      final y = (raw['y'] as num?)?.toInt();
      final w = (raw['width'] as num?)?.toInt();
      final h = (raw['height'] as num?)?.toInt();
      final max = raw['maximized'] as bool? ?? false;
      if (x == null || y == null || w == null || h == null) return null;
      return DesktopWindowBounds(
        x: x,
        y: y,
        width: w,
        height: h,
        maximized: max,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> restoreWindowBounds(DesktopWindowBounds bounds) async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    try {
      await _channel.invokeMethod<bool>('setWindowBounds', <String, Object?>{
        'x': bounds.x,
        'y': bounds.y,
        'width': bounds.width,
        'height': bounds.height,
        'maximized': bounds.maximized,
      });
    } on PlatformException {
      // Non-fatal.
    } on MissingPluginException {
      // Non-fatal.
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
        final played = await core.linuxPlayWavBytes(wavBytes: wav);
        if (played) return;
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_play_wav_bytes: $e');
      }
      // Fallback to in-process GStreamer playbin if no CLI audio player is installed.
      try {
        var chimeFile = _chimeTempFile;
        if (chimeFile == null) {
          final chimeDir = await Directory.systemTemp.createTemp(
            'bistre_chime_',
          );
          chimeFile = File('${chimeDir.path}/bistre_calm_chime.wav');
          await chimeFile.writeAsBytes(wav, flush: true);
          _chimeTempFile = chimeFile;
        }
        await _channel.invokeMethod<bool>('playMediaFile', <String, Object?>{
          'path': chimeFile.path,
          'title': 'Bistre',
          'video': false,
        });
      } on Object catch (e) {
        debugPrint(
          '[bistre] non-fatal linux_chime_fallback: ${CrashRecorder.redactSecrets('$e')}',
        );
      }
    }
  }

  /// Plays WAV audio bytes natively (Win32 `PlaySoundW` / Android `MediaPlayer`).
  static Future<void> playWavBytes(
    List<int> wavBytes, {
    bool waitForCompletion = false,
  }) async {
    if (wavBytes.isEmpty || !(Platform.isWindows || Platform.isAndroid)) return;
    try {
      await _channel.invokeMethod<bool>('playWavBytes', <String, Object?>{
        'bytes': Uint8List.fromList(wavBytes),
        'waitForCompletion': waitForCompletion,
      });
    } on PlatformException catch (e) {
      debugPrint('[bistre] playWavBytes failed: ${e.code}');
    } on MissingPluginException {
      // Headless test runner without platform channel.
    }
  }

  /// Stops any playing sound or video, and OS speech synthesis.
  static Future<void> stopAudioPlayback() async {
    if (Platform.isLinux) {
      try {
        await core.linuxStopSpeaking();
      } catch (e) {
        debugPrint('[bistre] linuxStopSpeaking failed: $e');
      }
    }
    if (Platform.isWindows || Platform.isAndroid || Platform.isLinux) {
      try {
        await _channel.invokeMethod<bool>('stopAudioPlayback');
      } on PlatformException catch (e) {
        debugPrint('[bistre] stopAudioPlayback failed: ${e.code}');
      } on MissingPluginException {
        // Headless test runner without platform channel.
      }
    }
  }

  /// Registers a listener for 16 kHz 16-bit mono PCM mic chunks (base64) during Live Voice.
  static void attachMicPcmListener(void Function(String pcmBase64) callback) {
    _onMicPcmChunk = callback;
    _ensureChannelHandler();
  }

  static void detachMicPcmListener() {
    _onMicPcmChunk = null;
  }

  /// Live Voice needs the host's microphone stream, which only the Windows runner has.
  static bool get canCaptureMic => Platform.isWindows;

  /// Whether the host platform implements OS speech-to-text dictation.
  static bool get canDictate => Platform.isWindows || Platform.isAndroid;

  static Future<bool> startMicCapture() async {
    if (!canCaptureMic) return false;
    try {
      return await _channel.invokeMethod<bool>('startMicCapture') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<void> stopMicCapture() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<bool>('stopMicCapture');
    } on PlatformException {
      // Non-fatal.
    } on MissingPluginException {
      // Non-fatal.
    }
  }

  /// Native OS speech-to-text dictation (Windows SAPI, Android `SpeechRecognizer`).
  static Future<String?> dictateVoiceOnce() async {
    if (!canDictate) return null;
    try {
      return await _channel.invokeMethod<String>('dictateVoiceOnce');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Ends a dictation early so it completes with what was heard so far.
  static Future<void> stopVoiceDictation() async {
    if (!canDictate) return;
    try {
      await _channel.invokeMethod<bool>('stopVoiceDictation');
    } on PlatformException {
      // Non-fatal.
    } on MissingPluginException {
      // Non-fatal.
    }
  }

  /// Reads [text] with the system voice (Windows SAPI, Android TextToSpeech, Linux `spd-say` /
  /// `espeak-ng` / `espeak`); returns whether a system voice accepted the utterance.
  static Future<bool> speakTextAloud(String text) =>
      _speakTextAloudImpl(_channel, text);

  static const MethodChannel _phoneUseChannel = MethodChannel(
    'bistre/phone_use',
  );

  /// Executes one approved `computer_use` (desktop) or `phone_use` (Android) host action
  /// through the native platform bridge and returns `{ok, outputText, imageBase64?}`.
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action,
  ) => _runComputerUseActionImpl(_channel, _phoneUseChannel, action);
}
