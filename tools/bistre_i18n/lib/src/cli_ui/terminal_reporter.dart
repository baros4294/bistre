import 'diagnostic_card.dart';
import 'terminal_theme.dart';

/// Status classification for a single check row in banners, tables, and Markdown summaries.
enum CheckStatus { pass, fail, warn, skip }

/// Data record for one rendered check row and Markdown summary entry.
class CheckRowItem {
  const CheckRowItem({
    required this.status,
    required this.label,
    this.detail = '',
    this.elapsedMs,
  });

  final CheckStatus status;
  final String label;
  final String detail;
  final int? elapsedMs;
}

/// Editorial banners, check rows, bars, outlier callouts, verdict cards, and Markdown summaries.
class TerminalReporter {
  TerminalReporter(this.style);

  factory TerminalReporter.auto({bool? forceVerbose}) => TerminalReporter(
    TerminalStyle(TerminalCapabilities.detect(forceVerbose: forceVerbose)),
  );

  final TerminalStyle style;

  TerminalCapabilities get caps => style.caps;
  TerminalGlyphs get glyphs => style.glyphs;

  /// Renders a compact rounded header card with the Bistre emblem and optional context pill.
  String renderBanner(String title, {String subtitle = '', String meta = ''}) {
    final g = glyphs;
    final width = caps.width;
    final inner = width - 2;
    String border(String s) => style.paint(s, BistrePalette.border);

    final emblem = style.paint('bistre', BistrePalette.accent, bold: true);
    final titleStyled = style.paint(title, BistrePalette.text, bold: true);
    final metaStyled = meta.isEmpty
        ? ''
        : style.paint('[$meta]', BistrePalette.accentSoft);

    final top = border('${g.topLeft}${g.horizontal * inner}${g.topRight}');
    final bottom = border(
      '${g.bottomLeft}${g.horizontal * inner}${g.bottomRight}',
    );
    final leftHeader =
        '$emblem ${style.paint(g.pointer, BistrePalette.muted)} $titleStyled';
    final headerLine = _boxRow(leftHeader, metaStyled, inner, border);

    final buf = StringBuffer()
      ..writeln(top)
      ..writeln(headerLine);
    if (subtitle.isNotEmpty) {
      final sub = style.paint(
        TerminalStyle.truncatePlain(subtitle, inner - 2),
        BistrePalette.muted,
      );
      buf.writeln(_boxRow(sub, '', inner, border));
    }
    buf.write(bottom);
    return buf.toString();
  }

  /// Renders a muted section divider line.
  String renderSectionHeader(String title) {
    final g = glyphs;
    final head = '${g.horizontal * 2} $title ';
    final fillCount = caps.width - head.length;
    final tail = fillCount > 0 ? g.horizontal * fillCount : '';
    return style.paint('$head$tail', BistrePalette.muted);
  }

  /// Renders one aligned check row with status glyph, label, optional detail, and right-aligned timing.
  String renderCheckRow(
    CheckStatus status,
    String label, {
    String detail = '',
    int? elapsedMs,
    int? labelWidth,
    int slowThresholdMs = BistreLayoutTokens.slowCheckThresholdMs,
  }) {
    final glyph = _statusGlyph(status);
    final paddedLabel = labelWidth != null && label.length < labelWidth
        ? label.padRight(labelWidth)
        : label;
    final labelStyled = status == CheckStatus.fail
        ? style.paint(paddedLabel, BistrePalette.error, bold: true)
        : style.paint(paddedLabel, BistrePalette.text);
    final detailStyled = detail.isEmpty
        ? ''
        : '  ${style.paint(detail, BistrePalette.muted)}';
    final left = '  $glyph  $labelStyled$detailStyled';
    if (elapsedMs == null) return left;

    final durText = TerminalStyle.formatDuration(elapsedMs);
    final durToken = elapsedMs >= slowThresholdMs
        ? BistrePalette.warning
        : BistrePalette.muted;
    final right = style.paint(durText, durToken);
    final gap =
        caps.width -
        TerminalStyle.visibleLength(left) -
        TerminalStyle.visibleLength(right);
    final spacer = gap > 2 ? ' ' * gap : '  ';
    return '$left$spacer$right';
  }

  /// Renders a compact budget/progress gauge bar.
  String renderBar(
    double ratio, {
    int width = BistreLayoutTokens.barWidth,
    bool overBudget = false,
  }) => style.renderGaugeBar(
    ratio,
    width: width,
    fillToken: overBudget ? BistrePalette.error : BistrePalette.accent,
  );

