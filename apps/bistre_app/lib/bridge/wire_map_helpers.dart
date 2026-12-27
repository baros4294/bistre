/// Shared wire-map deserialization and sentinel-`copyWith` helpers for bridge
/// records, controller models, and persisted preferences.
///
/// Centralizing these primitives avoids duplicating private `_optStr`/`_optInt`/
/// `_optBool`/`_keep`/`_pick` boilerplate across dozens of model files.
const Object kWireKeep = Object();

/// Returns [current] when [next] is [kWireKeep], otherwise casts [next] to `T?`.
T? wirePick<T>(Object? next, T? current) =>
    identical(next, kWireKeep) ? current : next as T?;

/// Returns trimmed non-empty string or `null`.
String? wireOptStr(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  return s.isEmpty ? null : s;
}

/// Returns string value or [fallback] when missing/wrong type.
String wireStr(Object? v, [String fallback = '']) => v is String ? v : fallback;

/// Returns finite integer or `null`.
int? wireOptInt(Object? v) => v is num && v.isFinite ? v.toInt() : null;

/// Returns finite integer or [fallback].
int wireInt(Object? v, [int fallback = 0]) => wireOptInt(v) ?? fallback;

/// Returns finite double or `null`.
double? wireOptDouble(Object? v) =>
    v is num && v.isFinite ? v.toDouble() : null;

/// Returns finite double or [fallback].
double wireDouble(Object? v, [double fallback = 0.0]) =>
    wireOptDouble(v) ?? fallback;

/// Returns boolean or `null`.
bool? wireOptBool(Object? v) => v is bool ? v : null;

/// Returns boolean or [fallback].
bool wireBool(Object? v, [bool fallback = false]) => v is bool ? v : fallback;

/// Returns a `Map<String, Object?>` view or an empty const map.
Map<String, Object?> wireSubMap(Object? v) =>
    v is Map<String, Object?> ? v : const <String, Object?>{};

/// Decodes a JSON list of strings, skipping non-string entries.
List<String> wireStrList(Object? v) => v is List
    ? <String>[
        for (final item in v)
          if (item is String) item,
      ]
    : const <String>[];

/// Decodes a JSON object into `Map<String, String>`, skipping non-string entries.
Map<String, String> wireStrMap(Object? v) => v is Map
    ? <String, String>{
        for (final e in v.entries)
          if (e.key is String && e.value is String)
            e.key as String: e.value as String,
      }
    : const <String, String>{};
