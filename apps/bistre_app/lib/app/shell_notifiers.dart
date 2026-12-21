import 'dart:async';

import 'package:flutter/foundation.dart';

import '../bridge/bistre_engine.dart';
import '../features/chat/markdown/search_highlight_spans.dart'
    show SearchHighlightSpec;
import '../features/shell/chrome/inline_find_helper.dart' show InlineFindMatch;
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

/// In-chat inline find query, FTS5 hits, and chronological navigable match state.
/// Only the inline find bar and the message feed listen, so each keystroke or step
/// rebuilds only those two regions.
class SearchNotifier extends ChangeNotifier {
  String _query = '';
  List<EngineSearchHit> _hits = const <EngineSearchHit>[];
  List<InlineFindMatch> _matches = const <InlineFindMatch>[];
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
    final changed =
        nextQuery != _query ||
        !identical(nextHits, _hits) ||
        !identical(nextMatches, _matches) ||
        clampedIndex != _activeMatchIndex;
    if (!changed) return;
    _query = nextQuery;
    _hits = nextHits;
    if (!identical(nextMatches, _matches)) {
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
    hits: const <EngineSearchHit>[],
    matches: const <InlineFindMatch>[],
    activeMatchIndex: -1,
  );
}
