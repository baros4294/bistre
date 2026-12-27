import 'package:flutter/widgets.dart' show visibleForTesting;

export 'vertical_fuzzy_picker.dart'
    show
        VerticalFuzzyPicker,
        buildFuzzyHighlightedLabel,
        fuzzyMatchHighlightColors;

/// Fast case + Latin/Vietnamese/Arabic diacritic folding for interactive search.
String normalizeFuzzyText(String input) {
  if (input.isEmpty) return '';
  final buf = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final cu = input.codeUnitAt(i);
    if (cu >= 0x41 && cu <= 0x5A) {
      buf.writeCharCode(cu + 32);
      continue;
    }
    if (cu < 0x80) {
      buf.writeCharCode(cu);
      continue;
    }
    if ((cu >= 0x0300 && cu <= 0x036F) ||
        (cu >= 0x064B && cu <= 0x065F) ||
        cu == 0x0670 ||
        cu == 0x0640) {
      continue;
    }
    final mapped = _kFoldMap[cu];
    if (mapped != null) {
      buf.writeCharCode(mapped);
    } else {
      buf.write(String.fromCharCode(cu).toLowerCase());
    }
  }
  return buf.toString();
}

const Map<int, int> _kFoldMap = {
  // Latin-1 + Vietnamese diacritics -> ASCII lowercase
  0x00C0: 0x61, 0x00C1: 0x61, 0x00C2: 0x61, 0x00C3: 0x61, 0x00C4: 0x61,
  0x00C5: 0x61, 0x00E0: 0x61, 0x00E1: 0x61, 0x00E2: 0x61, 0x00E3: 0x61,
  0x00E4: 0x61, 0x00E5: 0x61, 0x0102: 0x61, 0x0103: 0x61, 0x1EA0: 0x61,
  0x1EA1: 0x61, 0x1EA2: 0x61, 0x1EA3: 0x61, 0x1EA4: 0x61, 0x1EA5: 0x61,
  0x1EA6: 0x61, 0x1EA7: 0x61, 0x1EA8: 0x61, 0x1EA9: 0x61, 0x1EAA: 0x61,
  0x1EAB: 0x61, 0x1EAC: 0x61, 0x1EAD: 0x61, 0x1EAE: 0x61, 0x1EAF: 0x61,
  0x1EB0: 0x61, 0x1EB1: 0x61, 0x1EB2: 0x61, 0x1EB3: 0x61, 0x1EB4: 0x61,
  0x1EB5: 0x61, 0x1EB6: 0x61, 0x1EB7: 0x61,
  0x00C7: 0x63, 0x00E7: 0x63, 0x0110: 0x64, 0x0111: 0x64,
  0x00C8: 0x65, 0x00C9: 0x65, 0x00CA: 0x65, 0x00CB: 0x65, 0x00E8: 0x65,
  0x00E9: 0x65, 0x00EA: 0x65, 0x00EB: 0x65, 0x1EB8: 0x65, 0x1EB9: 0x65,
  0x1EBA: 0x65, 0x1EBB: 0x65, 0x1EBC: 0x65, 0x1EBD: 0x65, 0x1EBE: 0x65,
  0x1EBF: 0x65, 0x1EC0: 0x65, 0x1EC1: 0x65, 0x1EC2: 0x65, 0x1EC3: 0x65,
  0x1EC4: 0x65, 0x1EC5: 0x65, 0x1EC6: 0x65, 0x1EC7: 0x65,
  0x00CC: 0x69, 0x00CD: 0x69, 0x00CE: 0x69, 0x00CF: 0x69, 0x00EC: 0x69,
  0x00ED: 0x69, 0x00EE: 0x69, 0x00EF: 0x69, 0x1EC8: 0x69, 0x1EC9: 0x69,
  0x1ECA: 0x69, 0x1ECB: 0x69, 0x00D1: 0x6E, 0x00F1: 0x6E,
  0x00D2: 0x6F, 0x00D3: 0x6F, 0x00D4: 0x6F, 0x00D5: 0x6F, 0x00D6: 0x6F,
  0x00F2: 0x6F, 0x00F3: 0x6F, 0x00F4: 0x6F, 0x00F5: 0x6F, 0x00F6: 0x6F,
  0x01A0: 0x6F, 0x01A1: 0x6F, 0x1ECC: 0x6F, 0x1ECD: 0x6F, 0x1ECE: 0x6F,
  0x1ECF: 0x6F, 0x1ED0: 0x6F, 0x1ED1: 0x6F, 0x1ED2: 0x6F, 0x1ED3: 0x6F,
  0x1ED4: 0x6F, 0x1ED5: 0x6F, 0x1ED6: 0x6F, 0x1ED7: 0x6F, 0x1ED8: 0x6F,
  0x1ED9: 0x6F, 0x1EDA: 0x6F, 0x1EDB: 0x6F, 0x1EDC: 0x6F, 0x1EDD: 0x6F,
  0x1EDE: 0x6F, 0x1EDF: 0x6F, 0x1EE0: 0x6F, 0x1EE1: 0x6F, 0x1EE2: 0x6F,
  0x1EE3: 0x6F,
  0x00D9: 0x75, 0x00DA: 0x75, 0x00DB: 0x75, 0x00DC: 0x75, 0x00F9: 0x75,
  0x00FA: 0x75, 0x00FB: 0x75, 0x00FC: 0x75, 0x01AF: 0x75, 0x01B0: 0x75,
  0x1EE4: 0x75, 0x1EE5: 0x75, 0x1EE6: 0x75, 0x1EE7: 0x75, 0x1EE8: 0x75,
  0x1EE9: 0x75, 0x1EEA: 0x75, 0x1EEB: 0x75, 0x1EEC: 0x75, 0x1EED: 0x75,
  0x1EEE: 0x75, 0x1EEF: 0x75, 0x1EF0: 0x75, 0x1EF1: 0x75,
  0x00DD: 0x79, 0x00FD: 0x79, 0x00FF: 0x79, 0x1EF2: 0x79, 0x1EF3: 0x79,
  0x1EF4: 0x79, 0x1EF5: 0x79, 0x1EF6: 0x79, 0x1EF7: 0x79, 0x1EF8: 0x79,
  0x1EF9: 0x79,
  // Arabic alef / teh-marbuta / alef-maksura normalization
  0x0622: 0x0627, 0x0623: 0x0627, 0x0625: 0x0627, 0x0671: 0x0627,
  0x0629: 0x0647, 0x0649: 0x064A,
};

