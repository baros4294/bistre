import 'dart:io';

import 'package:bistre_guard/dead_code_audit.dart';
import 'package:test/test.dart';

void main() {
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
