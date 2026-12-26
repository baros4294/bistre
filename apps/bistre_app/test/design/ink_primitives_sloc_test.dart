import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const int _kMinProdSloc = 30;
const int _kMaxProdSloc = 450;
const Set<String> _kBarrelFiles = <String>{'ink_primitives.dart'};

int _countProdSloc(String source) {
  var count = 0;
  for (final raw in source.split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('//')) continue;
    count++;
  }
  return count;
}

Directory _primitivesDir() {
  const rel = 'lib/design/primitives';
  final direct = Directory(rel);
  if (direct.existsSync()) return direct;
  return Directory('apps/bistre_app/$rel');
}

void main() {
  test('every design primitive file stays within SLOC and hygiene budgets', () {
    final dir = _primitivesDir();
    expect(dir.existsSync(), isTrue, reason: 'primitives dir must exist');
    expect(
      File('${dir.path}/ink_primitive_painters.dart').existsSync(),
      isFalse,
      reason: 'monolithic ink_primitive_painters.dart must stay deleted',
    );
    final dartFiles =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(dartFiles, isNotEmpty);

    final violations = <String>[];
    for (final file in dartFiles) {
      final name = file.uri.pathSegments.last;
      final content = file.readAsStringSync();
      final sloc = _countProdSloc(content);
      if (sloc > _kMaxProdSloc) {
        violations.add('$name has $sloc prod SLOC (max $_kMaxProdSloc)');
      }
      if (!_kBarrelFiles.contains(name) && sloc < _kMinProdSloc) {
        violations.add('$name has $sloc prod SLOC (min $_kMinProdSloc)');
      }
      if (content.contains('\u2014')) {
        violations.add('$name contains an em dash');
      }
      if (content.contains('package:flutter/material.dart') ||
          content.contains('package:flutter/cupertino.dart')) {
        violations.add('$name imports forbidden Material/Cupertino package');
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });
}