bool _isSep(int cu) =>
    cu == 0x20 ||
    cu == 0x2B ||
    cu == 0x2D ||
    cu == 0x5F ||
    cu == 0x2F ||
    cu == 0x2E ||
    cu == 0x3A;

/// Scores a single normalized query token against a normalized candidate string
/// (prefix > boundary substring > substring > ordered subsequence).
int? _scoreToken(String q, String cand) {
  final ql = q.length;
  final cl = cand.length;
  if (ql == 0) return 0;
  if (ql > cl) return null;
  if (cand == q) return 2000 - cl;
  if (cand.startsWith(q)) return 1400 - (cl - ql);
  final pos = cand.indexOf(q);
  if (pos >= 0) {
    final atBoundary = _isSep(cand.codeUnitAt(pos - 1));
    return (atBoundary ? 1050 : 750) - pos * 2 - (cl - ql);
  }
  var qi = 0;
  var score = 200;
  var prevMatch = -2;
  var firstMatch = -1;
  for (var ci = 0; ci < cl && qi < ql; ci++) {
    if (cand.codeUnitAt(ci) == q.codeUnitAt(qi)) {
      if (firstMatch < 0) firstMatch = ci;
      if (ci == prevMatch + 1) {
        score += 35;
      } else if (ci == 0 || _isSep(cand.codeUnitAt(ci - 1))) {
        score += 55;
      }
      prevMatch = ci;
      qi++;
    }
  }
  if (qi < ql) return null;
  final span = prevMatch - firstMatch + 1;
  return (score - span - (cl - ql) ~/ 2).clamp(1, 700);
}

