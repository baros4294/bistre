import 'dart:async';

import 'package:flutter/foundation.dart';

import '../bridge/bistre_engine.dart';
import '../features/chat/feed/search_highlight_spans.dart'
    show SearchHighlightSpec;
import '../features/shell/controller/shell_search_coordinator.dart'
    show InlineFindMatch;
import '../l10n/l10n_keys.g.dart';

/// Semantic tone for a toast bar.
enum ToastTone { info, ok, warn, error }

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
    this.detail,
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

  final int id, extensionsUsed, maxExtensions;
  final L10nKey key;
  final Map<String, Object?>? args;
  final String? detail;
  final ToastTone tone;
  final L10nKey? actionKey;
  final VoidCallback? onAction, onExpire;
  final bool extendable, expiryWarning;
  final Duration extensionDuration;

  bool get canExtend => extendable && extensionsUsed < maxExtensions;

  ToastMessage copyWith({int? id, int? extensionsUsed, bool? expiryWarning}) =>
      ToastMessage(
        key,
        id: id ?? this.id,
        args: args,
        detail: detail,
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

class _ToastEntry {
  _ToastEntry({
    required this.message,
    required this.totalDuration,
    required this.remaining,
  });

  ToastMessage message;
  Duration totalDuration;
  Duration remaining;
  Timer? timer;
  Timer? warningTimer;

  void cancelTimers() {
    timer?.cancel();
    timer = null;
    warningTimer?.cancel();
    warningTimer = null;
  }
}

/// Bounded stack of active toasts (`maxStackSize = 3`). Only the toast overlay listens,
/// so showing, stacking, or dismissing notices never rebuilds the shell.
class ToastNotifier extends ValueNotifier<ToastMessage?> {
  ToastNotifier({Stopwatch? stopwatch})
    : _stopwatch = stopwatch ?? Stopwatch(),
      super(null);

  static const int maxStackSize = 3;
  static const Duration kExpiryWarningLead = Duration(seconds: 5);

  final Stopwatch _stopwatch;
  final List<_ToastEntry> _entries = <_ToastEntry>[];
  int _nextId = 0;
  bool _paused = false;

  bool get isPaused => _paused;
  bool get canExtend => value?.canExtend ?? false;

  /// Ordered active toasts from oldest to newest (at most [maxStackSize]).
  List<ToastMessage> get stack => List<ToastMessage>.unmodifiable([
    for (final entry in _entries) entry.message,
  ]);

  Duration get remaining =>
      _entries.isEmpty ? Duration.zero : remainingFor(_entries.last.message.id);

  Duration remainingFor(int id) {
    final entry = _findEntry(id);
    if (entry == null) return Duration.zero;
    if (_paused) return entry.remaining;
    final left = entry.remaining - _stopwatch.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  Duration totalDurationFor(int id) =>
      _findEntry(id)?.totalDuration ?? Duration.zero;

  void show(ToastMessage message, Duration duration) {
    if (_entries.isNotEmpty && !_paused) _foldElapsed();
    final expired = <VoidCallback>[];
    _removeEntries((e) => e.message.onExpire != null, expired);
    while (_entries.length >= maxStackSize) {
      final oldest = _entries.removeAt(0)..cancelTimers();
      if (oldest.message.onExpire case final cb?) expired.add(cb);
    }
    final clamped = duration.isNegative ? Duration.zero : duration;
    final resolved = message.id == 0
        ? message.copyWith(id: ++_nextId)
        : message;
    _entries.add(
      _ToastEntry(
        message: resolved,
        totalDuration: clamped,
        remaining: clamped,
      ),
    );
    _paused = false;
    _syncValueAndNotify();
    _scheduleAllTimers();
    _runCallbacks(expired);
  }

  void setPaused(bool paused) => paused ? pause() : resume();

  void pause() {
    if (_entries.isEmpty || _paused) return;
    _foldElapsed();
    _cancelAllTimers();
    _paused = true;
    notifyListeners();
  }

  void resume() {
    if (_entries.isEmpty || !_paused) return;
    _paused = false;
    final expired = <VoidCallback>[];
    _removeEntries((e) => e.remaining <= Duration.zero, expired);
    _syncValueAndNotify();
    if (_entries.isNotEmpty) {
      _scheduleAllTimers();
    } else {
      _resetStopwatch();
    }
    _runCallbacks(expired);
  }

  bool extend([Duration? extra]) =>
      _entries.isEmpty ? false : extendById(_entries.last.message.id, extra);

  bool extendById(int id, [Duration? extra]) {
    final entry = _findEntry(id);
    if (entry == null || !entry.message.canExtend) return false;
    if (!_paused) {
      _foldElapsed();
      _cancelAllTimers();
    }
    final delta = extra ?? entry.message.extensionDuration;
    entry.remaining += delta;
    entry.totalDuration = entry.remaining;
    entry.message = entry.message.copyWith(
      extensionsUsed: entry.message.extensionsUsed + 1,
      expiryWarning: false,
    );
    _syncValueAndNotify();
    if (!_paused) _scheduleAllTimers();
    return true;
  }

  void dismissById(int id, {bool triggerExpire = false}) {
    final index = _entries.indexWhere((e) => e.message.id == id);
    if (index < 0) return;
    if (!_paused && _entries.length > 1) _foldElapsed();
    final removed = _entries.removeAt(index)..cancelTimers();
    if (_entries.isEmpty) {
      _resetStopwatch();
      _paused = false;
    } else if (!_paused) {
      _scheduleAllTimers();
    }
    _syncValueAndNotify();
    if (triggerExpire) removed.message.onExpire?.call();
  }

  void dismiss({bool triggerExpire = false}) {
    final expired = <VoidCallback>[];
    for (final entry in _entries) {
      entry.cancelTimers();
      if (triggerExpire && entry.message.onExpire != null) {
        expired.add(entry.message.onExpire!);
      }
    }
    _entries.clear();
    _resetStopwatch();
    _paused = false;
    value = null;
    _runCallbacks(expired);
  }

  void _removeEntries(
    bool Function(_ToastEntry) test,
    List<VoidCallback> expired,
  ) {
    _entries.removeWhere((entry) {
      if (!test(entry)) return false;
      entry.cancelTimers();
      if (entry.message.onExpire case final cb?) expired.add(cb);
      return true;
    });
  }

  void _resetStopwatch() => _stopwatch
    ..stop()
    ..reset();

  static void _runCallbacks(List<VoidCallback> callbacks) {
    for (final cb in callbacks) {
      cb();
    }
  }

  _ToastEntry? _findEntry(int id) {
    for (final entry in _entries) {
      if (entry.message.id == id) return entry;
    }
    return null;
  }

  void _syncValueAndNotify() {
    final nextTop = _entries.isEmpty ? null : _entries.last.message;
    if (identical(value, nextTop)) {
      notifyListeners();
    } else {
      value = nextTop;
    }
  }

  void _foldElapsed() {
    _stopwatch.stop();
    final elapsed = _stopwatch.elapsed;
    for (final entry in _entries) {
      final left = entry.remaining - elapsed;
      entry.remaining = left.isNegative ? Duration.zero : left;
    }
    _stopwatch.reset();
  }

  void _scheduleAllTimers() {
    _cancelAllTimers();
    if (_entries.isEmpty) return;
    _stopwatch
      ..reset()
      ..start();
    for (final entry in _entries) {
      final id = entry.message.id;
      entry.timer = Timer(
        entry.remaining,
        () => dismissById(id, triggerExpire: true),
      );
      if (entry.message.extendable && !entry.message.expiryWarning) {
        final lead = entry.remaining - kExpiryWarningLead;
        if (lead > Duration.zero) {
          entry.warningTimer = Timer(lead, () => _handleExpiryWarning(id));
        }
      }
    }
  }

  void _handleExpiryWarning(int id) {
    final entry = _findEntry(id);
    if (entry == null) return;
    entry.warningTimer = null;
    if (!entry.message.extendable || entry.message.expiryWarning) return;
    entry.message = entry.message.copyWith(expiryWarning: true);
    _syncValueAndNotify();
  }

  void _cancelAllTimers() {
    for (final entry in _entries) {
      entry.cancelTimers();
    }
  }

  @override
  void dispose() {
    _cancelAllTimers();
    _entries.clear();
    _stopwatch.stop();
    super.dispose();
  }
}

/// In-chat inline find query, FTS5 hits, and chronological navigable match state.
/// Only the inline find bar and the message feed listen, so each keystroke or step
/// rebuilds only those two regions.
class SearchNotifier extends ChangeNotifier {
  String _query = '';
  List<EngineSearchHit> _hits = const [];
  List<InlineFindMatch> _matches = const [];
  int _activeMatchIndex = -1;
  Set<String> _matchingNodeIds = const <String>{};

  String get query => _query;
  List<EngineSearchHit> get hits => _hits;
  List<InlineFindMatch> get matches => _matches;
  int get activeMatchIndex => _activeMatchIndex;
  InlineFindMatch? get activeMatch =>
      _activeMatchIndex >= 0 && _activeMatchIndex < _matches.length
      ? _matches[_activeMatchIndex]
      : null;

  /// Returns a [SearchHighlightSpec] for [nodeId] when it contains an active match,
  /// or `null` for non-matching messages (preserving `MarkdownFolioView` static caching).
  SearchHighlightSpec? highlightForNode(String nodeId) {
    if (_query.isEmpty || !_matchingNodeIds.contains(nodeId)) return null;
    final active = activeMatch;
    return SearchHighlightSpec(
      query: _query,
      focusedOccurrenceIndex: active?.nodeId == nodeId
          ? active!.occurrenceInNode
          : null,
    );
  }

  /// Sets any of the fields and notifies once when something changed.
  void update({
    String? query,
    List<EngineSearchHit>? hits,
    List<InlineFindMatch>? matches,
    int? activeMatchIndex,
  }) {
    final nextQuery = query ?? _query;
    final nextHits = hits ?? _hits;
    final nextMatches = matches ?? _matches;
    final clampedIndex = nextMatches.isEmpty
        ? -1
        : (activeMatchIndex ?? _activeMatchIndex).clamp(
            0,
            nextMatches.length - 1,
          );
    final hitsChanged =
        !identical(nextHits, _hits) && !(nextHits.isEmpty && _hits.isEmpty);
    final matchesChanged =
        !identical(nextMatches, _matches) &&
        !(nextMatches.isEmpty && _matches.isEmpty);
    final changed =
        nextQuery != _query ||
        hitsChanged ||
        matchesChanged ||
        clampedIndex != _activeMatchIndex;
    if (!changed) return;
    _query = nextQuery;
    _hits = nextHits;
    if (matchesChanged) {
      _matches = nextMatches;
      _matchingNodeIds = <String>{for (final m in nextMatches) m.nodeId};
    }
    _activeMatchIndex = clampedIndex;
    notifyListeners();
  }

  /// Moves the active match index by [delta] (wrapping around) and returns the new match.
  InlineFindMatch? step(int delta) {
    if (_matches.isEmpty) return null;
    final current = _activeMatchIndex < 0 ? 0 : _activeMatchIndex;
    final next = (current + delta) % _matches.length;
    final normalized = next < 0 ? next + _matches.length : next;
    update(activeMatchIndex: normalized);
    return activeMatch;
  }

  /// Clears the query, hits, and active match state.
  void clear() => update(
    query: '',
    hits: const [],
    matches: const [],
    activeMatchIndex: -1,
  );
}
