import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';

final Map<String, _CodeHighlightStyles> _codeStyleCache = {};
const int _kMaxCodeStyleCacheEntries = 32;
BistreThemeData? _lastStyleTheme;
String? _lastStyleSyntaxOverride;
String _lastStyleCacheKey = '';
_CodeHighlightStyles? _lastStyleEntry;

/// Hard UTF-16 byte budget for cached syntax-highlighted code spans (`1 MiB`).
const int kMaxCodeSpanCacheBytes = 1024 * 1024;
const int _kMaxCodeSpanCacheEntries = 512;

typedef _CodeSpanKey = (String styleKey, String lang, String source);

final Map<_CodeSpanKey, ({TextSpan span, int bytes})> _codeSpanCache =
    <_CodeSpanKey, ({TextSpan span, int bytes})>{};
int _codeSpanCacheBytes = 0;

/// Clears cached syntax highlight styles and spans on system memory pressure.
void clearSyntaxHighlightCaches() {
  _codeStyleCache.clear();
  _codeSpanCache.clear();
  _codeSpanCacheBytes = 0;
  _lastStyleTheme = null;
  _lastStyleSyntaxOverride = null;
  _lastStyleCacheKey = '';
  _lastStyleEntry = null;
}

@visibleForTesting
int get debugCodeSpanCacheBytes => _codeSpanCacheBytes;

@visibleForTesting
int get debugCodeSpanCacheEntries => _codeSpanCache.length;

int _lastHighlightWorkSteps = 0;

/// Deterministic character-scan work count from the most recent tokenization pass.
@visibleForTesting
int get debugLastHighlightWorkSteps => _lastHighlightWorkSteps;

final class _CodeHighlightStyles {
  _CodeHighlightStyles(BistreSyntaxPalette palette, BistreTypographyConfig typo)
    : base = BistreTypography.codeBlock(palette.base, config: typo),
      comment = BistreTypography.codeBlock(
        palette.comment,
        config: typo,
      ).copyWith(fontStyle: FontStyle.italic),
      string = BistreTypography.codeBlock(palette.string, config: typo),
      keyword = BistreTypography.codeBlock(
        palette.keyword,
        config: typo,
      ).copyWith(fontWeight: FontWeight.w500),
      typeOrNumber = BistreTypography.codeBlock(
        palette.typeOrNumber,
        config: typo,
      ),
      function = BistreTypography.codeBlock(palette.function, config: typo);

  final TextStyle base, comment, string, keyword, typeOrNumber, function;
}

({String cacheKey, _CodeHighlightStyles styles}) _resolveCodeHighlightStyles(
  BistreThemeData theme, {
  String? syntaxThemeIdOverride,
}) {
  if (identical(theme, _lastStyleTheme) &&
      syntaxThemeIdOverride == _lastStyleSyntaxOverride &&
      _lastStyleEntry != null) {
    return (cacheKey: _lastStyleCacheKey, styles: _lastStyleEntry!);
  }
  final override = syntaxThemeIdOverride ?? '';
  final rawPalette = BistreSyntaxPalette.forId(
    override.isNotEmpty ? override : theme.effectiveSyntaxThemeId,
    isDark: theme.isDark,
  );
  final surface = override.isNotEmpty
      ? rawPalette.background
      : theme.codeCardSurface;
  final minRatio = theme.reducedEffects ? 7.0 : 4.5;
  final cacheKey =
      '${rawPalette.id}:${surface.toARGB32().toRadixString(16)}:'
      '${theme.reducedEffects ? 'hc' : 'std'}:'
      '${theme.typography.monoFontFamily}:${theme.typography.baseFontSizePx}';
  final styles = _codeStyleCache.putIfAbsent(cacheKey, () {
    if (_codeStyleCache.length >= _kMaxCodeStyleCacheEntries) {
      _codeStyleCache.remove(_codeStyleCache.keys.first);
    }
    return _CodeHighlightStyles(
      rawPalette.resolvedOn(surface, minRatio: minRatio),
      theme.typography,
    );
  });
  _lastStyleTheme = theme;
  _lastStyleSyntaxOverride = syntaxThemeIdOverride;
  _lastStyleCacheKey = cacheKey;
  _lastStyleEntry = styles;
  return (cacheKey: cacheKey, styles: styles);
}

/// Resolves the base monospace code style for plain unhighlighted partial lines during streaming.
TextStyle resolveCodeBaseStyle(BistreThemeData theme) =>
    _resolveCodeHighlightStyles(theme).styles.base;

