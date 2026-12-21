import 'dart:async';

import 'package:flutter/foundation.dart';

import '../bridge/bistre_engine.dart';
import '../l10n/l10n_keys.g.dart';

/// Semantic tone for a floating pill toast.
enum ToastTone { info, ok, error }

/// Standard floating-toast lifetimes.
enum ToastDuration {
  brief(Duration(milliseconds: 2800)),
  normal(Duration(seconds: 6)),
  long(Duration(seconds: 8)),
  persistent(Duration(seconds: 12));

  const ToastDuration(this.value);
  final Duration value;
}

/// One transient notice with an optional action (for example Undo) and ICU args.
@immutable
class ToastMessage {
  const ToastMessage(
    this.key, {
    this.id = 0,
    this.args,
    this.tone = ToastTone.info,
    this.actionKey,
    this.onAction,
    this.onExpire,
    this.extendable = false,
    this.extensionsUsed = 0,
    this.maxExtensions = defaultMaxExtensions,
    this.extensionDuration = defaultExtensionDuration,
    this.expiryWarning = false,
  });

  static const int defaultMaxExtensions = 10;
  static const Duration defaultExtensionDuration = Duration(seconds: 20);

  final int id;
  final L10nKey key;
  final Map<String, Object?>? args;
  final ToastTone tone;
  final L10nKey? actionKey;
  final VoidCallback? onAction;
  final VoidCallback? onExpire;
  final bool extendable;
  final int extensionsUsed;
  final int maxExtensions;
  final Duration extensionDuration;
  final bool expiryWarning;

  bool get canExtend => extendable && extensionsUsed < maxExtensions;

  ToastMessage copyWith({int? id, int? extensionsUsed, bool? expiryWarning}) =>
      ToastMessage(
        key,
        id: id ?? this.id,
        args: args,
        tone: tone,
        actionKey: actionKey,
        onAction: onAction,
        onExpire: onExpire,
        extendable: extendable,
        extensionsUsed: extensionsUsed ?? this.extensionsUsed,
        maxExtensions: maxExtensions,
        extensionDuration: extensionDuration,
        expiryWarning: expiryWarning ?? this.expiryWarning,
      );
}

/// The current toast. Only the toast overlay listens, so showing or dismissing a notice never
/// rebuilds the shell.
class ToastNotifier extends ValueNotifier<ToastMessage?> {
  ToastNotifier({Stopwatch? stopwatch})
    : _stopwatch = stopwatch ?? Stopwatch(),
      super(null);

  static const Duration kExpiryWarningLead = Duration(seconds: 5);

  final Stopwatch _stopwatch;
  int _nextId = 0;
  Timer? _timer;
  Timer? _warningTimer;
  Duration _remaining = Duration.zero;
  bool _paused = false;

  bool get isPaused => _paused;
  bool get canExtend => value?.canExtend ?? false;

  Duration get remaining {
    if (value == null) return Duration.zero;
    if (_paused) return _remaining;
    final left = _remaining - _stopwatch.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  void show(ToastMessage message, Duration duration) {
    final superseded = value;
    _resetState();
    _remaining = duration.isNegative ? Duration.zero : duration;
    value = message.id == 0 ? message.copyWith(id: ++_nextId) : message;
    _scheduleTimers();
    superseded?.onExpire?.call();
  }

  void setPaused(bool paused) => paused ? pause() : resume();

  void pause() {
    if (value == null || _paused) return;
    _foldElapsed();
    _cancelTimers();
    _paused = true;
  }

  void resume() {
    if (value == null || !_paused) return;
    _paused = false;
    if (_remaining <= Duration.zero) {
      dismiss(triggerExpire: true);
      return;
    }
    _scheduleTimers();
  }

  bool extend([Duration? extra]) {
    final current = value;
    if (current == null || !current.canExtend) return false;
    if (!_paused) {
      _foldElapsed();
      _cancelTimers();
    }
    _remaining += extra ?? current.extensionDuration;
    value = current.copyWith(
      extensionsUsed: current.extensionsUsed + 1,
      expiryWarning: false,
    );
    if (!_paused) _scheduleTimers();
    return true;
  }

  void dismiss({bool triggerExpire = false}) {
    final previous = value;
    _resetState();
    value = null;
    if (triggerExpire) previous?.onExpire?.call();
  }

  void _foldElapsed() {
    _stopwatch.stop();
    final left = _remaining - _stopwatch.elapsed;
    _remaining = left.isNegative ? Duration.zero : left;
    _stopwatch.reset();
  }

  void _resetState() {
    _cancelTimers();
    _stopwatch
      ..stop()
      ..reset();
    _remaining = Duration.zero;
    _paused = false;
  }

  void _scheduleTimers() {
    _cancelTimers();
    final current = value;
    if (current == null) return;
    _stopwatch
      ..reset()
      ..start();
    _timer = Timer(_remaining, () => dismiss(triggerExpire: true));
    if (current.extendable && !current.expiryWarning) {
      final lead = _remaining - kExpiryWarningLead;
      if (lead > Duration.zero) {
        _warningTimer = Timer(lead, _handleExpiryWarning);
      }
    }
  }

  void _handleExpiryWarning() {
    _warningTimer = null;
    final current = value;
    if (current == null || !current.extendable || current.expiryWarning) return;
    value = current.copyWith(expiryWarning: true);
  }

  void _cancelTimers() {
    _timer?.cancel();
    _timer = null;
    _warningTimer?.cancel();
    _warningTimer = null;
  }

  @override
  void dispose() {
    _cancelTimers();
    _stopwatch.stop();
    super.dispose();
  }
}

/// Chat search query, scope, and results. Only the search bar and the feed listen, so each
/// keystroke rebuilds those two and nothing else.
class SearchNotifier extends ChangeNotifier {
  String _query = '';
  List<EngineSearchHit> _hits = const <EngineSearchHit>[];
  bool _allThreads = false;
  bool _loading = false;
  Object? _error;

  String get query => _query;
  List<EngineSearchHit> get hits => _hits;
  bool get allThreads => _allThreads;
  bool get loading => _loading;
  Object? get error => _error;

  /// Sets any of the fields and notifies once when something changed.
  void update({
    String? query,
    List<EngineSearchHit>? hits,
    bool? allThreads,
    bool? loading,
    Object? error,
    bool clearError = false,
  }) {
    final nextError = clearError ? null : (error ?? _error);
    final changed =
        (query != null && query != _query) ||
        (hits != null && !identical(hits, _hits)) ||
        (allThreads != null && allThreads != _allThreads) ||
        (loading != null && loading != _loading) ||
        nextError != _error;
    if (!changed) return;
    _query = query ?? _query;
    _hits = hits ?? _hits;
    _allThreads = allThreads ?? _allThreads;
    _loading = loading ?? _loading;
    _error = nextError;
    notifyListeners();
  }

  /// Clears the query, results, loading, and error; the chosen scope stays.
  void clear() => update(
    query: '',
    hits: const <EngineSearchHit>[],
    loading: false,
    clearError: true,
  );
}
