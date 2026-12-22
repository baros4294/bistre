import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'desktop_host.dart';

/// Native desktop host bridge for the dedicated floating Quick Ask mini-window
/// and Linux global hotkey status polling (`bistre/desktop_host`).
class BistreQuickAskHost {
  BistreQuickAskHost._();

  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');
  static const String hotkeyStatusKvKey = 'runtime.quick_entry_hotkey_status';

  /// True while the saved quick entry shortcut is enabled on Linux but the active
  /// desktop session blocks global shortcut registration.
  static final ValueNotifier<bool> quickEntryUnsupported = ValueNotifier<bool>(
    false,
  );

  /// Combined listenable for conflict (`refused`) and unsupported-session notices.
  static Listenable quickEntryNoticeListenable(Listenable refused) =>
      Listenable.merge(<Listenable>[refused, quickEntryUnsupported]);

  static L10nKey? quickEntryNoticeKey(String combo, bool refused) =>
      combo.isEmpty
      ? null
      : (refused
            ? L10nKey.shortcutsQuickEntryRefused
            : (quickEntryUnsupported.value
                  ? L10nKey.shortcutsQuickEntryUnsupported
                  : null));

  static final Set<VoidCallback> _quickAskShownListeners = <VoidCallback>{};
  static final Set<void Function(QuickAskWindowBounds bounds)>
  _quickAskBoundsListeners = <void Function(QuickAskWindowBounds bounds)>{};
  static final Set<void Function(String threadId)>
  _openThreadFromQuickAskListeners = <void Function(String threadId)>{};

  @visibleForTesting
  static Future<bool> Function(String method, Map<String, Object?>? args)?
  debugInvokeOverride;

  static Future<T> _invoke<T>(
    String method, {
    Map<String, Object?>? args,
    required T fallback,
  }) async {
    if (debugInvokeOverride case final hook?) {
      final ok = await hook(method, args);
      return ok is T ? ok as T : fallback;
    }
    try {
      return await _channel.invokeMethod<T>(method, args) ?? fallback;
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal quick_ask.$method: $e');
      return fallback;
    } on MissingPluginException {
      return fallback;
    }
  }

  static void _notify<T>(Set<T> listeners, void Function(T) invoke) {
    for (final cb in List<T>.of(listeners)) {
      invoke(cb);
    }
  }

