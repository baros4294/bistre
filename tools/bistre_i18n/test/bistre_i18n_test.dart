import 'dart:io';

import 'package:bistre_i18n/bistre_i18n.dart';
import 'package:test/test.dart';

Directory _repoRoot() => Directory('../../l10n/catalog').existsSync()
    ? Directory('../..')
    : Directory('.');

void main() {
  test('repository catalogs, Rust DiagnosticKey parity, and generated assets pass all checks', () {
    final root = _repoRoot();
    final result = validateCatalogDirectory(
      Directory('${root.path}/l10n/catalog'),
      rustProtocolFile: File('${root.path}/crates/bistre-protocol/src/lib.rs'),
      dartOutFile: File(
        '${root.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart',
      ),
      assetOutDir: Directory('${root.path}/apps/bistre_app/assets/l10n'),
    );
    expect(result.isValid, isTrue, reason: result.errors.join('\n'));
  });

  test('validator rejects unbalanced ICU braces, placeholder type mismatches, and missing Rust keys', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_test_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "demo.hello": {
      "message": "Hello {name}",
      "context": "Greeting label",
      "tone": "calm_editorial",
      "max_chars": 20,
      "placeholders": {
        "name": { "type": "string", "example": "Ada" }
      }
    }
  }
}
''');
    File('${tmp.path}/fr.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "fr",
  "direction": "ltr",
  "entries": {
    "demo.hello": {
      "message": "Bonjour {name",
      "context": "Greeting label",
      "tone": "calm_editorial",
      "max_chars": 20,
      "placeholders": {
        "name": { "type": "int", "example": "1" }
      }
    }
  }
}
''');
    File('${tmp.path}/de.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "de",
  "direction": "ltr",
  "entries": {
    "demo.hello": {
      "message": "Hallo {name}",
      "context": "Greeting label",
      "tone": "calm_editorial",
      "max_chars": 20,
      "placeholders": {
        "name": { "type": "int", "example": "1" }
      }
    }
  }
}
''');
    final fakeRust = File('${tmp.path}/protocol.rs')
      ..writeAsStringSync('#[serde(rename = "diag.missing.key")]');

    final res = validateCatalogDirectory(tmp, rustProtocolFile: fakeRust);
    expect(res.isValid, isFalse);
    final joined = res.errors.join('\n');
    expect(joined, contains('unclosed opening brace'));
    expect(joined, contains('type mismatch'));
    expect(joined, contains('diag.missing.key'));
  });

  test('banned UI words and glossary terms are rejected', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_words_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "demo.a": { "message": "Open Folio", "context": "Button label", "tone": "concise_action", "max_chars": 20, "placeholders": {} },
    "demo.b": { "message": "API endpoint", "context": "Field label", "tone": "calm_editorial", "max_chars": 20, "placeholders": {} },
    "demo.c": { "message": "Server URL", "context": "Field label", "tone": "calm_editorial", "max_chars": 20, "placeholders": {} }
  }
}
''');
    final result = validateCatalogDirectory(tmp);
    final joined = result.errors.join('\n');
    expect(joined, contains('[en][demo.a] uses the banned UI word "Folio"'));
    expect(joined, contains('[en][demo.b] uses "endpoint"'));
    expect(joined, isNot(contains('demo.c')));
  });

  test('expanded plain-word glossary rejects jargon and ignores ICU placeholder names', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_glossary_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "jargon.protocol": { "message": "Protocol & auth", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.wire": { "message": "Choose wire dialect", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.reasoning": { "message": "Signed reasoning", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.sqlite": { "message": "Offline SQLite storage", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.schema": { "message": "Schema v{schema}", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": { "schema": { "type": "int", "example": "1" } } },
    "jargon.daemon": { "message": "Background daemon", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.stdio": { "message": "Stdio transport", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.http": { "message": "Streamable HTTP", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.run_cmd": { "message": "Needs RUN_COMMAND", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.glob": { "message": "Glob", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.grep": { "message": "Grep", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "jargon.prefill": { "message": "Reply prefill omitted", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "plain.storage": { "message": "Storage format v{schema}", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": { "schema": { "type": "int", "example": "1" } } }
  }
}
''');
    final result = validateCatalogDirectory(tmp);
    final joined = result.errors.join('\n');
    for (final expected in const <String>[
      '[en][jargon.protocol] uses "protocol"',
      '[en][jargon.wire] uses "wire dialect"',
      '[en][jargon.reasoning] uses "reasoning"',
      '[en][jargon.sqlite] uses "sqlite"',
      '[en][jargon.schema] uses "schema"',
      '[en][jargon.daemon] uses "daemon"',
      '[en][jargon.stdio] uses "stdio"',
      '[en][jargon.http] uses "streamable http"',
      '[en][jargon.run_cmd] uses "run_command"',
      '[en][jargon.glob] uses "glob"',
      '[en][jargon.grep] uses "grep"',
      '[en][jargon.prefill] uses "prefill"',
    ]) {
      expect(joined, contains(expected));
    }
    expect(joined, isNot(contains('plain.storage')));
  });

  test('orphaned diag.* keys with no Rust DiagnosticKey are rejected', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_orphan_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "diag.ok": { "message": "OK", "context": "Status", "tone": "diagnostic", "max_chars": 20, "placeholders": {} },
    "diag.orphan.dead": { "message": "Dead key", "context": "Status", "tone": "diagnostic", "max_chars": 20, "placeholders": {} }
  }
}
''');
    final fakeRust = File('${tmp.path}/protocol.rs')
      ..writeAsStringSync('#[serde(rename = "diag.ok")]');
    final res = validateCatalogDirectory(tmp, rustProtocolFile: fakeRust);
    expect(res.isValid, isFalse);
    expect(
      res.errors.join('\n'),
      contains('Orphaned diagnostic key "diag.orphan.dead"'),
    );
  });

  test('glossary rejects subagent, fork, mount, backoff, cache, utility, and compact terms', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_new_terms_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "t.subagent": { "message": "Subagent transcript", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "t.subagents": { "message": "Subagents", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "t.fork": { "message": "Fork this chat", "context": "Label", "tone": "concise_action", "max_chars": 40, "placeholders": {} },
    "t.mount": { "message": "Mount folder", "context": "Label", "tone": "concise_action", "max_chars": 40, "placeholders": {} },
    "t.backoff": { "message": "Exponential backoff", "context": "Label", "tone": "diagnostic", "max_chars": 40, "placeholders": {} },
    "t.cache_read": { "message": "Cache read tokens", "context": "Label", "tone": "diagnostic", "max_chars": 40, "placeholders": {} },
    "t.cache_write": { "message": "Cache write tokens", "context": "Label", "tone": "diagnostic", "max_chars": 40, "placeholders": {} },
    "t.utility": { "message": "Utility requests", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} },
    "t.compact": { "message": "Compact now", "context": "Label", "tone": "concise_action", "max_chars": 40, "placeholders": {} }
  }
}
''');
    final joined = validateCatalogDirectory(tmp).errors.join('\n');
    for (final expected in const <String>[
      '[en][t.subagent] uses "subagent"',
      '[en][t.subagents] uses "subagents"',
      '[en][t.fork] uses "fork"',
      '[en][t.mount] uses "mount"',
      '[en][t.backoff] uses "backoff"',
      '[en][t.cache_read] uses "cache read"',
      '[en][t.cache_write] uses "cache write"',
      '[en][t.utility] uses "utility requests"',
      '[en][t.compact] uses "compact"',
    ]) {
      expect(joined, contains(expected));
    }
  });

  test('glossary rejects leaked English jargon in non-English catalogs', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_non_en_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "demo.helper": { "message": "Helper status", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} }
  }
}
''');
    File('${tmp.path}/ar.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "ar",
  "direction": "rtl",
  "entries": {
    "demo.helper": { "message": "حالة Subagent", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} }
  }
}
''');
    File('${tmp.path}/vi.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "vi",
  "direction": "ltr",
  "entries": {
    "demo.helper": { "message": "Trạng thái endpoint", "context": "Label", "tone": "calm_editorial", "max_chars": 40, "placeholders": {} }
  }
}
''');
    final res = validateCatalogDirectory(tmp);
    expect(res.isValid, isFalse);
    final joined = res.errors.join('\n');
    expect(joined, contains('[ar][demo.helper] uses "subagent"'));
    expect(joined, contains('[vi][demo.helper] uses "endpoint"'));
  });

  test('Arabic CLDR plural validation requires all six categories and accepts exact =0/=1/=2', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_i18n_ar_plural_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/en.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "en",
  "direction": "ltr",
  "entries": {
    "p.incomplete": { "message": "{n, plural, one{1 item} other{{n} items}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } },
    "p.full": { "message": "{n, plural, one{1 item} other{{n} items}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } },
    "p.exact": { "message": "{n, plural, one{1 item} other{{n} items}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } }
  }
}
''');
    File('${tmp.path}/ar.bistre-l10n.json').writeAsStringSync('''
{
  "locale": "ar",
  "direction": "rtl",
  "entries": {
    "p.incomplete": { "message": "{n, plural, one{عنصر واحد} other{{n} عناصر}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } },
    "p.full": { "message": "{n, plural, zero{لا عناصر} one{عنصر واحد} two{عنصران} few{{n} عناصر} many{{n} عنصرًا} other{{n} عنصر}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } },
    "p.exact": { "message": "{n, plural, =0{0 عناصر} =1{عنصر واحد} =2{عنصران} few{{n} عناصر} many{{n} عنصرًا} other{{n} عنصر}}", "context": "Count", "tone": "diagnostic", "max_chars": 60, "placeholders": { "n": { "type": "int", "example": "3" } } }
  }
}
''');
    final res = validateCatalogDirectory(tmp);
    expect(res.isValid, isFalse);
    final joined = res.errors.join('\n');
    expect(
      joined,
      contains(
        '[ar][p.incomplete] Arabic plural for "{n}" missing CLDR categories: zero, two, few, many',
      ),
    );
    expect(joined, isNot(contains('p.full')));
    expect(joined, isNot(contains('p.exact')));
  });
}
