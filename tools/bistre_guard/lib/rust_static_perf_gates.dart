import 'dart:io';

import 'generated_files.dart';
import 'source_scanner.dart';
import 'static_gates.dart' show readCachedRustProd, readCachedTextOrNull;

export 'source_scanner.dart'
    show
        RustTestBlock,
        extractRustTestBlocks,
        hasNestedCfgAttrBypass,
        stripRustCfgTestBlocks;

/// Static anti-perf-slop rules for production Rust crates (active ahead of 2E -> Perf-3A):
/// - `Regex::new` / `RegexBuilder::new` outside `LazyLock` / `OnceLock` / `compile_static_regex!`
/// - `WITHOUT ROWID` on `CREATE TABLE` with `TEXT` or `BLOB` columns
/// - Blocking `std::fs::`, `Connection::open*`, or `Command::new(...).output/status()` inside `async fn`
/// - `reqwest::Client::new` / `Client::builder` / `ClientBuilder::new` outside `http_clients.rs`
/// - Untracked `#[allow(clippy::...)]` attributes without an explicit tracking issue tag
void checkRustStaticPerfSlop(
  Directory root,
  List<String> files,
  List<String> errors, {
  Map<String, int>? legacyAllowlist,
}) {
  final regexCtorRe = RegExp(r'\b(?:regex::)?Regex(?:Builder)?::new\s*\(');
  final reqwestCtorRe = RegExp(
    r'\breqwest::(?:Client::(?:new|builder)|ClientBuilder::new)\s*\(',
  );
  final asyncFnRe = RegExp(r'\basync\s+(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)');
  final blockingInAsyncRe = RegExp(
    r'\bstd::fs::[A-Za-z0-9_]+'
    r'|\b(?:rusqlite::)?Connection::open(?:_with_flags|_in_memory)?\s*\('
    r'|\b(?:std::process::)?Command::new\s*\([^;\n]*\)\s*\.\s*(?:output|status)\s*\(',
  );
  final allowClippyRe = RegExp(
    r'#!?\[\s*allow\s*\([^\]\n]*clippy::[a-z0-9_]+[^\]\n]*\)',
  );
  final trackingTagRe = RegExp(
    r'(?:#\d+|tracking:|issue[:\s#]|ADR-\d{4}|A-\d{3})',
  );

  final rawHits = <String, List<String>>{};
  void record(String rel, String rule, String message) {
    rawHits.putIfAbsent('$rel::$rule', () => <String>[]).add(message);
  }

  for (final rel in files) {
    if (!rel.startsWith('crates/') ||
        !rel.endsWith('.rs') ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    if (rel.contains('/tests/') ||
        rel.endsWith('_tests.rs') ||
        rel.endsWith('/tests.rs')) {
      continue;
    }
    final raw = readCachedTextOrNull(root, rel);
    if (raw == null) continue;
    final hasRegex = raw.contains('Regex');
    final hasRowid = raw.contains('ROWID') || raw.contains('rowid');
    final hasAsync = raw.contains('async ');
    final hasReqwest = raw.contains('reqwest::');
    final hasAllow = raw.contains('clippy::');
    if (!hasRegex && !hasRowid && !hasAsync && !hasReqwest && !hasAllow) {
      continue;
    }
    final prod = readCachedRustProd(root, rel);

    // 1. Regex::new outside LazyLock / OnceLock / compile_static_regex! macro.
    if (hasRegex) {
      final prodNoLazy = _maskLazyAndMacroBlocks(prod);
      for (final m in regexCtorRe.allMatches(prodNoLazy)) {
        if (isInsideLineComment(prodNoLazy, m.start)) continue;
        final line =
            '\n'.allMatches(prodNoLazy.substring(0, m.start)).length + 1;
        record(
          rel,
          'rust-regex-outside-lazylock',
          '[rust-regex-outside-lazylock] $rel:$line calls `${m.group(0)}` outside LazyLock/OnceLock.',
        );
      }
    }

    // 2. WITHOUT ROWID on CREATE TABLE with TEXT/BLOB.
    if (hasRowid && prod.toUpperCase().contains('WITHOUT ROWID')) {
      final upper = prod.toUpperCase();
      for (final m in RegExp(
        r'CREATE\s+TABLE[\s\S]{0,1200}?WITHOUT\s+ROWID',
      ).allMatches(upper)) {
        if (RegExp(r'\b(?:TEXT|BLOB)\b').hasMatch(m.group(0)!)) {
          final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
          record(
            rel,
            'rust-sqlite-without-rowid',
            '[rust-sqlite-without-rowid] $rel:$line defines a WITHOUT ROWID table with TEXT/BLOB columns.',
          );
        }
      }
    }

    // 3. Blocking std::fs / Connection::open / Command::output inside async fn.
    if (hasAsync &&
        (prod.contains('std::fs::') ||
            prod.contains('Connection::open') ||
            prod.contains('Command::new'))) {
      for (final m in asyncFnRe.allMatches(prod)) {
        if (isInsideLineComment(prod, m.start)) continue;
        final openBrace = findNextRustTopLevelChar(
          prod,
          m.end,
          0x7B,
          stopAt: 0x3B,
        );
        if (openBrace < 0) continue;
        final closeEnd = matchBalancedRust(prod, openBrace, 0x7B, 0x7D);
        final body = _maskSpawnBlockingCalls(
          prod.substring(openBrace, closeEnd),
        );
        for (final bm in blockingInAsyncRe.allMatches(body)) {
          if (isInsideLineComment(body, bm.start)) continue;
          final absPos = openBrace + bm.start;
          final line = '\n'.allMatches(prod.substring(0, absPos)).length + 1;
          record(
            rel,
            'rust-async-blocking',
            '[rust-async-blocking] $rel:$line calls blocking `${bm.group(0)}` inside `async fn ${m.group(1)}`.',
          );
        }
      }
    }

    // 4. reqwest::Client::new / builder outside shared HTTP pool.
    if (hasReqwest &&
        rel != 'crates/bistre-core/src/platform/http_clients.rs') {
      for (final m in reqwestCtorRe.allMatches(prod)) {
        if (isInsideLineComment(prod, m.start)) continue;
        final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
        record(
          rel,
          'rust-reqwest-client',
          '[rust-reqwest-client] $rel:$line constructs a reqwest client outside `http_clients.rs`.',
        );
      }
    }

    // 5. Untracked #[allow(clippy::...)] in non-generated files (excluding frb_generated mod decl).
    final allowScan = rel == 'crates/bistre-ffi/src/lib.rs'
        ? prod.replaceFirst(
            RegExp(r'#\[allow\([^\]]*\)\]\s*pub\s+mod\s+frb_generated;'),
            'pub mod frb_generated;',
          )
        : prod;
    for (final m in allowClippyRe.allMatches(allowScan)) {
      if (isInsideLineComment(allowScan, m.start)) continue;
      final attr = m.group(0)!;
      if (!trackingTagRe.hasMatch(attr)) {
        final line =
            '\n'.allMatches(allowScan.substring(0, m.start)).length + 1;
        record(
          rel,
          'rust-lint-bypass',
          '[rust-lint-bypass] $rel:$line adds `$attr` without an explicit tracking issue tag (prefer fixing or `#[expect(..., reason = "...")]`).',
        );
      }
    }
  }

  for (final entry in rawHits.entries) {
    final cap = legacyAllowlist?[entry.key] ?? 0;
    if (entry.value.length > cap) {
      errors.addAll(entry.value.skip(cap));
    }
  }
}

String _maskLazyAndMacroBlocks(String src) {
  final out = List<int>.from(src.codeUnits);
  final patterns = <RegExp>[
    RegExp(r'\bstatic\s+[A-Za-z0-9_]+\s*:\s*[^=]*\b(?:LazyLock|OnceLock)\b'),
    RegExp(r'\bmacro_rules!\s+compile_static_regex\b'),
    RegExp(r'\.(?:get_or_init|get_or_try_init)\s*\('),
  ];
  for (final pat in patterns) {
    for (final m in pat.allMatches(src)) {
      if (pat.pattern.contains('get_or')) {
        final openParen = src.indexOf('(', m.start);
        if (openParen >= 0) {
          blankPreservingNewlines(
            out,
            m.start,
            matchBalancedRust(src, openParen, 0x28, 0x29),
          );
        }
      } else {
        blankPreservingNewlines(
          out,
          m.start,
          findAnnotatedRustItemEnd(src, m.start),
        );
      }
    }
  }
  return String.fromCharCodes(out);
}

String _maskSpawnBlockingCalls(String body) {
  final out = List<int>.from(body.codeUnits);
  final re = RegExp(r'\b(?:spawn_blocking|run_blocking|off_worker)\s*\(');
  for (final m in re.allMatches(body)) {
    final openParen = body.indexOf('(', m.start);
    if (openParen < 0) continue;
    blankPreservingNewlines(
      out,
      m.start,
      matchBalancedRust(body, openParen, 0x28, 0x29),
    );
  }
  return String.fromCharCodes(out);
}

/// Bans casting `rusqlite::ErrorCode` discriminants to `i32`/`c_int` or passing `ErrorCode::*`
/// into `ffi::Error::new(...)` (silent cast trap: `ErrorCode::DiskFull as i32 == 11 == SQLITE_CORRUPT`).
void checkRustSqliteErrorCodeCast(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final castRe = RegExp(
    r'\bErrorCode::[A-Za-z0-9_]+\s+as\s+(?:i32|c_int|std::os::raw::c_int|core::ffi::c_int)\b',
  );
  final ffiNewRe = RegExp(
    r'\bffi::Error::new\s*\([^)]{0,200}\bErrorCode::',
    dotAll: true,
  );
  for (final rel in files) {
    if (!rel.startsWith('crates/') ||
        !rel.endsWith('.rs') ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    final file = File('${root.path}/$rel');
    if (!file.existsSync()) continue;
    final src = file.readAsStringSync();
    final hitLines = <int>{};
    for (final pattern in <RegExp>[castRe, ffiNewRe]) {
      for (final m in pattern.allMatches(src)) {
        if (isInsideLineComment(src, m.start)) continue;
        final line = '\n'.allMatches(src.substring(0, m.start)).length + 1;
        if (hitLines.add(line)) {
          errors.add(
            '[rust-sqlite-errorcode-cast] $rel:$line casts `rusqlite::ErrorCode` to an integer or passes it to `ffi::Error::new(...)`; use `rusqlite::ffi::SQLITE_*` constants instead.',
          );
        }
      }
    }
  }
}