/// Zero-dependency syntax highlighter using WCAG-verified `BistreSyntaxPalette` themes.
/// Preserves every source character verbatim so text selection and `toPlainText()` stay exact.
TextSpan highlightCodeSpans(
  String source,
  BistreThemeData theme, {
  String? syntaxThemeIdOverride,
  String language = '',
  bool cacheResult = true,
}) {
  final (:cacheKey, :styles) = _resolveCodeHighlightStyles(
    theme,
    syntaxThemeIdOverride: syntaxThemeIdOverride,
  );

  final lang = language.trim().toLowerCase();
  final spanCacheKey = cacheResult ? (cacheKey, lang, source) : null;
  if (spanCacheKey != null) {
    final cachedEntry = _codeSpanCache.remove(spanCacheKey);
    if (cachedEntry != null) {
      _codeSpanCache[spanCacheKey] = cachedEntry;
      return cachedEntry.span;
    }
  }

  final spans = _tokenizeCode(
    source,
    styles,
    hashComments: _usesHashComments(lang),
    dashComments: _usesDashComments(lang),
  );
  final result = TextSpan(style: styles.base, children: spans);
  final sourceBytes = source.length * 2;
  if (spanCacheKey != null && sourceBytes <= kMaxCodeSpanCacheBytes) {
    while (_codeSpanCache.isNotEmpty &&
        (_codeSpanCache.length >= _kMaxCodeSpanCacheEntries ||
            _codeSpanCacheBytes + sourceBytes > kMaxCodeSpanCacheBytes)) {
      final oldestKey = _codeSpanCache.keys.first;
      final evicted = _codeSpanCache.remove(oldestKey);
      if (evicted != null) _codeSpanCacheBytes -= evicted.bytes;
    }
    _codeSpanCache[spanCacheKey] = (span: result, bytes: sourceBytes);
    _codeSpanCacheBytes += sourceBytes;
  }
  return result;
}

List<InlineSpan> _tokenizeCode(
  String source,
  _CodeHighlightStyles styles, {
  required bool hashComments,
  required bool dashComments,
}) {
  final spans = <InlineSpan>[];
  final len = source.length;
  var plainStart = 0;
  var i = 0;
  var steps = 0;
  var noBlockCommentClose = false;
  var noDoubleQuoteClose = false;
  var noSingleQuoteClose = false;

  void emitStyled(int start, int end, TextStyle style) {
    if (start > plainStart) {
      spans.add(TextSpan(text: source.substring(plainStart, start)));
    }
    spans.add(TextSpan(text: source.substring(start, end), style: style));
    plainStart = end;
  }

  while (i < len) {
    steps++;
    final cu = source.codeUnitAt(i);
    if ((cu == 0x2F &&
            !dashComments &&
            i + 1 < len &&
            source.codeUnitAt(i + 1) == 0x2F) ||
        (cu == 0x23 && hashComments) ||
        (cu == 0x2D &&
            dashComments &&
            i + 1 < len &&
            source.codeUnitAt(i + 1) == 0x2D)) {
      final end = _scanToNewline(source, i + (cu == 0x23 ? 1 : 2));
      steps += end - i;
      emitStyled(i, end, styles.comment);
      i = end;
      continue;
    }
    if (cu == 0x2F && i + 1 < len && source.codeUnitAt(i + 1) == 0x2A) {
      final close = noBlockCommentClose ? -1 : source.indexOf('*/', i + 2);
      final end = close < 0 ? len : close + 2;
      if (!noBlockCommentClose) steps += end - (i + 2);
      if (close < 0) noBlockCommentClose = true;
      emitStyled(i, end, styles.comment);
      i = end;
      continue;
    } else if (cu == 0x22 || cu == 0x27) {
      final unclosedKnown = cu == 0x22
          ? noDoubleQuoteClose
          : noSingleQuoteClose;
      if (!unclosedKnown) {
        final (end, scanned) = _scanQuotedString(source, i, cu);
        steps += scanned;
        if (end > i) {
          emitStyled(i, end, styles.string);
          i = end;
          continue;
        }
        if (cu == 0x22) {
          noDoubleQuoteClose = true;
        } else {
          noSingleQuoteClose = true;
        }
      }
    } else if (_isDigit(cu)) {
      final end = _scanNumber(source, i);
      steps += end - i;
      emitStyled(i, end, styles.typeOrNumber);
      i = end;
      continue;
    } else if (_isIdentStart(cu)) {
      final end = _scanIdent(source, i);
      steps += end - i;
      final identStyle = _classifyIdentStyle(source, i, end, cu, styles);
      if (identStyle != null) {
        emitStyled(i, end, identStyle);
      }
      i = end;
      continue;
    }
    i++;
  }

  if (plainStart < len) {
    spans.add(TextSpan(text: source.substring(plainStart)));
  }
  _lastHighlightWorkSteps = steps;
  return spans;
}