final class _IndexedEntry<T> {
  const _IndexedEntry(this.value, this.index, this.fields, this.charMask);
  final T value;
  final int index, charMask;
  final List<String> fields;
}

int _asciiMask(String s) {
  var mask = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0x61 && c <= 0x7A) {
      mask |= 1 << (c - 0x61);
    } else if (c >= 0x30 && c <= 0x39) {
      mask |= 1 << (26 + c - 0x30);
    }
  }
  return mask;
}

/// Pre-folded fuzzy search index cached over a catalog list (`<= 0.5 ms` p95 on 400 models).
final class FuzzySearchIndex<T> {
  FuzzySearchIndex(
    List<T> items, {
    required List<String> Function(T item) fieldsOf,
  }) : _entries = <_IndexedEntry<T>>[
         for (var i = 0; i < items.length; i++)
           _buildEntry(items[i], i, fieldsOf(items[i])),
       ];

  static _IndexedEntry<T> _buildEntry<T>(T item, int index, List<String> raw) {
    final fields = <String>[];
    var mask = 0;
    for (final f in raw) {
      final trimmed = f.trim();
      if (trimmed.isEmpty) continue;
      final norm = normalizeFuzzyText(trimmed);
      fields.add(norm);
      mask |= _asciiMask(norm);
    }
    return _IndexedEntry<T>(item, index, fields, mask);
  }

  final List<_IndexedEntry<T>> _entries;

  @visibleForTesting
  int debugLastScoredEntries = 0;

  List<T> search(String query, {int? limit, bool Function(T item)? where}) {
    debugLastScoredEntries = 0;
    final qNorm = normalizeFuzzyText(query.trim());
    if (qNorm.isEmpty) {
      final out = [
        for (final e in _entries)
          if (where == null || where(e.value)) e.value,
      ];
      return limit == null || out.length <= limit ? out : out.sublist(0, limit);
    }
    final qMask = _asciiMask(qNorm);
    final hasSpace = qNorm.contains(' ');
    final tokens = hasSpace
        ? qNorm.split(' ').where((t) => t.isNotEmpty).toList(growable: false)
        : <String>[qNorm];
    final hits = <(int, int, T)>[];
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      if ((entry.charMask & qMask) != qMask) continue;
      if (where != null && !where(entry.value)) continue;
      debugLastScoredEntries++;
      final s = _scoreEntry(qNorm, tokens, entry.fields);
      if (s != null) hits.add((s, entry.index, entry.value));
    }
    hits.sort((a, b) {
      final cmp = b.$1.compareTo(a.$1);
      return cmp != 0 ? cmp : a.$2.compareTo(b.$2);
    });
    final end = limit == null || hits.length <= limit ? hits.length : limit;
    return [for (var i = 0; i < end; i++) hits[i].$3];
  }

  static int? _scoreEntry(
    String fullQuery,
    List<String> tokens,
    List<String> fields,
  ) {
    if (fields.isEmpty) return null;
    var bestFull = -1;
    for (var fi = 0; fi < fields.length; fi++) {
      final s = _scoreToken(fullQuery, fields[fi]);
      if (s != null) {
        final weighted = s - fi * 80;
        if (weighted > bestFull) bestFull = weighted;
      }
    }
    if (tokens.length == 1) return bestFull >= 0 ? bestFull : null;
    var sum = 0;
    for (final tok in tokens) {
      var bestTok = -1;
      for (var fi = 0; fi < fields.length; fi++) {
        final s = _scoreToken(tok, fields[fi]);
        if (s != null) {
          final weighted = s - fi * 60;
          if (weighted > bestTok) bestTok = weighted;
        }
      }
      if (bestTok < 0) return null;
      sum += bestTok;
    }
    final combined = sum ~/ tokens.length;
    return bestFull > combined ? bestFull + 120 : combined;
  }
}