  /// Renders a scannable mini-table of the slowest suites or steps.
  String renderSlowOutliers(
    List<(String name, int ms)> items, {
    int limit = 5,
    String title = 'Slowest suites',
  }) {
    if (items.isEmpty) return '';
    final sorted = <(String, int)>[...items]
      ..sort((a, b) => b.$2.compareTo(a.$2));
    final top = sorted.take(limit).toList();
    final buf = StringBuffer()..writeln(renderSectionHeader(title));
    final maxLabel = caps.width - 16 > 24 ? caps.width - 16 : 24;
    for (final (name, ms) in top) {
      final clipped = TerminalStyle.truncatePlain(name, maxLabel);
      final dur = TerminalStyle.formatDuration(ms);
      final durToken = ms >= BistreLayoutTokens.slowCheckThresholdMs
          ? BistrePalette.warning
          : BistrePalette.muted;
      final left =
          '  ${style.paint(glyphs.pointer, BistrePalette.muted)} ${style.paint(clipped, BistrePalette.text)}';
      final right = style.paint(dur, durToken);
      final gap =
          caps.width -
          TerminalStyle.visibleLength(left) -
          TerminalStyle.visibleLength(right);
      buf.writeln('$left${gap > 2 ? ' ' * gap : '  '}$right');
    }
    return buf.toString().trimRight();
  }

  /// Renders a framed raw output block for non-structured child command failures.
  String renderOutputFrame({
    required String title,
    required String body,
    bool isError = true,
    String reproCommand = '',
    int maxLines = 40,
  }) {
    final g = glyphs;
    final width = caps.width;
    final accent = isError ? BistrePalette.error : BistrePalette.accent;
    String border(String s) => style.paint(s, BistrePalette.border);
    final vBar = border(g.vertical);
    final pill = style.pill(title, accent);
    final head = '${border('${g.topLeft}${g.horizontal}')} $pill ';
    final fillLen = width - TerminalStyle.visibleLength(head) - 1;
    final buf = StringBuffer()
      ..writeln('$head${fillLen > 0 ? border(g.horizontal * fillLen) : ''}');

    final rawLines = body.trimRight().split('\n');
    final shown = rawLines.length > maxLines
        ? rawLines.sublist(rawLines.length - maxLines)
        : rawLines;
    if (rawLines.length > maxLines) {
      final skipped = rawLines.length - maxLines;
      buf.writeln(
        '$vBar  ${style.paint('... $skipped earlier line(s) omitted; set BISTRE_VERBOSE=1 for full output', BistrePalette.muted)}',
      );
    }
    final lineCap = width - 4 > 24 ? width - 4 : 24;
    for (final raw in shown) {
      final clipped = TerminalStyle.truncatePlain(raw.trimRight(), lineCap);
      buf.writeln('$vBar  ${style.paint(clipped, BistrePalette.text)}');
    }
    if (reproCommand.isNotEmpty) {
      buf
        ..writeln(vBar)
        ..writeln(
          '$vBar  ${style.paint('run:', BistrePalette.accent, bold: true)} '
          '${style.paint(reproCommand, BistrePalette.text)}',
        );
    }
    buf.write(border('${g.bottomLeft}${g.horizontal * (width - 2)}'));
    return buf.toString();
  }

  /// Renders a bold rounded closing verdict card (sage on pass, terracotta on fail).
  String renderVerdict({
    required bool passed,
    required String title,
    String summary = '',
    int? elapsedMs,
    String nextHint = '',
  }) {
    final g = glyphs;
    final width = caps.width;
    final inner = width - 2;
    final tone = passed ? BistrePalette.success : BistrePalette.error;
    String border(String s) => style.paint(s, tone);
    final badge = passed
        ? style.paint(g.pass, tone, bold: true)
        : style.paint(g.fail, tone, bold: true);
    final titleStyled = style.paint(title, tone, bold: true);
    final right = elapsedMs == null
        ? ''
        : style.paint(
            TerminalStyle.formatDuration(elapsedMs),
            BistrePalette.muted,
          );

    final buf = StringBuffer()
      ..writeln(border('${g.topLeft}${g.horizontal * inner}${g.topRight}'))
      ..writeln(_boxRow('$badge  $titleStyled', right, inner, border));
    if (summary.isNotEmpty) {
      for (final line in wrapWords(summary, inner - 2)) {
        buf.writeln(
          _boxRow(style.paint(line, BistrePalette.text), '', inner, border),
        );
      }
    }
    if (nextHint.isNotEmpty) {
      final hint =
          '${style.paint('next:', BistrePalette.accentSoft, bold: true)} '
          '${style.paint(nextHint, BistrePalette.muted)}';
      buf.writeln(_boxRow(hint, '', inner, border));
    }
    buf.write(border('${g.bottomLeft}${g.horizontal * inner}${g.bottomRight}'));
    return buf.toString();
  }

