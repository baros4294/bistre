import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const int _kMinProdSloc = 30;
const int _kMaxProdSloc = 450;

const List<String> _kFolioControllerFiles = <String>[
  'folio_controller.dart',
  'branch_compare_controller.dart',
  'history_window_controller.dart',
  'folio_diagnostics_controller.dart',
];

int _countProdSloc(String source) {
  var count = 0;
  for (final raw in source.split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('//')) continue;
    count++;
  }
  return count;
}

Directory _controllerDir() {
  const rel = 'lib/features/shell/controller';
  final direct = Directory(rel);
  if (direct.existsSync()) return direct;
  return Directory('apps/bistre_app/$rel');
}

void main() {
  test('folio controller family stays within 30..=450 prod SLOC', () {
    final dir = _controllerDir();
    expect(dir.existsSync(), isTrue, reason: 'controller dir must exist');
    for (final name in _kFolioControllerFiles) {
      final file = File('${dir.path}/$name');
      expect(file.existsSync(), isTrue, reason: '$name must exist');
      final content = file.readAsStringSync();
      final sloc = _countProdSloc(content);
      expect(
        sloc,
        inInclusiveRange(_kMinProdSloc, _kMaxProdSloc),
        reason:
            '$name has $sloc prod SLOC (budget $_kMinProdSloc..=$_kMaxProdSloc)',
      );
      expect(
        content.contains('\u2014'),
        isFalse,
        reason: '$name must not contain em dashes',
      );
    }
  });
}
