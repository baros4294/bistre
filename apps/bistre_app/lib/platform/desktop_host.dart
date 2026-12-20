import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
  static VoidCallback? _onSystemThemeChanged;
  static void Function(DesktopWindowBounds bounds)? _onWindowBoundsChanged;
  static void Function(String pcmBase64)? _onMicPcmChunk;
  static void Function(List<String> paths)? _onFilesDropped;
  static VoidCallback? _onQuickEntry;
  static VoidCallback? _onMediaPlaybackFailed;
  static VoidCallback? _onHostPaste;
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
    final ok = await _invoke<bool?>(
      'setQuickEntryHotkey',
      args: <String, Object?>{'combo': combo},
      fallback: null,
    );
    // Only the host's `false` means another app holds the combo; the notice says so.
    quickEntryRefused.value = combo.isNotEmpty && ok == false;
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
  /// Android `ACTION_OPEN_DOCUMENT_TREE`, Linux `zenity`/`kdialog`).
  static Future<String?> pickLocalFolder({required String title}) async {
    if (Platform.isWindows || Platform.isAndroid) {
      final chosen = await _invoke<String?>(
        'pickLocalFolder',
        args: <String, Object?>{'title': title},
        fallback: null,
      );
      return chosen != null && chosen.trim().isNotEmpty ? chosen.trim() : null;
    }
    if (Platform.isLinux) {
      // Core runs zenity/kdialog contained, like every other child process.
      try {
        final raw = await core.linuxHostCall(
          action: 'pick_folder',
          argsJson: jsonEncode(<String, Object?>{'title': title}),
        );
        return jsonDecode(raw) as String?;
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
      if (playSound) {
        unawaited(playNotificationSound());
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

  /// Registers or unregisters run-on-startup (`HKCU\...\Run` on Windows, an XDG
  /// `~/.config/autostart/bistre.desktop` entry on Linux).
  static Future<bool> setAutoStart(bool enabled) async {
    if (Platform.isLinux) {
      final xdg = (Platform.environment['XDG_CONFIG_HOME'] ?? '').trim();
      final config = xdg.isNotEmpty
          ? xdg
          : '${Platform.environment['HOME'] ?? ''}/.config';
      final entry = File('$config/autostart/bistre.desktop');
      try {
        if (!enabled) {
          if (entry.existsSync()) entry.deleteSync();
          return true;
        }
        entry.parent.createSync(recursive: true);
        entry.writeAsStringSync(
          linuxAutostartEntry(resolveLinuxAutostartExecutable()),
        );
        return true;
      } on FileSystemException {
        return false;
      }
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
    cleanupChimeTempFiles();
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

  /// `true` only for an existing local directory that is neither a Windows UNC network path
  /// (probing one sends SMB credentials) nor named like an executable or shortcut.
  static bool isSafeLocalFolder(String rawPath) =>
      _resolveSafeLocalEntity(rawPath, isDir: true) != null;

  /// Opens `dirPath` in the native OS file explorer (safe local folders only).
  static Future<void> openFolder(String dirPath) async {
    final safePath = _resolveSafeLocalEntity(dirPath, isDir: true);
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
    return _invokeHostOrLinux('openWebLink', 'open_web_link', <String, Object?>{
      'url': link,
    });
  }

  /// Android: opens the system installer on the verified update APK core staged; `false`
  /// when it did not open.
  static Future<bool> installUpdate(String apkPath) async {
    if (!Platform.isAndroid) return false;
    return _invoke<bool>(
      'installUpdate',
      args: <String, Object?>{'path': apkPath},
      fallback: false,
    );
  }

  /// Opens `filePath` in its default app (safe local files only); `false` when it was not
  /// opened.
  static Future<bool> openFile(String filePath) async {
    final safePath = _resolveSafeLocalEntity(filePath, isDir: false);
    if (safePath == null) return false;
    return _invokeHostOrLinux('openFile', 'open_file', <String, Object?>{
      'path': safePath,
    });
  }

  static Future<bool> _invokeHostOrLinux(
    String method,
    String action,
    Map<String, Object?> args,
  ) async {
    if (Platform.isWindows || Platform.isAndroid) {
      return _invoke<bool>(method, args: args, fallback: false);
    }
    if (Platform.isLinux) {
      try {
        await core.linuxHostCall(action: action, argsJson: jsonEncode(args));
        return true;
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_$action: $e');
      }
    }
    return false;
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
    if (!isSafeLocalFile(filePath) || !canCopyPictures) return false;
    if (Platform.isAndroid) {
      return _invoke<bool>(
        'copyPicture',
        args: <String, Object?>{'path': filePath},
        fallback: false,
      );
    }
    final file = File(filePath);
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
        final int targetW;
        final int targetH;
        if (side <= kMaxCopiedPictureSidePx || side <= 0) {
          targetW = w;
          targetH = h;
        } else {
          final scale = kMaxCopiedPictureSidePx / side;
          targetW = (w * scale).round().clamp(1, kMaxCopiedPictureSidePx);
          targetH = (h * scale).round().clamp(1, kMaxCopiedPictureSidePx);
        }
        final codec = await descriptor.instantiateCodec(
          targetWidth: targetW,
          targetHeight: targetH,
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

  /// Deletes the temporary Linux chime file and its `bistre_chime_*` parent directory.
  static void cleanupChimeTempFiles() {
    final file = _chimeTempFile;
    _chimeTempFile = null;
    if (file == null) return;
    _deleteChimeDirQuietly(file.parent);
  }

  static void _deleteChimeDirQuietly(Directory dir) {
    try {
      if (dir.existsSync() && !FileSystemEntity.isLinkSync(dir.path)) {
        dir.deleteSync(recursive: true);
      }
    } on FileSystemException catch (e) {
      debugPrint(
        '[bistre] non-fatal chime_cleanup: ${CrashRecorder.redactSecrets('$e')}',
      );
    }
  }

  static void _sweepStaleChimeDirs() {
    try {
      var scanned = 0;
      var swept = 0;
      for (final entity in Directory.systemTemp.listSync(followLinks: false)) {
        if (++scanned > _kMaxTempDirScan || swept >= _kMaxStaleChimeSweep) {
          break;
        }
        if (entity is! Directory || FileSystemEntity.isLinkSync(entity.path)) {
          continue;
        }
        final name = entity.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .lastOrNull;
        if (name == null || !name.startsWith(_kChimeTempPrefix)) continue;
        swept++;
        _deleteChimeDirQuietly(entity);
      }
    } on FileSystemException catch (e) {
      debugPrint(
        '[bistre] non-fatal chime_sweep: ${CrashRecorder.redactSecrets('$e')}',
      );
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
        if (chimeFile != null && !chimeFile.existsSync()) {
          cleanupChimeTempFiles();
          chimeFile = null;
        }
        if (chimeFile == null) {
          _sweepStaleChimeDirs();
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
        debugPrint(
          '[bistre] non-fatal linux_chime_fallback: ${CrashRecorder.redactSecrets('$e')}',
        );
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
  static void attachMicPcmListener(void Function(String pcmBase64) callback) {
    _onMicPcmChunk = callback;
    _ensureChannelHandler();
  }

  static void detachMicPcmListener() {
    _onMicPcmChunk = null;
  }

  /// Live Voice needs the host's microphone stream (Windows and Linux desktop runners).
  static bool get canCaptureMic => Platform.isWindows || Platform.isLinux;

  /// Whether the host platform implements OS speech-to-text dictation.
  static bool get canDictate => Platform.isWindows || Platform.isAndroid;

  static Future<bool> startMicCapture() async =>
      await invokeVoiceChannel<bool>(
        _channel,
        'startMicCapture',
        supported: canCaptureMic,
      ) ??
      false;

  static Future<void> stopMicCapture() async {
    await invokeVoiceChannel<bool>(
      _channel,
      'stopMicCapture',
      supported: canCaptureMic,
    );
  }

  /// Native OS speech-to-text dictation (Windows SAPI, Android `SpeechRecognizer`).
  static Future<String?> dictateVoiceOnce() => invokeVoiceChannel<String>(
    _channel,
    'dictateVoiceOnce',
    supported: canDictate,
  );

  /// Ends a dictation early so it completes with what was heard so far.
  static Future<void> stopVoiceDictation() async {
    await invokeVoiceChannel<bool>(
      _channel,
      'stopVoiceDictation',
      supported: canDictate,
    );
  }

  /// Reads [text] with the system voice (Windows SAPI, Android TextToSpeech, Linux `spd-say` /
  /// `espeak-ng` / `espeak`); returns whether a system voice accepted the utterance.
  static Future<bool> speakTextAloud(String text) =>
      speakTextAloudImpl(_channel, text);

  static const MethodChannel _phoneUseChannel = MethodChannel(
    'bistre/phone_use',
  );

  /// Executes one approved `computer_use` (desktop) or `phone_use` (Android) host action
  /// through the native platform bridge and returns `{ok, outputText, imageBase64?}`.
  static Future<Map<String, Object?>> runComputerUseAction(
    Map<String, Object?> action,
  ) => runComputerUseActionImpl(_channel, _phoneUseChannel, action);
}
