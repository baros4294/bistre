import 'dart:async';
import 'dart:convert';

/// Scoped tool approval callback carrying exact `(threadId, runId, callId, decision)` (`A-012`).
typedef ScopedToolApprovalCallback = FutureOr<void> Function(
  String threadId,
  String runId,
  String callId,
  String decision, {
  String? feedback,
  bool saveAllowlist,
});

const int _kToolArgsCacheLimit = 128;
final Map<String, Map<String, Object?>> _toolArgsCache =
    <String, Map<String, Object?>>{};

/// Decodes tool call `argumentsJson` into a map, memoized with a bounded 128-entry LRU cache.
Map<String, Object?> decodeToolArgsMapCached(String raw) {
  if (raw.trim().isEmpty) return const <String, Object?>{};
  final cached = _toolArgsCache.remove(raw);
  if (cached != null) {
    _toolArgsCache[raw] = cached;
    return cached;
  }
  Map<String, Object?> parsed;
  try {
    final v = jsonDecode(raw);
    parsed = v is Map<String, Object?>
        ? Map<String, Object?>.unmodifiable(v)
        : const <String, Object?>{};
  } on FormatException {
    parsed = const <String, Object?>{};
  }
  if (_toolArgsCache.length >= _kToolArgsCacheLimit) {
    _toolArgsCache.remove(_toolArgsCache.keys.first);
  }
  _toolArgsCache[raw] = parsed;
  return parsed;
}
