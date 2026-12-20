import 'dart:io';

import 'terminal_theme.dart';

/// Structured diagnostic input rendered into an editorial failure card or GitHub annotation.
class DiagnosticCardData {
  const DiagnosticCardData({
    required this.rule,
    required this.message,
    this.severity = 'error',
    this.file = '',
    this.line = 0,
    this.column = 0,
    this.fixHint = '',
    this.reproCommand = '',
    this.sourceLines,
  });

  final String rule;
  final String severity;
  final String file;
  final int line;
  final int column;
  final String message;
  final String fixHint;
  final String reproCommand;
  final List<String>? sourceLines;

  String get locationLabel {
    if (file.isEmpty) return '';
    if (line > 0 && column > 0) return '$file:$line:$column';
    if (line > 0) return '$file:$line';
    return file;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'rule': rule,
    'severity': severity,
    'file': file,
    'line': line,
    'column': column,
    'message': message,
    'fix_hint': fixHint,
    if (reproCommand.isNotEmpty) 'repro': reproCommand,
  };
}

/// Renders one Ariadne/Biome-inspired diagnostic card with optional 2..3 line code frame.
String renderDiagnosticCard(
  DiagnosticCardData data,
  TerminalStyle style, {
  Directory? repoRoot,
  int contextLines = BistreLayoutTokens.snippetContextLines,
}) {
  final g = style.glyphs;
  final width = style.caps.width;
  final accent = _severityToken(data.severity);
  String border(String s) => style.paint(s, BistrePalette.border);
  final vBar = border(g.vertical);

  final locLabel = data.locationLabel;
  final displayLoc = _formatLocation(locLabel, data.file, style, repoRoot);
  final rulePill = style.pill(data.rule.isEmpty ? 'error' : data.rule, accent);
  final headerCore = displayLoc.isEmpty
      ? '${border('${g.topLeft}${g.horizontal}')} $rulePill '
      : '${border('${g.topLeft}${g.horizontal}')} $rulePill $displayLoc ';
  final remainingTop = width - TerminalStyle.visibleLength(headerCore);
  final topFill = remainingTop > 1
      ? border(g.horizontal * (remainingTop - 1))
      : '';

  final buf = StringBuffer()..writeln('$headerCore$topFill');

  final bodyWidth = width - 4 > 24 ? width - 4 : 24;
  for (final wrapped in wrapWords(data.message, bodyWidth)) {
    buf.writeln('$vBar  ${style.paint(wrapped, BistrePalette.text)}');
  }

  final lines = _resolveSourceLines(data, repoRoot);
  if (lines != null && data.line > 0 && data.line <= lines.length) {
    buf.writeln(vBar);
    _writeCodeFrame(
      buf,
      lines: lines,
      targetLine: data.line,
      column: data.column,
      contextLines: contextLines,
      width: width,
      accent: accent,
      style: style,
      vBar: vBar,
    );
  }

  if (data.fixHint.isNotEmpty || data.reproCommand.isNotEmpty) {
    buf.writeln(vBar);
  }
  if (data.fixHint.isNotEmpty) {
    final prefix = style.paint('fix:', BistrePalette.accentSoft, bold: true);
    final hintLines = wrapWords(data.fixHint, bodyWidth - 5);
    for (var i = 0; i < hintLines.length; i++) {
      final lead = i == 0 ? '$prefix ' : '     ';
      buf.writeln(
        '$vBar  $lead${style.paint(hintLines[i], BistrePalette.muted)}',
      );
    }
  }
  if (data.reproCommand.isNotEmpty) {
    final prefix = style.paint('run:', BistrePalette.accent, bold: true);
    buf.writeln(
      '$vBar  $prefix ${style.paint(data.reproCommand, BistrePalette.text)}',
    );
  }

  final bottomLen = width > 2 ? width - 2 : 1;
  buf.write(border('${g.bottomLeft}${g.horizontal * bottomLen}'));
  return buf.toString();
}

/// Formats one GitHub Actions workflow annotation (`::error file=...,line=...,title=...::...`).
String formatGithubAnnotation(DiagnosticCardData data) {
  final level = switch (data.severity.toLowerCase()) {
    'warning' || 'warn' => 'warning',
    'notice' || 'info' => 'notice',
    _ => 'error',
  };
  final props = <String>[
    if (data.file.isNotEmpty) 'file=${_escapeGhProperty(data.file)}',
    if (data.line > 0) 'line=${data.line}',
    if (data.column > 0) 'col=${data.column}',
    if (data.rule.isNotEmpty) 'title=${_escapeGhProperty(data.rule)}',
  ];
  final body = data.fixHint.isEmpty || data.message.contains('Fix:')
      ? data.message
      : '${data.message} Fix: ${data.fixHint}';
  final propStr = props.isEmpty ? '' : ' ${props.join(',')}';
  return '::$level$propStr::${_escapeGhData(body)}';
}

