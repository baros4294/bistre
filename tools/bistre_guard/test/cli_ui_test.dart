import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/runner/cli_runner.dart';
import 'package:bistre_guard/runner/flutter_test_parser.dart';
import 'package:bistre_i18n/cli_ui.dart';
import 'package:test/test.dart';

Directory _repoRoot() =>
    File('../../AGENTS.md').existsSync() ? Directory('../..') : Directory('.');

Directory _tmpRepo(Map<String, String> files) {
  final root = Directory.systemTemp.createTempSync('bistre_cli_ui_test_');
  addTearDown(() => root.deleteSync(recursive: true));
  for (final e in files.entries) {
    File('${root.path}/${e.key}')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(e.value);
  }
  return root;
}

void main() {
  test(
    'tokens.json matches BistrePalette, TerminalGlyphs, and layout caps 1:1',
    () {
      final tokensFile = File('${_repoRoot().path}/tools/cli_ui/tokens.json');
      expect(tokensFile.existsSync(), isTrue);
      final raw = tokensFile.readAsStringSync();
      expect(raw.runes.any((r) => r >= 0x2600), isFalse);

      final doc = jsonDecode(raw) as Map<String, dynamic>;
      final palette = doc['palette'] as Map<String, dynamic>;
      expect(palette.keys.toSet(), BistrePalette.all.keys.toSet());
      for (final entry in BistrePalette.all.entries) {
        final tokenJson = palette[entry.key] as Map<String, dynamic>;
        final rgb = (tokenJson['rgb'] as List<dynamic>).cast<int>();
        expect(tokenJson['hex'], entry.value.hex);
        expect(rgb, <int>[entry.value.r, entry.value.g, entry.value.b]);
        expect(tokenJson['ansi16'], entry.value.ansi16);
      }

      final glyphs = doc['glyphs'] as Map<String, dynamic>;
      expect(glyphs['unicode'], TerminalGlyphs.unicode.toMap());
      expect(glyphs['ascii'], TerminalGlyphs.ascii.toMap());

      final layout = doc['layout'] as Map<String, dynamic>;
      expect(layout['defaultWidth'], BistreLayoutTokens.defaultWidth);
      expect(layout['minCardWidth'], BistreLayoutTokens.minCardWidth);
      expect(layout['maxCardWidth'], BistreLayoutTokens.maxCardWidth);
      expect(
        layout['snippetContextLines'],
        BistreLayoutTokens.snippetContextLines,
      );
      expect(
        layout['defaultMaxViolations'],
        BistreLayoutTokens.defaultMaxViolations,
      );
      expect(
        layout['slowCheckThresholdMs'],
        BistreLayoutTokens.slowCheckThresholdMs,
      );
      expect(layout['barWidth'], BistreLayoutTokens.barWidth);
    },
  );

  test('TerminalCapabilities degrades cleanly across truecolor, ansi16, NO_COLOR, ASCII, and CI', () {
    final tc = TerminalCapabilities.detect(
      env: const <String, String>{
        'COLORTERM': 'truecolor',
        'LANG': 'en_US.UTF-8',
      },
      hasTerminal: true,
      terminalColumns: 84,
      isWindows: false,
    );
    expect(tc.colorMode, ColorMode.truecolor);
    expect(tc.glyphMode, GlyphMode.unicode);
    expect(tc.hyperlinks, isTrue);
    expect(tc.width, 84);

    final ansi16 = TerminalCapabilities.detect(
      env: const <String, String>{
        'TERM': 'xterm-256color',
        'LANG': 'en_US.UTF-8',
      },
      hasTerminal: true,
      terminalColumns: 80,
      isWindows: false,
    );
    expect(ansi16.colorMode, ColorMode.ansi16);
    expect(ansi16.glyphMode, GlyphMode.unicode);

    // NO_COLOR overrides FORCE_COLOR and disables hyperlinks and unicode chrome.
    final noColor = TerminalCapabilities.detect(
      env: const <String, String>{
        'NO_COLOR': '1',
        'FORCE_COLOR': '1',
        'COLORTERM': 'truecolor',
      },
      hasTerminal: true,
      isWindows: false,
    );
    expect(noColor.colorMode, ColorMode.none);
    expect(noColor.glyphMode, GlyphMode.ascii);
    expect(noColor.hyperlinks, isFalse);

    final ci = TerminalCapabilities.detect(
      env: const <String, String>{'CI': 'true', 'WT_SESSION': 'abc'},
      hasTerminal: true,
      isWindows: true,
    );
    expect(ci.colorMode, ColorMode.truecolor);
    expect(ci.hyperlinks, isFalse);

    final asciiForced = TerminalCapabilities.detect(
      env: const <String, String>{'BISTRE_ASCII': '1', 'WT_SESSION': 'abc'},
      hasTerminal: true,
      isWindows: true,
    );
    expect(asciiForced.glyphMode, GlyphMode.ascii);

    final nonUtf8 = TerminalCapabilities.detect(
      env: const <String, String>{'LANG': 'C', 'COLORTERM': 'truecolor'},
      hasTerminal: true,
      isWindows: false,
    );
    expect(nonUtf8.glyphMode, GlyphMode.ascii);
  });

  test('renderDiagnosticCard frames 2..3 line snippets, caret underline, OSC-8 links, and plain fallback', () {
    final repo = _tmpRepo(<String, String>{
      'crates/bistre-core/src/demo.rs': '''
fn setup() {}
fn broken() { let _x = bad_call(); }
fn cleanup() {}
''',
    });
    const card = DiagnosticCardData(
      rule: 'error-silencing',
      file: 'crates/bistre-core/src/demo.rs',
      line: 2,
      column: 24,
      message: 'Discards a meaningful Result without logging.',
      fixHint: 'Propagate with `?` or log a typed DiagnosticKey.',
      reproCommand: 'just guard',
    );

    final richStyle = TerminalStyle(
      const TerminalCapabilities(
        colorMode: ColorMode.truecolor,
        glyphMode: GlyphMode.unicode,
        hyperlinks: true,
        isTty: true,
        verbose: false,
        width: 78,
      ),
    );
    final rich = renderDiagnosticCard(card, richStyle, repoRoot: repo);
    expect(rich, contains('\x1b]8;;file:///'));
    expect(rich, contains('\x1b[1;38;2;217;107;82m[error-silencing]'));
    final plainFromRich = TerminalStyle.stripAnsi(rich);
    expect(plainFromRich, contains('1 \u2502 fn setup() {}'));
    expect(
      plainFromRich,
      contains('2 \u2502 fn broken() { let _x = bad_call(); }'),
    );
    expect(plainFromRich, contains('3 \u2502 fn cleanup() {}'));
    expect(plainFromRich, contains('^^^^^^^^'));
    expect(plainFromRich, contains('fix: Propagate with'));
    expect(plainFromRich, contains('run: just guard'));

    final plainStyle = TerminalStyle(
      const TerminalCapabilities(
        colorMode: ColorMode.none,
        glyphMode: GlyphMode.ascii,
        hyperlinks: false,
        isTty: false,
        verbose: false,
        width: 78,
      ),
    );
    final plain = renderDiagnosticCard(card, plainStyle, repoRoot: repo);
    expect(plain, isNot(contains('\x1b[')));
    expect(plain, isNot(contains('\x1b]8;;')));
    expect(
      plain,
      contains('+- [error-silencing] crates/bistre-core/src/demo.rs:2:24'),
    );
    expect(plain, contains('2 | fn broken() { let _x = bad_call(); }'));
  });

  test('formatGithubAnnotation escapes percent and newlines and omits absent locations', () {
    const full = DiagnosticCardData(
      rule: 'lint-bypass',
      file: 'crates/bistre-core/src/a.rs',
      line: 14,
      column: 3,
      message: 'Dropped 100% of errors\nnext line\rcarriage',
      fixHint: 'Handle errors explicitly.',
    );
    final ann = formatGithubAnnotation(full);
    expect(
      ann,
      '::error file=crates/bistre-core/src/a.rs,line=14,col=3,title=lint-bypass::'
      'Dropped 100%25 of errors%0Anext line%0Dcarriage Fix: Handle errors explicitly.',
    );

    const warnOnly = DiagnosticCardData(
      rule: 'storage',
      severity: 'warning',
      message: 'Cache over budget',
    );
    expect(
      formatGithubAnnotation(warnOnly),
      '::warning title=storage::Cache over budget',
    );
  });

  test('TerminalReporter formats durations, bars, banners, verdicts, outliers, and Markdown summaries', () {
    expect(TerminalStyle.formatDuration(42), '42ms');
    expect(TerminalStyle.formatDuration(1240), '1.24s');
    expect(TerminalStyle.formatDuration(74000), '1m 14s');

    final reporter = TerminalReporter(
      TerminalStyle(
        const TerminalCapabilities(
          colorMode: ColorMode.none,
          glyphMode: GlyphMode.ascii,
          hyperlinks: false,
          isTty: false,
          verbose: false,
          width: 72,
        ),
      ),
    );
    final banner = reporter.renderBanner('check-fast', meta: 'fast');
    expect(banner, contains('bistre > check-fast'));
    expect(banner, contains('[fast]'));

    final row = reporter.renderCheckRow(
      CheckStatus.pass,
      'guard',
      detail: 'clean',
      elapsedMs: 420,
    );
    expect(row, contains('[ok]'));
    expect(row, contains('420ms'));
    expect(reporter.renderBar(0.5, width: 8), '####----');

    final verdict = reporter.renderVerdict(
      passed: true,
      title: 'all checks passed',
      elapsedMs: 1250,
    );
    expect(verdict, contains('[ok]  all checks passed'));
    expect(verdict, contains('1.25s'));

    final md = reporter.renderSummaryMarkdown(
      title: 'Bistre CI',
      passed: false,
      rows: const <CheckRowItem>[
        CheckRowItem(
          status: CheckStatus.fail,
          label: 'guard',
          detail: '1 violation',
          elapsedMs: 310,
        ),
      ],
      violations: const <DiagnosticCardData>[
        DiagnosticCardData(
          rule: 'policy-lock',
          file: 'justfile',
          line: 1,
          message: 'SHA-256 mismatch',
          fixHint: 'Rehash in TTY.',
        ),
      ],
      slowOutliers: const <(String, int)>[
        ('chat/slow_test.dart', 4200),
        ('chat/fast_test.dart', 600),
      ],
      reproCommand: 'just guard',
    );
    expect(md, contains('## Bistre CI - FAIL'));
    expect(md, contains('| FAIL | guard | 1 violation | 310ms |'));
    expect(md, contains('**[policy-lock]** `justfile:1`'));
    expect(md, contains('| `chat/slow_test.dart` | 4.20s |'));
    expect(md, contains('just guard'));
  });

  test('FlutterJsonStreamParser and tool diagnostics extract failures, snippets, and slow outliers', () {
    final repo = _tmpRepo(<String, String>{
      'apps/bistre_app/test/chat/sample_test.dart': '''
void main() {
  test('fails cleanly', () {
    expect(1, 2);
  });
}
''',
    });
    final parser = FlutterJsonStreamParser();
    final events = <String>[
      jsonEncode(<String, Object?>{
        'type': 'suite',
        'suite': <String, Object?>{
          'id': 0,
          'path': 'test/shards/shard_1_test.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'group',
        'group': <String, Object?>{
          'id': 1,
          'suiteID': 0,
          'name': 'chat/sample_test.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 100,
        'test': <String, Object?>{
          'id': 10,
          'suiteID': 0,
          'name': 'chat/sample_test.dart passes',
          'groupIDs': <int>[1],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 500,
        'testID': 10,
        'result': 'success',
        'skipped': false,
        'hidden': false,
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 500,
        'test': <String, Object?>{
          'id': 11,
          'suiteID': 0,
          'name': 'chat/sample_test.dart fails cleanly',
          'groupIDs': <int>[1],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'error',
        'testID': 11,
        'error': 'Expected: <2>\n  Actual: <1>',
        'stackTrace': 'test/chat/sample_test.dart:3:5  main.<fn>',
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 1400,
        'testID': 11,
        'result': 'failure',
        'skipped': false,
        'hidden': false,
      }),
    ];
    for (final line in events) {
      expect(parser.addLine(line), isTrue);
    }
    final summary = parser.finish();
    expect(summary.passedCount, 1);
    expect(summary.failedCount, 1);
    expect(summary.shardCount, 1);
    expect(summary.suiteDurationsMs['chat/sample_test.dart'], 1300);
    expect(summary.failures, hasLength(1));
    expect(
      summary.failures.single.file,
      'apps/bistre_app/test/chat/sample_test.dart',
    );
    expect(summary.failures.single.line, 3);
    expect(
      summary.failures.single.reproCommand,
      'flutter test test/chat/sample_test.dart',
    );

    final reporter = TerminalReporter(
      TerminalStyle(
        const TerminalCapabilities(
          colorMode: ColorMode.none,
          glyphMode: GlyphMode.ascii,
          hyperlinks: false,
          isTty: false,
          verbose: false,
          width: 78,
        ),
      ),
    );
    final rendered = renderFlutterTestReport(
      summary,
      reporter,
      repoRoot: repo,
      elapsedMs: 1400,
    );
    expect(rendered, contains('3 |     expect(1, 2);'));
    expect(rendered, contains('run: flutter test test/chat/sample_test.dart'));
  });

  test('parseToolDiagnostics extracts dart analyze and rustc diagnostics into cards', () {
    const analyzerOut =
        '  error \u2022 Unused local variable \u2022 lib/foo.dart:12:9 \u2022 unused_local_variable\n'
        'error[E0308]: mismatched types\n'
        '  --> crates/bistre-core/src/lib.rs:42:7\n';
    final parsed = parseToolDiagnostics(
      analyzerOut,
      reproCommand: 'just lint-dart',
    );
    expect(parsed, hasLength(2));
    expect(parsed[0].rule, 'unused_local_variable');
    expect(parsed[0].file, 'lib/foo.dart');
    expect(parsed[0].line, 12);
    expect(parsed[0].column, 9);
    expect(parsed[1].rule, 'E0308');
    expect(parsed[1].file, 'crates/bistre-core/src/lib.rs');
    expect(parsed[1].line, 42);
    expect(
      extractStepSuccessDetail(
        'advisories ok\nbans ok\nlicenses ok\nsources ok\n',
      ),
      'advisories, bans, licenses & sources clean',
    );
    expect(
      extractStepSuccessDetail(
        'Summary [  39.483s] 719 tests run: 719 passed, 0 skipped\n',
      ),
      '719 passed, 0 skipped',
    );
    expect(
      extractStepSuccessDetail('test result: ok. 4 passed; 0 failed;\n'),
      '4 doc tests passed',
    );
  });
}
