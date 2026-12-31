/// Core diagnostic metadata and violation types for standalone AOT `bistre_lints`.
final class BistreLintCode {
  const BistreLintCode(
    this.name,
    this.message, {
    required this.correctionMessage,
  });

  final String name;
  final String message;
  final String correctionMessage;
}

/// Single diagnostic violation located at a 1-based line and column.
final class LintViolation {
  const LintViolation({
    required this.filePath,
    required this.line,
    required this.column,
    required this.code,
  });

  final String filePath;
  final int line;
  final int column;
  final BistreLintCode code;

  String format() =>
      '$filePath:$line:$column [${code.name}] ${code.message} ${code.correctionMessage}';

  static int compare(LintViolation a, LintViolation b) {
    final fileCmp = a.filePath.compareTo(b.filePath);
    if (fileCmp != 0) return fileCmp;
    final lineCmp = a.line.compareTo(b.line);
    if (lineCmp != 0) return lineCmp;
    final colCmp = a.column.compareTo(b.column);
    if (colCmp != 0) return colCmp;
    return a.code.name.compareTo(b.code.name);
  }
}
