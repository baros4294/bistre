import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../bridge/api.dart' as core;
import '../l10n/l10n_keys.g.dart';
import 'android_host_contract.dart';
import 'desktop_host.dart';

/// Draft text and local file attachment paths forwarded from Quick Ask to the active main chat.
typedef QuickAskCapturePayload = ({String text, List<String> attachmentPaths});

/// Native desktop host bridge for the dedicated floating Quick Ask mini-window
/// and Linux global hotkey status polling (`bistre/desktop_host`).
class BistreQuickAskHost {
  BistreQuickAskHost._();

  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');
  static const String hotkeyStatusKvKey = 'runtime.quick_entry_hotkey_status';

  /// True while the saved quick entry shortcut is enabled on Linux but the active
  /// desktop session blocks global shortcut registration.
  static final quickEntryUnsupported = ValueNotifier<bool>(false);

  /// Combined listenable for conflict (`refused`) and unsupported-session notices.
  static Listenable quickEntryNoticeListenable(Listenable refused) =>
      Listenable.merge([refused, quickEntryUnsupported]);

  static L10nKey? quickEntryNoticeKey(String combo, bool refused) =>
      combo.isEmpty
      ? null
      : refused
      ? L10nKey.shortcutsQuickEntryRefused
      : quickEntryUnsupported.value
      ? L10nKey.shortcutsQuickEntryUnsupported
      : null;

  static final _quickAskShownListeners = <VoidCallback>{};
  static final _quickAskBoundsListeners =
      <void Function(QuickAskWindowBounds)>{};
  static final _openThreadHandoffListeners = <void Function(HostHandoff)>{};
  static final _captureToMainListeners =
      <void Function(QuickAskCapturePayload)>{};

  @visibleForTesting
  static Future<bool> Function(String method, Map<String, Object?>? args)?
  debugInvokeOverride;

  static bool get _isDesktop => Platform.isWindows || Platform.isLinux;

  static Future<T> _invoke<T>(
    String method, {
    Map<String, Object?>? args,
    required T fallback,
  }) async {
    if (T == bool && debugInvokeOverride != null) {
      return (await debugInvokeOverride!(method, args)) as T;
    }
    if (!_isDesktop) return fallback;
    return invokeHostChannel<T>(
      _channel,
      method,
      fallback,
      args: args,
      onPlatformError: (e) =>
          debugPrint('[bistre] non-fatal quick_ask.$method: $e'),
    );
  }

  static Future<bool> _invokeDesktop(String m, [Map<String, Object?>? a]) =>
      _invoke<bool>(m, args: a, fallback: false);

  static Map<String, Object?> _activationArgs(String? t) => {
    if (t != null && t.isNotEmpty) 'activationToken': t,
  };

  static void _notify<T>(Set<T> listeners, void Function(T) invoke) =>
      List<T>.of(listeners).forEach(invoke);

  static VoidCallback _addListener<T>(Set<T> listeners, T callback) {
    listeners.add(callback);
    return () => listeners.remove(callback);
  }

