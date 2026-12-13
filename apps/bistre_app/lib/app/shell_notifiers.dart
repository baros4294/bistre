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
  });

  final int id;
  final L10nKey key;
  final Map<String, Object?>? args;
  final ToastTone tone;
  final L10nKey? actionKey;
  final VoidCallback? onAction;

  ToastMessage withId(int nextId) => ToastMessage(
    key,
    id: nextId,
    args: args,
    tone: tone,
    actionKey: actionKey,
    onAction: onAction,
  );
}

/// The current toast. Only the toast overlay listens, so showing or dismissing a notice never
/// rebuilds the shell.
class ToastNotifier extends ValueNotifier<ToastMessage?> {
  ToastNotifier() : super(null);

  int _nextId = 0;
  Timer? _timer;

  void show(ToastMessage message, Duration duration) {
    _timer?.cancel();
    value = message.id == 0 ? message.withId(++_nextId) : message;
    _timer = Timer(duration, dismiss);
  }

  void dismiss() {
    _timer?.cancel();
    _timer = null;
    value = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

/// Chat search query, scope, and results. Only the search bar and the feed listen, so each
/// keystroke rebuilds those two and nothing else.
class SearchNotifier extends ChangeNotifier {
  String _query = '';
  List<EngineSearchHit> _hits = const <EngineSearchHit>[];
  bool _allThreads = false;

  String get query => _query;
  List<EngineSearchHit> get hits => _hits;
  bool get allThreads => _allThreads;

  /// Sets any of the fields and notifies once when something changed.
  void update({String? query, List<EngineSearchHit>? hits, bool? allThreads}) {
    final changed =
        (query != null && query != _query) ||
        (hits != null && !identical(hits, _hits)) ||
        (allThreads != null && allThreads != _allThreads);
    if (!changed) return;
    _query = query ?? _query;
    _hits = hits ?? _hits;
    _allThreads = allThreads ?? _allThreads;
    notifyListeners();
  }

  /// Clears the query and results; the chosen scope stays.
  void clear() => update(query: '', hits: const <EngineSearchHit>[]);
}