int _scanToNewline(String s, int i) {
  final nl = s.indexOf('\n', i);
  return nl < 0 ? s.length : nl;
}

(int, int) _scanQuotedString(String s, int start, int quote) {
  var i = start + 1;
  var scanned = 0;
  while (i < s.length) {
    scanned++;
    final cu = s.codeUnitAt(i);
    if (cu == 0x5C && i + 1 < s.length) {
      i += 2;
      continue;
    }
    if (cu == quote) return (i + 1, scanned);
    i++;
  }
  return (start, scanned);
}

int _scanNumber(String s, int start) {
  var i = start;
  if (s.codeUnitAt(i) == 0x30 &&
      i + 1 < s.length &&
      (s.codeUnitAt(i + 1) == 0x78 || s.codeUnitAt(i + 1) == 0x58)) {
    i += 2;
    while (i < s.length && _isHex(s.codeUnitAt(i))) {
      i++;
    }
    return i;
  }
  while (i < s.length && _isDigit(s.codeUnitAt(i))) {
    i++;
  }
  if (i + 1 < s.length &&
      s.codeUnitAt(i) == 0x2E &&
      _isDigit(s.codeUnitAt(i + 1))) {
    i++;
    while (i < s.length && _isDigit(s.codeUnitAt(i))) {
      i++;
    }
  }
  return i;
}

int _scanIdent(String s, int start) {
  var i = start + 1;
  while (i < s.length && _isIdentPart(s.codeUnitAt(i))) {
    i++;
  }
  return i;
}

bool _isDigit(int cu) => cu >= 0x30 && cu <= 0x39;
bool _isHex(int cu) =>
    _isDigit(cu) || (cu >= 0x41 && cu <= 0x46) || (cu >= 0x61 && cu <= 0x66);
bool _isIdentStart(int cu) =>
    (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A) || cu == 0x5F;
bool _isIdentPart(int cu) => _isIdentStart(cu) || _isDigit(cu);

bool _usesHashComments(String lang) =>
    lang.isEmpty || _kHashCommentLanguages.contains(lang);

bool _usesDashComments(String lang) =>
    lang == 'sql' || lang == 'lua' || lang == 'haskell' || lang == 'hs';

final Set<String> _kHashCommentLanguages =
    'py python sh bash zsh shell yaml yml toml rb ruby perl pl r dockerfile '
            'makefile make cmake ini conf powershell ps1 pwsh nix elixir ex coffee'
        .split(' ')
        .toSet();

final Set<String> _codeKeywords =
    'pub fn let mut const static struct enum impl trait match if else for while '
            'loop return async await use mod where class final void var import '
            'export from def function type interface true false null None self '
            'this super PRAGMA SELECT FROM WHERE INSERT UPDATE DELETE'
        .split(' ')
        .toSet();

TextStyle? _classifyIdentStyle(
  String s,
  int start,
  int end,
  int first,
  _CodeHighlightStyles styles,
) {
  final len = end - start;
  if (first >= 0x41 && first <= 0x5A) {
    return len >= 4 &&
            len <= 6 &&
            _codeKeywords.contains(s.substring(start, end))
        ? styles.keyword
        : styles.typeOrNumber;
  }
  if (first != 0x5F && len >= 2 && len <= 9) {
    final t = s.substring(start, end);
    if (_codeKeywords.contains(t)) return styles.keyword;
    if (_lowerTypes.contains(t)) return styles.typeOrNumber;
  }
  return _isFunctionCallFollow(s, end) ? styles.function : null;
}

bool _isFunctionCallFollow(String s, int index) {
  var i = index;
  while (i < s.length && s.codeUnitAt(i) == 0x20) {
    i++;
  }
  return i < s.length && (s.codeUnitAt(i) == 0x28 || s.codeUnitAt(i) == 0x21);
}

final Set<String> _lowerTypes = 'i32 i64 u32 u64 usize bool str'
    .split(' ')
    .toSet();