  /// Dispatches Quick Ask host callbacks received on `bistre/desktop_host`.
  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case 'onQuickAskShown':
        _notify(_quickAskShownListeners, (cb) => cb());
      case 'onQuickAskBoundsChanged':
        if (QuickAskWindowBounds.tryParseMap(call.arguments) case final b?) {
          _notify(_quickAskBoundsListeners, (cb) => cb(b));
        }
      case 'onOpenThreadFromQuickAsk':
        if (_openThreadHandoffListeners.isNotEmpty) {
          final m = call.arguments is Map
              ? call.arguments as Map<Object?, Object?>
              : const <Object?, Object?>{};
          final handoff = HostHandoff.openThread(
            m['threadId'] as String? ?? '',
            id: (m[AndroidHostContract.handoffKeyId] as String? ?? '').trim(),
          );
          _notify(_openThreadHandoffListeners, (cb) => cb(handoff));
        }
      case 'onCaptureFromQuickAsk':
        final raw = call.arguments;
        if (raw is Map) {
          final text = raw['text'] as String? ?? '';
          final rawPaths = raw['attachmentPaths'];
          final paths = rawPaths is List
              ? rawPaths
                    .whereType<String>()
                    .where((p) => p.isNotEmpty)
                    .toList(growable: false)
              : const <String>[];
          if (text.isNotEmpty || paths.isNotEmpty) {
            _notify(
              _captureToMainListeners,
              (cb) => cb((text: text, attachmentPaths: paths)),
            );
          }
        }
      default:
        return false;
    }
    return true;
  }

  static VoidCallback attachQuickAskShownListener(VoidCallback cb) =>
      _addListener(_quickAskShownListeners, cb);

  static VoidCallback attachQuickAskBoundsListener(
    void Function(QuickAskWindowBounds) cb,
  ) => _addListener(_quickAskBoundsListeners, cb);

  static VoidCallback attachOpenThreadHandoffListener(
    void Function(HostHandoff) cb,
  ) => _addListener(_openThreadHandoffListeners, cb);

  static VoidCallback attachCaptureToMainListener(
    void Function(QuickAskCapturePayload) cb,
  ) => _addListener(_captureToMainListeners, cb);

  static Future<bool> showQuickAskWindow({String? activationToken}) =>
      _invokeDesktop('showQuickAskWindow', _activationArgs(activationToken));

  static Future<bool> hideQuickAskWindow() =>
      _invokeDesktop('hideQuickAskWindow');

  static Future<bool> setQuickAskPinned(bool pinned) =>
      _invokeDesktop('setQuickAskPinned', {'pinned': pinned});

  static Future<bool> openInMainWindow({String? threadId}) =>
      _invokeDesktop('openInMainWindow', {'threadId': threadId ?? ''});

  /// Forwards draft text/quote and staged attachment paths to the active main-window
  /// thread without stealing focus or switching the main window's active thread.
  static Future<bool> sendToActiveMainChat({
    String text = '',
    List<String> attachmentPaths = const <String>[],
  }) => _invokeDesktop('sendToActiveMainChat', <String, Object?>{
    'text': text,
    'attachmentPaths': attachmentPaths,
  });

  /// Captures a full-screen PNG screenshot on desktop hosts, briefly hiding the
  /// Quick Ask popup so it is excluded from the capture.
  static Future<Uint8List?> captureQuickAskScreenshot() async =>
      decodeScreenshotPayload(
        await _invoke<Object?>('captureQuickAskScreenshot', fallback: null),
      );

  /// Decodes raw PNG bytes or a base64 PNG string returned by the desktop host,
  /// enforcing [kMaxPastedImageBytes].
  static Uint8List? decodeScreenshotPayload(Object? raw) {
    Uint8List? png;
    if (raw is Uint8List) {
      png = raw;
    } else if (raw is String &&
        raw.isNotEmpty &&
        raw.length ~/ 4 * 3 <= kMaxPastedImageBytes) {
      try {
        png = base64Decode(raw);
      } on FormatException catch (e) {
        debugPrint('[bistre] non-fatal quick_ask.screenshot_b64: ${e.message}');
      }
    }
    return png != null && png.isNotEmpty && png.length <= kMaxPastedImageBytes
        ? png
        : null;
  }

  static Future<void> restoreQuickAskBounds(QuickAskWindowBounds bounds) =>
      _invokeDesktop('setQuickAskBounds', bounds.toHostMap());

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
          paramsJson: jsonEncode([hotkeyStatusKvKey]),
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
      if (decoded is! Map<String, Object?> ||
          (decoded['combo'] as String? ?? '').trim() != expectedCombo.trim()) {
        return null;
      }
      final status = (decoded['status'] as String? ?? '').trim();
      return (
        refused: status == 'refused',
        unsupported: status == 'unsupported',
      );
    } on FormatException {
      return null;
    }
  }

  static Future<void> syncLinuxQuickEntryHotkey(
    String combo,
    ValueNotifier<bool> refused,
  ) async {
    final status = await readLinuxHotkeyStatus(combo);
    if (combo.isEmpty || status != null) {
      refused.value = combo.isNotEmpty && status!.refused;
    }
  }

  static Future<void> setLinuxTrayLabels({
    required String quickAsk,
    required String open,
    required String quit,
  }) async {
    try {
      await core.rpcCall(
        method: 'set_kv_meta',
        paramsJson: jsonEncode([
          'settings.tray_labels',
          jsonEncode({'quickAsk': quickAsk, 'open': open, 'quit': quit}),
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
        await _invokeDesktop('presentWindow', _activationArgs(activationToken));
      case 'quick_ask':
        await showQuickAskWindow(activationToken: activationToken);
      case 'quit' when Platform.isLinux:
        await BistreDesktopHost.cleanupChimeTempFiles();
        await _invokeDesktop('quitWindow');
    }
  }

  static final Set<String> _notifiedFailureRuns = <String>{};

  static void clearFailureAlertForThread(String threadId) =>
      _notifiedFailureRuns.removeWhere((k) => k.startsWith('$threadId:'));

  static bool claimFailureAlert(String threadId, String dedupeKey) {
    if (!_notifiedFailureRuns.add('$threadId:$dedupeKey')) return false;
    if (_notifiedFailureRuns.length > 64) {
      _notifiedFailureRuns.remove(_notifiedFailureRuns.first);
    }
    return true;
  }

  static String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
  }) => switch (kind) {
    'approval' =>
      masked
          ? 'Tool approval needed'
          : '$threadTitle - ${(detail?.isNotEmpty ?? false) ? detail : 'Tool approval needed'}',
    'failure' => masked ? 'Run failed' : '$threadTitle - Run failed',
    _ => masked ? '' : threadTitle,
  };

  /// Shows a desktop notification only when unfocused and [shouldSkip] is false.
  static Future<void> notifyIfUnfocused({
    String title = 'Bistre',
    required String body,
    required bool playSound,
    required bool Function() shouldSkip,
    String urgency = 'normal',
    String? threadId,
  }) async {
    if (!await BistreDesktopHost.isWindowFocused() && !shouldSkip()) {
      await BistreDesktopHost.showNotification(
        title: title,
        body: body,
        playSound: playSound,
        urgency: urgency,
        threadId: threadId,
      );
    }
  }
}
