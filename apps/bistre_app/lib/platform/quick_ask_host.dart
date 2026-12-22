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
  static final ValueNotifier<bool> quickEntryUnsupported = ValueNotifier(false);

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
  static final _openThreadFromQuickAskListeners = <void Function(String)>{};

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

  static void _emit<T>(Set<void Function(T)> listeners, T value) {
    for (final cb in List<void Function(T)>.of(listeners)) {
      cb(value);
    }
  }

  /// Dispatches Quick Ask host callbacks received on `bistre/desktop_host`.
  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case 'onQuickAskShown':
        for (final cb in List<VoidCallback>.of(_quickAskShownListeners)) {
          cb();
        }
        return true;
      case 'onQuickAskBoundsChanged':
        final bounds = QuickAskWindowBounds.tryParseMap(call.arguments);
        if (bounds != null) _emit(_quickAskBoundsListeners, bounds);
        return true;
      case 'onOpenThreadFromQuickAsk':
        final raw = call.arguments;
        _emit(
          _openThreadFromQuickAskListeners,
          raw is Map<Object?, Object?>
              ? (raw['threadId'] as String? ?? '')
              : '',
        );
        return true;
      default:
        return false;
    }
  }

  static VoidCallback _attach<T>(Set<T> set, T cb) {
    set.add(cb);
    return () => set.remove(cb);
  }

  static VoidCallback attachQuickAskShownListener(VoidCallback cb) =>
      _attach(_quickAskShownListeners, cb);

  static VoidCallback attachQuickAskBoundsListener(
    void Function(QuickAskWindowBounds bounds) cb,
  ) => _attach(_quickAskBoundsListeners, cb);

  static VoidCallback attachOpenThreadFromQuickAskListener(
    void Function(String threadId) cb,
  ) => _attach(_openThreadFromQuickAskListeners, cb);

  static Future<bool> _invokeDesktop(
    String method, [
    Map<String, Object?>? args,
  ]) => (debugInvokeOverride != null || Platform.isWindows || Platform.isLinux)
      ? _invoke<bool>(method, args: args, fallback: false)
      : Future<bool>.value(false);

  static Future<bool> showQuickAskWindow({String? activationToken}) =>
      _invokeDesktop('showQuickAskWindow', <String, Object?>{
        if (activationToken != null && activationToken.isNotEmpty)
          'activationToken': activationToken,
      });

  static Future<bool> hideQuickAskWindow() =>
      _invokeDesktop('hideQuickAskWindow');

  static Future<bool> setQuickAskPinned(bool pinned) =>
      _invokeDesktop('setQuickAskPinned', <String, Object?>{'pinned': pinned});

  static Future<bool> openInMainWindow({String? threadId}) => _invokeDesktop(
    'openInMainWindow',
    <String, Object?>{'threadId': threadId ?? ''},
  );

  static Future<QuickAskWindowBounds?> readQuickAskBounds() async =>
      (Platform.isWindows || Platform.isLinux)
      ? QuickAskWindowBounds.tryParseMap(
          await _invoke<Object?>('getQuickAskBounds', fallback: null),
        )
      : null;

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
    if (action == 'quick_ask') {
      await showQuickAskWindow(activationToken: activationToken);
    } else if (action == 'open' && Platform.isLinux) {
      await _invoke<bool>(
        'presentWindow',
        args: {
          if (activationToken?.isNotEmpty ?? false)
            'activationToken': activationToken,
        },
        fallback: false,
      );
    } else if (action == 'quit' && Platform.isLinux) {
      await BistreDesktopHost.cleanupChimeTempFiles();
      await _invoke<bool>('quitWindow', fallback: false);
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
          : '$threadTitle — ${(detail?.isNotEmpty ?? false) ? detail : 'Tool approval needed'}',
    'failure' => masked ? 'Run failed' : '$threadTitle — Run failed',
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
