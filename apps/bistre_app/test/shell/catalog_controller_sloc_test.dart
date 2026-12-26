import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const int _kMinProdSloc = 30;
const int _kMaxProdSloc = 450;

const List<String> _kCatalogControllerFiles = <String>[
  'provider_catalog_controller.dart',
  'model_catalog_controller.dart',
  'assistant_catalog_controller.dart',
  'library_controller.dart',
  'mcp_controller.dart',
  'memory_cron_controller.dart',
  'ota_storage_controller.dart',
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
  test('catalog controller family replaces monolith within 30..=450 prod SLOC', () {
    final dir = _controllerDir();
    expect(dir.existsSync(), isTrue, reason: 'controller dir must exist');
    expect(
      File('${dir.path}/catalog_controller.dart').existsSync(),
      isFalse,
      reason: 'monolithic catalog_controller.dart must stay deleted',
    );
    for (final name in _kCatalogControllerFiles) {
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