  /// Dispatches Quick Ask host callbacks received on `bistre/desktop_host`.
  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case 'onQuickAskShown':
        _notify(_quickAskShownListeners, (cb) => cb());
        return true;
      case 'onQuickAskBoundsChanged':
        if (QuickAskWindowBounds.tryParseMap(call.arguments) case final b?) {
          _notify(_quickAskBoundsListeners, (cb) => cb(b));
        }
        return true;
      case 'onOpenThreadFromQuickAsk':
        final raw = call.arguments;
        final id = raw is Map<Object?, Object?>
            ? (raw['threadId'] as String? ?? '')
            : '';
        _notify(_openThreadFromQuickAskListeners, (cb) => cb(id));
        return true;
      default:
        return false;
    }
  }

  static VoidCallback _attach<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    return () => listeners.remove(callback);
  }

  static VoidCallback attachQuickAskShownListener(VoidCallback cb) =>
      _attach(_quickAskShownListeners, cb);

  static VoidCallback attachQuickAskBoundsListener(
    void Function(QuickAskWindowBounds bounds) cb,
  ) => _attach(_quickAskBoundsListeners, cb);

  static VoidCallback attachOpenThreadFromQuickAskListener(
    void Function(String threadId) cb,
  ) => _attach(_openThreadFromQuickAskListeners, cb);

  static bool get _canInvoke =>
      debugInvokeOverride != null || Platform.isWindows || Platform.isLinux;

  static Future<bool> _invokeBool(
    String method, [
    Map<String, Object?>? args,
  ]) => !_canInvoke
      ? Future<bool>.value(false)
      : _invoke<bool>(method, args: args, fallback: false);

  static Future<bool> showQuickAskWindow({String? activationToken}) =>
      _invokeBool('showQuickAskWindow', <String, Object?>{
        if (activationToken != null && activationToken.isNotEmpty)
          'activationToken': activationToken,
      });

  static Future<bool> hideQuickAskWindow() => _invokeBool('hideQuickAskWindow');

  static Future<bool> setQuickAskPinned(bool pinned) =>
      _invokeBool('setQuickAskPinned', <String, Object?>{'pinned': pinned});

  static Future<bool> openInMainWindow({String? threadId}) => _invokeBool(
    'openInMainWindow',
    <String, Object?>{'threadId': threadId ?? ''},
  );

  /// Captures a full-screen PNG screenshot on desktop hosts, briefly hiding the
  /// Quick Ask popup so it is excluded from the capture.
  static Future<Uint8List?> captureQuickAskScreenshot() async =>
      !Platform.isWindows && !Platform.isLinux
      ? null
      : decodeScreenshotPayload(
          await _invoke<Object?>('captureQuickAskScreenshot', fallback: null),
        );

  /// Decodes raw PNG bytes or a base64 PNG string returned by the desktop host,
  /// enforcing [kMaxPastedImageBytes].
  @visibleForTesting
  static Uint8List? decodeScreenshotPayload(Object? raw) {
    if (raw is Uint8List) return _validateScreenshotBytes(raw);
    if (raw is String &&
        raw.isNotEmpty &&
        raw.length ~/ 4 * 3 <= kMaxPastedImageBytes) {
      try {
        return _validateScreenshotBytes(base64Decode(raw));
      } on FormatException catch (e) {
        debugPrint('[bistre] non-fatal quick_ask.screenshot_b64: ${e.message}');
      }
    }
    return null;
  }

  static Uint8List? _validateScreenshotBytes(Uint8List? png) =>
      png != null && png.isNotEmpty && png.length <= kMaxPastedImageBytes
      ? png
      : null;

  static Future<QuickAskWindowBounds?> readQuickAskBounds() async =>
      !Platform.isWindows && !Platform.isLinux
      ? null
      : QuickAskWindowBounds.tryParseMap(
          await _invoke<Object?>('getQuickAskBounds', fallback: null),
        );

  static Future<void> restoreQuickAskBounds(QuickAskWindowBounds bounds) =>
      !Platform.isWindows && !Platform.isLinux
      ? Future<void>.value()
      : _invokeBool('setQuickAskBounds', bounds.toHostMap());

  /// Reads the live Linux global hotkey status reported by `bistre-daemon` in `kv_meta`.
  /// Returns `null` if the daemon has not reported status yet or the bridge is unavailable.
  static Future<({bool refused, bool unsupported})?> readLinuxHotkeyStatus(
    String combo,
  ) async {
    if (combo.trim().isEmpty) {
      quickEntryUnsupported.value = false;
      return (refused: false, unsupported: false);
    }
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        final raw = await core.rpcCall(
          method: 'get_kv_meta',
          paramsJson: jsonEncode(<Object?>[hotkeyStatusKvKey]),
        );
        final parsed = parseLinuxHotkeyStatusJson(raw, expectedCombo: combo);
        if (parsed != null) {
          quickEntryUnsupported.value = parsed.unsupported;
          return parsed;
        }
      } on Object catch (e) {
        debugPrint('[bistre] non-fatal linux_hotkey_status: $e');
        return null;
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    return null;
  }

  /// Parses `runtime.quick_entry_hotkey_status` JSON into conflict / unsupported flags.
  @visibleForTesting
  static ({bool refused, bool unsupported})? parseLinuxHotkeyStatusJson(
    String raw, {
    required String expectedCombo,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == 'null') return null;
    try {
      var decoded = jsonDecode(trimmed);
      if (decoded is String) decoded = jsonDecode(decoded);
      if (decoded is! Map<String, Object?>) return null;
      final combo = (decoded['combo'] as String? ?? '').trim();
      if (combo != expectedCombo.trim()) return null;
      final status = (decoded['status'] as String? ?? '').trim();
      return (
        refused: status == 'refused',
        unsupported: status == 'unsupported',
      );
    } on FormatException {
      return null;
    }
  }

  /// Syncs the Linux quick entry hotkey conflict/unsupported status into [refused].
  static Future<void> syncLinuxQuickEntryHotkey(
    String combo,
    ValueNotifier<bool> refused,
  ) async {
    final status = await readLinuxHotkeyStatus(combo);
    if (combo.isEmpty) {
      refused.value = false;
    } else if (status != null) {
      refused.value = status.refused;
    }
  }

  /// Persists localized Linux tray menu labels via `kv_meta`.
  static Future<void> setLinuxTrayLabels({
    required String quickAsk,
    required String open,
    required String quit,
  }) async {
    try {
      await core.rpcCall(
        method: 'set_kv_meta',
        paramsJson: jsonEncode(<Object?>[
          'settings.tray_labels',
          jsonEncode(<String, String>{
            'quickAsk': quickAsk,
            'open': open,
            'quit': quit,
          }),
        ]),
      );
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal linux_tray_labels: $e');
    }
  }

  /// Dispatches daemon-requested window actions (`open`, `quick_ask`, `quit`).
  static Future<void> dispatchWindowAction(
    String action, {
    String? activationToken,
  }) async {
    switch (action) {
      case 'open' when Platform.isLinux:
        await _invokeBool('presentWindow', <String, Object?>{
          if (activationToken != null && activationToken.isNotEmpty)
            'activationToken': activationToken,
        });
      case 'quick_ask':
        await showQuickAskWindow(activationToken: activationToken);
      case 'quit' when Platform.isLinux:
        await BistreDesktopHost.cleanupChimeTempFiles();
        await _invokeBool('quitWindow');
    }
  }

  /// Shows a desktop completion notification only when unfocused and [shouldSkip] is false.
  static Future<void> notifyIfUnfocused({
    required String body,
    required bool playSound,
    required bool Function() shouldSkip,
  }) async {
    if (await BistreDesktopHost.isWindowFocused() || shouldSkip()) return;
    await BistreDesktopHost.showNotification(
      title: 'Bistre',
      body: body,
      playSound: playSound,
    );
  }
}