  /// Generates clean GitHub-Flavored ASCII Markdown for `--summary-file <path>`.
  String renderSummaryMarkdown({
    required String title,
    required bool passed,
    List<CheckRowItem> rows = const <CheckRowItem>[],
    List<DiagnosticCardData> violations = const <DiagnosticCardData>[],
    List<(String name, int ms)> slowOutliers = const <(String, int)>[],
    String reproCommand = '',
  }) {
    final statusWord = passed ? 'PASS' : 'FAIL';
    final buf = StringBuffer()
      ..writeln('## $title - $statusWord')
      ..writeln();
    if (rows.isNotEmpty) {
      buf
        ..writeln('| Status | Check | Detail | Duration |')
        ..writeln('|---|---|---|---|');
      for (final r in rows) {
        final st = switch (r.status) {
          CheckStatus.pass => 'PASS',
          CheckStatus.fail => 'FAIL',
          CheckStatus.warn => 'WARN',
          CheckStatus.skip => 'SKIP',
        };
        final dur = r.elapsedMs == null
            ? '-'
            : TerminalStyle.formatDuration(r.elapsedMs!);
        final detail = r.detail.isEmpty ? '-' : _escapeMdCell(r.detail);
        buf.writeln('| $st | ${_escapeMdCell(r.label)} | $detail | $dur |');
      }
      buf.writeln();
    }
    if (violations.isNotEmpty) {
      buf
        ..writeln('### Violations (${violations.length})')
        ..writeln();
      for (final v in violations) {
        final loc = v.locationLabel.isEmpty ? '' : '`${v.locationLabel}` ';
        final fix = v.fixHint.isEmpty ? '' : ' Fix: ${v.fixHint}';
        buf.writeln('- **[${v.rule}]** $loc${v.message}$fix');
      }
      buf.writeln();
    }
    if (slowOutliers.isNotEmpty) {
      final sorted = <(String, int)>[...slowOutliers]
        ..sort((a, b) => b.$2.compareTo(a.$2));
      buf
        ..writeln('### Slowest Suites')
        ..writeln()
        ..writeln('| Suite | Duration |')
        ..writeln('|---|---|');
      for (final (name, ms) in sorted.take(5)) {
        buf.writeln(
          '| `${_escapeMdCell(name)}` | ${TerminalStyle.formatDuration(ms)} |',
        );
      }
      buf.writeln();
    }
    if (reproCommand.isNotEmpty) {
      buf
        ..writeln('### Local Repro')
        ..writeln()
        ..writeln('```sh')
        ..writeln(reproCommand)
        ..writeln('```');
    }
    return '${buf.toString().trimRight()}\n';
  }

  String _statusGlyph(CheckStatus status) => switch (status) {
    CheckStatus.pass => style.paint(
      glyphs.pass,
      BistrePalette.success,
      bold: true,
    ),
    CheckStatus.fail => style.paint(
      glyphs.fail,
      BistrePalette.error,
      bold: true,
    ),
    CheckStatus.warn => style.paint(
      glyphs.warn,
      BistrePalette.warning,
      bold: true,
    ),
    CheckStatus.skip => style.paint(glyphs.skip, BistrePalette.muted),
  };

  String _boxRow(
    String left,
    String right,
    int innerWidth,
    String Function(String) paintBorder,
  ) {
    final leftLen = TerminalStyle.visibleLength(left);
    final rightLen = TerminalStyle.visibleLength(right);
    final contentWidth = innerWidth - 2;
    final gap = contentWidth - leftLen - rightLen;
    final middle = right.isEmpty
        ? ' ' * (gap > 0 ? gap : 0)
        : (gap > 0 ? ' ' * gap : ' ');
    final v = paintBorder(glyphs.vertical);
    return '$v $left$middle$right $v';
  }

  static String _escapeMdCell(String value) =>
      value.replaceAll('|', r'\|').replaceAll('\n', ' ');
}
