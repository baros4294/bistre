/// Comment- and string-aware balanced-delimiter scanner for Rust source files.
/// Used by `rust_static_perf_gates.dart`, `static_gates.dart`, and `test_hygiene_gates.dart`
/// so inline test modules, nested attributes, and test blocks are parsed accurately.
library;

/// One extracted Rust `#[test]` / `#[tokio::test]` function block.
class RustTestBlock {
  const RustTestBlock({
    required this.name,
    required this.startLine,
    required this.body,
    required this.shouldPanic,
  });

  final String name;
  final int startLine;
  final String body;
  final bool shouldPanic;
}

/// Replaces every `#[cfg(test)]` (or `#[cfg(all(..., test, ...))]`) item with spaces while
/// preserving exact newline offsets so production items placed AFTER a test module stay visible.
String stripRustCfgTestBlocks(String content) {
  final out = List<int>.from(content.codeUnits);
  final len = content.length;
  var i = 0;

  while (i < len) {
    final skip = skipRustNonCode(content, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    if (content.codeUnitAt(i) == 0x23 /* # */ &&
        i + 1 < len &&
        content.codeUnitAt(i + 1) == 0x5B /* [ */ ) {
      final attrEnd = matchBalancedRust(content, i + 1, 0x5B, 0x5D);
      if (attrEnd > i + 1 && _isCfgTestAttr(content.substring(i, attrEnd))) {
        final itemEnd = findAnnotatedRustItemEnd(content, attrEnd);
        blankPreservingNewlines(out, i, itemEnd);
        i = itemEnd;
        continue;
      }
    }
    i++;
  }
  return String.fromCharCodes(out);
}

/// Returns true if [content] contains any `#[cfg_attr(..., allow(...))]` or
/// `#[cfg_attr(..., expect(...))]` attribute, including nested predicates like `all(not(test), unix)`.
bool hasNestedCfgAttrBypass(String content) {
  final len = content.length;
  var i = 0;
  while (i < len) {
    final skip = skipRustNonCode(content, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    if (content.codeUnitAt(i) == 0x23) {
      var j = i + 1;
      if (j < len && content.codeUnitAt(j) == 0x21) j++;
      if (j < len && content.codeUnitAt(j) == 0x5B) {
        final attrEnd = matchBalancedRust(content, j, 0x5B, 0x5D);
        if (attrEnd > j) {
          if (_attrBodyIsCfgAttrBypass(content.substring(j + 1, attrEnd - 1))) {
            return true;
          }
          i = attrEnd;
          continue;
        }
      }
    }
    i++;
  }
  return false;
}

bool _attrBodyIsCfgAttrBypass(String body) {
  final m = RegExp(r'^\s*cfg_attr\s*\(').firstMatch(body);
  if (m == null) return false;
  var depth = 0;
  var firstComma = -1;
  for (var i = m.end - 1; i < body.length; i++) {
    final cu = body.codeUnitAt(i);
    if (cu == 0x28) {
      depth++;
    } else if (cu == 0x29) {
      depth--;
      if (depth == 0) break;
    } else if (cu == 0x2C && depth == 1) {
      firstComma = i;
      break;
    }
  }
  if (firstComma < 0) return false;
  return RegExp(r'(?:^|,)\s*(?:allow|expect)\s*\(')
      .hasMatch(body.substring(firstComma + 1));
}

/// Extracts all Rust `#[test]` and `#[tokio::test]` functions with balanced brace bodies.
List<RustTestBlock> extractRustTestBlocks(String content) {
  final blocks = <RustTestBlock>[];
  final len = content.length;
  var i = 0;
  while (i < len) {
    final skip = skipRustNonCode(content, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    if (content.codeUnitAt(i) == 0x23 &&
        i + 1 < len &&
        content.codeUnitAt(i + 1) == 0x5B) {
      final attrEnd = matchBalancedRust(content, i + 1, 0x5B, 0x5D);
      final attrText = content.substring(i, attrEnd);
      if (RegExp(r'^#\[\s*(?:[A-Za-z0-9_]+::)*test\b').hasMatch(attrText)) {
        var cursor = attrEnd;
        var shouldPanic = false;
        while (cursor < len) {
          cursor = _skipWsAndComments(content, cursor);
          if (cursor + 1 < len &&
              content.codeUnitAt(cursor) == 0x23 &&
              content.codeUnitAt(cursor + 1) == 0x5B) {
            final nextEnd = matchBalancedRust(content, cursor + 1, 0x5B, 0x5D);
            if (content.substring(cursor, nextEnd).contains('should_panic')) {
              shouldPanic = true;
            }
            cursor = nextEnd;
            continue;
          }
          break;
        }
        final sigMatch = RegExp(
          r'^(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)',
        ).firstMatch(content.substring(cursor));
        if (sigMatch != null) {
          final openBrace = findNextRustTopLevelChar(
            content,
            cursor + sigMatch.end,
            0x7B,
            stopAt: 0x3B,
          );
          if (openBrace >= 0) {
            final closeEnd = matchBalancedRust(content, openBrace, 0x7B, 0x7D);
            final startLine =
                '\n'.allMatches(content.substring(0, cursor)).length + 1;
            blocks.add(
              RustTestBlock(
                name: sigMatch.group(1)!,
                startLine: startLine,
                body: content.substring(openBrace, closeEnd),
                shouldPanic: shouldPanic,
              ),
            );
            i = closeEnd;
            continue;
          }
        }
      }
      i = attrEnd;
      continue;
    }
    i++;
  }
  return blocks;
}

bool _isCfgTestAttr(String attrText) {
  final inner = attrText.replaceAll(RegExp(r'\s+'), '');
  return inner == '#[cfg(test)]' ||
      (inner.startsWith('#[cfg(all(') &&
          RegExp(r'(?:^|[(,])test(?:[,)]|$)').hasMatch(inner));
}

int findAnnotatedRustItemEnd(String s, int start) {
  final len = s.length;
  var i = start;
  var parenDepth = 0;
  var bracketDepth = 0;
  while (i < len) {
    final skip = skipRustNonCode(s, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    final cu = s.codeUnitAt(i);
    if (cu == 0x28) {
      parenDepth++;
    } else if (cu == 0x29 && parenDepth > 0) {
      parenDepth--;
    } else if (cu == 0x5B) {
      bracketDepth++;
    } else if (cu == 0x5D && bracketDepth > 0) {
      bracketDepth--;
    } else if (parenDepth == 0 && bracketDepth == 0) {
      if (cu == 0x3B) return i + 1;
      if (cu == 0x7B) {
        final end = matchBalancedRust(s, i, 0x7B, 0x7D);
        final j = _skipWsAndComments(s, end);
        return (j < len && s.codeUnitAt(j) == 0x3B) ? j + 1 : end;
      }
    }
    i++;
  }
  return len;
}

int findNextRustTopLevelChar(
  String s,
  int start,
  int target, {
  int stopAt = -1,
}) {
  final len = s.length;
  var i = start;
  var paren = 0;
  var bracket = 0;
  while (i < len) {
    final skip = skipRustNonCode(s, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    final cu = s.codeUnitAt(i);
    if (cu == 0x28) {
      paren++;
    } else if (cu == 0x29 && paren > 0) {
      paren--;
    } else if (cu == 0x5B) {
      bracket++;
    } else if (cu == 0x5D && bracket > 0) {
      bracket--;
    } else if (paren == 0 && bracket == 0) {
      if (cu == target) return i;
      if (stopAt >= 0 && cu == stopAt) return -1;
    }
    i++;
  }
  return -1;
}

int matchBalancedRust(String s, int openIdx, int openCu, int closeCu) {
  final len = s.length;
  var depth = 0;
  var i = openIdx;
  while (i < len) {
    final skip = skipRustNonCode(s, i);
    if (skip > i) {
      i = skip;
      continue;
    }
    final cu = s.codeUnitAt(i);
    if (cu == openCu) {
      depth++;
    } else if (cu == closeCu) {
      depth--;
      if (depth == 0) return i + 1;
    }
    i++;
  }
  return len;
}

int _skipWsAndComments(String s, int i) {
  final len = s.length;
  while (i < len) {
    final cu = s.codeUnitAt(i);
    if (cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D) {
      i++;
      continue;
    }
    if (cu == 0x2F &&
        i + 1 < len &&
        (s.codeUnitAt(i + 1) == 0x2F || s.codeUnitAt(i + 1) == 0x2A)) {
      i = skipRustNonCode(s, i);
      continue;
    }
    break;
  }
  return i;
}

/// Skips Rust line comments, nested block comments, normal/raw/byte strings, and char literals.
int skipRustNonCode(String s, int i) {
  final len = s.length;
  if (i >= len) return i;
  final cu = s.codeUnitAt(i);

  if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2F) {
    var j = i + 2;
    while (j < len && s.codeUnitAt(j) != 0x0A) {
      j++;
    }
    return j;
  }
  if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2A) {
    var depth = 1;
    var j = i + 2;
    while (j < len && depth > 0) {
      if (s.codeUnitAt(j) == 0x2F &&
          j + 1 < len &&
          s.codeUnitAt(j + 1) == 0x2A) {
        depth++;
        j += 2;
      } else if (s.codeUnitAt(j) == 0x2A &&
          j + 1 < len &&
          s.codeUnitAt(j + 1) == 0x2F) {
        depth--;
        j += 2;
      } else {
        j++;
      }
    }
    return j;
  }
  if (cu == 0x72 ||
      ((cu == 0x62 || cu == 0x63) &&
          i + 1 < len &&
          s.codeUnitAt(i + 1) == 0x72)) {
    final prevIsIdent = i > 0 && _isIdentChar(s.codeUnitAt(i - 1));
    if (!prevIsIdent) {
      var j = cu == 0x72 ? i + 1 : i + 2;
      var hashes = 0;
      while (j < len && s.codeUnitAt(j) == 0x23) {
        hashes++;
        j++;
      }
      if (j < len && s.codeUnitAt(j) == 0x22) {
        j++;
        while (j < len) {
          if (s.codeUnitAt(j) == 0x22) {
            var matched = 0;
            while (matched < hashes &&
                j + 1 + matched < len &&
                s.codeUnitAt(j + 1 + matched) == 0x23) {
              matched++;
            }
            if (matched == hashes) return j + 1 + hashes;
          }
          j++;
        }
        return len;
      }
    }
  }
  if (cu == 0x22) {
    var j = i + 1;
    while (j < len) {
      final c = s.codeUnitAt(j);
      if (c == 0x5C) {
        j += 2;
        continue;
      }
      if (c == 0x22) return j + 1;
      j++;
    }
    return len;
  }
  if (cu == 0x27 && i + 2 < len) {
    final next = s.codeUnitAt(i + 1);
    if (next == 0x5C) {
      for (var j = i + 2; j < len && j < i + 14; j++) {
        if (s.codeUnitAt(j) == 0x27) return j + 1;
        if (s.codeUnitAt(j) == 0x0A) break;
      }
    } else if (next != 0x27 && next != 0x0A && s.codeUnitAt(i + 2) == 0x27) {
      return i + 3;
    }
  }
  return i;
}

bool _isIdentChar(int cu) =>
    (cu >= 0x41 && cu <= 0x5A) ||
    (cu >= 0x61 && cu <= 0x7A) ||
    (cu >= 0x30 && cu <= 0x39) ||
    cu == 0x5F;

bool isInsideLineComment(String s, int pos) {
  final lineStart = s.lastIndexOf('\n', pos) + 1;
  return s.substring(lineStart, pos).trimLeft().startsWith('//');
}

void blankPreservingNewlines(List<int> buf, int start, int end) {
  final limit = end < buf.length ? end : buf.length;
  for (var i = start; i < limit; i++) {
    if (buf[i] != 0x0A && buf[i] != 0x0D) buf[i] = 0x20;
  }
}

/// Returns names of file-local non-test Rust helper functions whose body contains >= 1 assertion.
Set<String> collectRustAssertionHelperNames(
  String content,
  int Function(String body) countDirectAssertions,
) {
  final testNames = <String>{
    for (final b in extractRustTestBlocks(content)) b.name,
  };
  final helpers = <String>{};
  final fnRe = RegExp(
    r'(?:^|\n)[ \t]*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\b',
  );
  for (final m in fnRe.allMatches(content)) {
    final name = m.group(1)!;
    if (name == 'main' || testNames.contains(name)) continue;
    final openBrace = findNextRustTopLevelChar(
      content,
      m.end,
      0x7B,
      stopAt: 0x3B,
    );
    if (openBrace < 0) continue;
    final closeEnd = matchBalancedRust(content, openBrace, 0x7B, 0x7D);
    if (countDirectAssertions(content.substring(openBrace, closeEnd)) > 0) {
      helpers.add(name);
    }
  }
  return helpers;
}

/// Returns names of file-local Dart helper functions whose body contains >= 1 assertion.
Set<String> collectDartAssertionHelperNames(
  String content,
  int Function(String body) countDirectAssertions,
) {
  const skipNames = <String>{
    'main',
    'if',
    'for',
    'while',
    'switch',
    'catch',
    'test',
    'testWidgets',
    'group',
    'setUp',
    'tearDown',
  };
  final helpers = <String>{};
  final fnRe = RegExp(
    r'(?:^|\n)[ \t]*(?:(?:Future<[^>]+>|void|bool|int|double|String|dynamic|[A-Z][A-Za-z0-9_<>,? ]*)\s+)?([a-zA-Z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*(?:async\s*)?\{',
  );
  for (final m in fnRe.allMatches(content)) {
    final name = m.group(1)!;
    if (skipNames.contains(name)) continue;
    final openBrace = m.end - 1;
    final closeEnd = matchBalancedRust(content, openBrace, 0x7B, 0x7D);
    if (countDirectAssertions(content.substring(openBrace, closeEnd)) > 0) {
      helpers.add(name);
    }
  }
  return helpers;
}

/// Counts calls inside a test [body] to file-local assertion-bearing [helperNames].
int countAssertionHelperCalls(String body, Set<String> helperNames) {
  if (helperNames.isEmpty) return 0;
  final pattern = RegExp(
    r'\b(?:' + helperNames.map(RegExp.escape).join('|') + r')\s*\(',
  );
  return pattern.allMatches(body).length;
}
