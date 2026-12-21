import 'dart:async';

/// Manages Undo-window pending deletes with optional timers and monotonic tokens per key.
class PendingDeleteQueue<K> {
  final Map<K, (Timer?, int)> _entries = <K, (Timer?, int)>{};
  int _seq = 0;

  bool get isEmpty => _entries.isEmpty;
  Iterable<K> get keys => _entries.keys;
  bool containsKey(K key) => _entries.containsKey(key);

  /// Registers a pending delete whose expiry is driven externally (e.g. an extendable toast).
  int register(K key) {
    _entries.remove(key)?.$1?.cancel();
    final token = ++_seq;
    _entries[key] = (null, token);
    return token;
  }

  void schedule(K key, void Function(int token) onFire) {
    _entries.remove(key)?.$1?.cancel();
    final token = ++_seq;
    _entries[key] = (
      Timer(const Duration(seconds: 8), () => onFire(token)),
      token,
    );
  }

  int scheduleBatch(Iterable<K> keys, void Function(int token) onFire) {
    final token = ++_seq;
    final timer = Timer(const Duration(seconds: 8), () => onFire(token));
    for (final key in keys) {
      _entries.remove(key)?.$1?.cancel();
      _entries[key] = (timer, token);
    }
    return token;
  }

  bool cancel(K key) {
    final entry = _entries.remove(key);
    if (entry == null) return false;
    entry.$1?.cancel();
    return true;
  }

  bool claim(K key, int token) {
    if (_entries[key]?.$2 != token) return false;
    _entries.remove(key);
    return true;
  }

  List<K> drain([bool Function(K key)? where]) {
    if (_entries.isEmpty) return <K>[];
    final matched = where == null
        ? _entries.keys.toList()
        : _entries.keys.where(where).toList();
    for (final key in matched) {
      _entries.remove(key)?.$1?.cancel();
    }
    return matched;
  }
}