/// Filters and ranks [items] across [fields]. Empty queries keep original order.
List<T> fuzzyFilter<T>(
  Iterable<T> items,
  String query,
  Iterable<String> Function(T item) fields,
) {
  final list = items is List<T> ? items : items.toList(growable: false);
  if (query.trim().isEmpty) return list;
  return FuzzySearchIndex<T>(
    list,
    fieldsOf: (item) => fields(item).toList(growable: false),
  ).search(query);
}

({String folded, List<int> starts, List<int> ends}) _foldForHighlight(
  String text,
) {
  final buf = StringBuffer();
  final starts = <int>[];
  final ends = <int>[];
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if ((cu >= 0x0300 && cu <= 0x036F) ||
        (cu >= 0x064B && cu <= 0x065F) ||
        cu == 0x0670 ||
        cu == 0x0640) {
      if (ends.isNotEmpty) ends[ends.length - 1] = i + 1;
      continue;
    }
    final int outCu;
    if (cu >= 0x41 && cu <= 0x5A) {
      outCu = cu + 32;
    } else if (cu < 0x80) {
      outCu = cu;
    } else {
      final mapped = _kFoldMap[cu];
      if (mapped != null) {
        outCu = mapped;
      } else {
        final lower = String.fromCharCode(cu).toLowerCase();
        buf.write(lower);
        for (var j = 0; j < lower.length; j++) {
          starts.add(i);
          ends.add(i + 1);
        }
        continue;
      }
    }
    buf.writeCharCode(outCu);
    starts.add(i);
    ends.add(i + 1);
  }
  return (folded: buf.toString(), starts: starts, ends: ends);
}

List<({int start, int end})> _mergeHighlightRanges(
  List<({int start, int end})> raw,
) {
  if (raw.length <= 1) return raw;
  raw.sort((a, b) => a.start != b.start ? a.start - b.start : a.end - b.end);
  final merged = <({int start, int end})>[raw.first];
  for (var i = 1; i < raw.length; i++) {
    final prev = merged.last;
    final cur = raw[i];
    if (cur.start <= prev.end) {
      if (cur.end > prev.end) {
        merged[merged.length - 1] = (start: prev.start, end: cur.end);
      }
    } else {
      merged.add(cur);
    }
  }
  return merged;
}

/// Finds non-overlapping diacritic-tolerant highlight ranges of [query] in [text],
/// mapped back to valid UTF-16 code-unit offsets in [text].
List<({int start, int end})> findFuzzyHighlightRanges(
  String text,
  String query,
) {
  final qNorm = normalizeFuzzyText(query.trim());
  if (qNorm.isEmpty || text.isEmpty) return const <({int start, int end})>[];
  final folded = _foldForHighlight(text);
  final hay = folded.folded;
  if (hay.isEmpty) return const <({int start, int end})>[];

  final tokens = qNorm
      .split(RegExp(r'[\s+]+'))
      .where((t) => t.isNotEmpty)
      .toList(growable: false);
  final raw = <({int start, int end})>[];

  void collectSubstrings(String needle) {
    var cursor = 0;
    while (cursor < hay.length) {
      final idx = hay.indexOf(needle, cursor);
      if (idx < 0) break;
      final endIdx = idx + needle.length - 1;
      raw.add((start: folded.starts[idx], end: folded.ends[endIdx]));
      cursor = idx + needle.length;
    }
  }

  collectSubstrings(qNorm);
  if (raw.isEmpty && tokens.isNotEmpty) {
    for (final tok in tokens) {
      final before = raw.length;
      collectSubstrings(tok);
      if (raw.length == before && tok.length >= 2) {
        var qi = 0;
        final hits = <int>[];
        for (var ci = 0; ci < hay.length && qi < tok.length; ci++) {
          if (hay.codeUnitAt(ci) == tok.codeUnitAt(qi)) {
            hits.add(ci);
            qi++;
          }
        }
        if (qi == tok.length) {
          for (final ci in hits) {
            raw.add((start: folded.starts[ci], end: folded.ends[ci]));
          }
        }
      }
    }
  }
  return _mergeHighlightRanges(raw);
}