/// Word-wraps plain text cleanly to [maxWidth] columns while preserving explicit newlines.
List<String> wrapWords(String text, int maxWidth) {
  final cap = maxWidth < 16 ? 16 : maxWidth;
  final out = <String>[];
  for (final paragraph in text.split('\n')) {
    final trimmed = paragraph.trimRight();
    if (trimmed.isEmpty) {
      out.add('');
      continue;
    }
    final words = trimmed.split(RegExp(r'\s+'));
    final line = StringBuffer();
    for (final word in words) {
      if (word.isEmpty) continue;
      if (line.isEmpty) {
        line.write(word);
      } else if (line.length + 1 + word.length <= cap) {
        line
          ..write(' ')
          ..write(word);
      } else {
        out.add(line.toString());
        line
          ..clear()
          ..write(word);
      }
    }
    if (line.isNotEmpty) out.add(line.toString());
  }
  return out.isEmpty ? <String>[''] : out;
}

PaletteToken _severityToken(String severity) =>
    switch (severity.toLowerCase()) {
      'warning' || 'warn' => BistrePalette.warning,
      'notice' || 'info' => BistrePalette.accent,
      _ => BistrePalette.error,
    };

String _formatLocation(
  String locLabel,
  String file,
  TerminalStyle style,
  Directory? repoRoot,
) {
  if (locLabel.isEmpty) return '';
  final absPath = _resolveAbsPath(file, repoRoot);
  final linked = absPath != null ? style.fileLink(locLabel, absPath) : locLabel;
  return style.paint(linked, BistrePalette.accentSoft);
}

String? _resolveAbsPath(String file, Directory? repoRoot) {
  if (file.isEmpty) return null;
  final f = File(file);
  if (f.isAbsolute) return f.path;
  if (repoRoot == null) return null;
  return '${repoRoot.absolute.path}/$file';
}

List<String>? _resolveSourceLines(
  DiagnosticCardData data,
  Directory? repoRoot,
) {
  if (data.sourceLines != null) return data.sourceLines;
  final absPath = _resolveAbsPath(data.file, repoRoot);
  if (absPath == null) return null;
  final file = File(absPath);
  if (!file.existsSync()) return null;
  try {
    return file.readAsLinesSync();
  } on FileSystemException {
    // Unreadable or binary file: omit the code frame and keep the textual diagnosis.
    return null;
  }
}

void _writeCodeFrame(
  StringBuffer buf, {
  required List<String> lines,
  required int targetLine,
  required int column,
  required int contextLines,
  required int width,
  required PaletteToken accent,
  required TerminalStyle style,
  required String vBar,
}) {
  final g = style.glyphs;
  final start = targetLine - contextLines < 1 ? 1 : targetLine - contextLines;
  final end = targetLine + contextLines > lines.length
      ? lines.length
      : targetLine + contextLines;
  final gutterDigits = end.toString().length < 3 ? 3 : end.toString().length;
  final codeCap = width - gutterDigits - 8 < 24 ? 24 : width - gutterDigits - 8;
  final innerSep = style.paint(g.vertical, BistrePalette.border);

  for (var n = start; n <= end; n++) {
    final raw = lines[n - 1].replaceAll('\t', '  ').trimRight();
    final clipped = TerminalStyle.truncatePlain(raw, codeCap);
    final numStr = n.toString().padLeft(gutterDigits);
    if (n == targetLine) {
      final numStyled = style.paint(numStr, accent, bold: true);
      final codeStyled = style.paint(clipped, BistrePalette.text);
      buf.writeln('$vBar  $numStyled $innerSep $codeStyled');
      final (caretStart, caretLen) = _computeCaretSpan(clipped, column);
      final blankGutter = ' ' * gutterDigits;
      final carets = style.paint(g.caret * caretLen, accent, bold: true);
      buf.writeln('$vBar  $blankGutter $innerSep ${' ' * caretStart}$carets');
    } else {
      final numStyled = style.paint(numStr, BistrePalette.muted);
      final codeStyled = style.paint(clipped, BistrePalette.muted);
      buf.writeln('$vBar  $numStyled $innerSep $codeStyled');
    }
  }
}

(int start, int length) _computeCaretSpan(String displayLine, int column) {
  if (displayLine.isEmpty) return (0, 1);
  if (column > 0) {
    final maxIdx = displayLine.length - 1;
    final start = (column - 1).clamp(0, maxIdx);
    var end = start + 1;
    while (end < displayLine.length &&
        end - start < 24 &&
        !_isDelimiterChar(displayLine.codeUnitAt(end))) {
      end++;
    }
    return (start, end - start);
  }
  var start = 0;
  while (start < displayLine.length && displayLine.codeUnitAt(start) == 0x20) {
    start++;
  }
  if (start >= displayLine.length) return (0, 1);
  final rawSpan = displayLine.trimRight().length - start;
  final span = rawSpan > 56 ? 56 : rawSpan;
  return (start, span < 1 ? 1 : span);
}

bool _isDelimiterChar(int cu) =>
    cu == 0x20 ||
    cu == 0x28 ||
    cu == 0x29 ||
    cu == 0x2C ||
    cu == 0x3B ||
    cu == 0x7B ||
    cu == 0x7D;

String _escapeGhData(String value) => value
    .replaceAll('%', '%25')
    .replaceAll('\r', '%0D')
    .replaceAll('\n', '%0A');

String _escapeGhProperty(String value) =>
    _escapeGhData(value).replaceAll(':', '%3A').replaceAll(',', '%2C');
