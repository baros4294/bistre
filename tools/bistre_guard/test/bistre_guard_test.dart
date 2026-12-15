import 'dart:io';

import 'package:bistre_guard/bistre_guard.dart';
import 'package:bistre_guard/dead_code_audit.dart';
import 'package:test/test.dart';

Directory _repoRoot() =>
    File('../../AGENTS.md').existsSync() ? Directory('../..') : Directory('.');

void main() {
  test(
    'repository passes all mechanical code, doc, version, and CI guards',
    () {
      final result = runRepoGuards(_repoRoot());
      expect(result.isValid, isTrue, reason: result.errors.join('\n'));
    },
  );

  test('guards catch broken markdown links, unpinned CI actions, and template injection', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_guard_test_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    File('${tmp.path}/AGENTS.md')
        .writeAsStringSync('# AGENTS\nSee [broken](docs/missing.md).\n');
    Directory('${tmp.path}/.github/workflows').createSync(recursive: true);
    File('${tmp.path}/.github/workflows/bad.yml').writeAsStringSync('''
name: Bad
on: push
permissions:
  contents: write
jobs:
  build:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - run: echo "\${{ github.ref_name }}"
''');

    final linkErrors = <String>[];
    checkMarkdownLinks(tmp, linkErrors);
    expect(linkErrors.join('\n'), contains('broken relative link'));

    final ciErrors = <String>[];
    checkWorkflowSecurity(tmp, ciErrors);
    final ciJoined = ciErrors.join('\n');
    expect(ciJoined, contains('write permissions at workflow root'));
    expect(ciJoined, contains('unpinned action'));
    expect(ciJoined, contains('missing `timeout-minutes:`'));
    expect(ciJoined, contains('interpolates GitHub expression inside `run:`'));
    expect(ciJoined, contains('Missing .github/dependabot.yml'));
  });

  test('guards catch single-line write-all permissions, Rust expect bypasses, and Dart dead-code ignores', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_guard_strict_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    Directory('${tmp.path}/.github/workflows').createSync(recursive: true);
    File('${tmp.path}/.github/workflows/w.yml').writeAsStringSync('''
name: W
on: push
permissions: write-all
concurrency:
  group: w
jobs:
  j:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    steps:
      - run: echo ok
''');
    Directory('${tmp.path}/crates/bistre-core/src').createSync(recursive: true);
    File('${tmp.path}/crates/bistre-core/src/a.rs').writeAsStringSync('''
#[expect(dead_code, reason = "leftover")]
fn orphan() {}
#[expect(unsafe_code, reason = "not in allowlist")]
fn bad_unsafe() {}
''');
    Directory('${tmp.path}/apps/bistre_app/lib').createSync(recursive: true);
    File('${tmp.path}/apps/bistre_app/lib/a.dart')
        .writeAsStringSync('// ignore: dead_code\nvoid f() {}\n');
    File(
        '${tmp.path}/apps/bistre_app/lib/design/primitives/ink_primitives.dart',
      )
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        canonicalInkPrimitives
            .map((c) => 'class $c extends StatelessWidget {}')
            .join('\n'),
      );

    final ciErrors = <String>[];
    checkWorkflowSecurity(tmp, ciErrors);
    expect(
      ciErrors.join('\n'),
      contains('grants write permissions at workflow root'),
    );

    final hygieneErrors = <String>[];
    checkCodeHygiene(tmp, hygieneErrors);
    final joined = hygieneErrors.join('\n');
    expect(joined, contains('forbidden Rust safety or dead-code lint'));
    expect(joined, contains('outside the audited unsafe shim allowlist'));
    expect(
      joined,
      contains('mandatory bistre_* or safety/dead-code Dart analyzer rule'),
    );
  });

  test('dead-code audit detects unused public Rust items and unused L10nKey entries', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_dead_code_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    Directory('${tmp.path}/crates/bistre-core/src').createSync(recursive: true);
    File('${tmp.path}/crates/bistre-core/src/lib.rs').writeAsStringSync('''
pub fn used_fn() {}
pub fn orphan_fn() {}
fn caller() { used_fn(); }
''');
    Directory('${tmp.path}/apps/bistre_app/lib/l10n')
        .createSync(recursive: true);
    File('${tmp.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart')
        .writeAsStringSync('''
enum L10nKey {
  usedKey('app.used'),
  orphanKey('app.orphan'),
  diagOk('diag.ok');
}
''');
    File('${tmp.path}/apps/bistre_app/lib/app.dart')
        .writeAsStringSync('const k = L10nKey.usedKey;\n');

    final dead = scanDeadPublicSymbols(tmp);
    final names = dead.map((d) => d.name).toList();
    expect(names, contains('orphan_fn'));
    expect(names, contains('app.orphan'));
    expect(names, isNot(contains('used_fn')));
    expect(names, isNot(contains('app.used')));
    expect(names, isNot(contains('diag.ok')));
  });
}
