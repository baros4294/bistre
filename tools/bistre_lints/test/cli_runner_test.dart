import 'dart:io';

import 'package:bistre_lints/bistre_lints.dart';
import 'package:test/test.dart';

void main() {
  test(
    'allBistreLintRules registers unique bistre_ rules with doc pointers',
    () {
      expect(allBistreLintRules, isNotEmpty);
      final names = allBistreLintRules.map((c) => c.name).toSet();
      expect(names, hasLength(allBistreLintRules.length));
      expect(names.every((n) => n.startsWith('bistre_')), isTrue);
      for (final rule in allBistreLintRules) {
        expect(
          rule.message,
          contains(': '),
          reason: '${rule.name} message must use <Failure>: <Cause>. format',
        );
        expect(
          rule.correctionMessage,
          contains('(see '),
          reason:
              '${rule.name} correctionMessage must cite canonical owning doc',
        );
      }
    },
  );

  test(
    '2-pass ValueNotifier scan catches non-notifier field names across files',
    () async {
      final tmp = Directory.systemTemp.createTempSync('bistre_lints_2pass_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final libDir = Directory('${tmp.path}/apps/bistre_app/lib/features/demo')
        ..createSync(recursive: true);
      File('${libDir.path}/state.dart').writeAsStringSync('''
class CustomFlag extends ValueNotifier<bool> {
  CustomFlag(super.value);
}

class DemoController {
  final CustomFlag ready = CustomFlag(false);
  final ValueNotifier<int> feedRevision = ValueNotifier<int>(0);
  final _highlight = ValueNotifier<String>('');
  final AnimationController _ctrl = AnimationController();

  Future<void> badLocal(Future<void> work) async {
    await work;
    _highlight.value = 'active';
    _ctrl.value = 1.0;
  }

  Future<void> goodLocal(Future<void> work, bool _disposed) async {
    await work;
    if (_disposed) return;
    _highlight.value = 'safe';
  }
}
''');
      File('${libDir.path}/consumer.dart').writeAsStringSync('''
class DemoConsumer {
  Future<void> unguardedCrossFile(Future<void> work, dynamic ctrl) async {
    await work;
    ctrl.ready.value = true;
    ctrl.feedRevision.value = 1;
  }

  Future<void> guardedCrossFile(
    Future<void> work,
    dynamic ctrl,
    bool mounted,
  ) async {
    await work;
    if (!mounted) return;
    ctrl.ready.value = true;
  }
}
''');

      final violations = await runBistreLintsOnPaths(<String>[tmp.path]);
      expect(violations, hasLength(3));
      expect(
        violations.every(
          (v) => v.code.name == 'bistre_require_mounted_before_notifier_write',
        ),
        isTrue,
      );
      expect(
        violations.map((v) => '${v.filePath}:${v.line}').toList(),
        <String>[
          'apps/bistre_app/lib/features/demo/consumer.dart:4',
          'apps/bistre_app/lib/features/demo/consumer.dart:5',
          'apps/bistre_app/lib/features/demo/state.dart:13',
        ],
      );
    },
  );

  test('CLI runner formats violations, skips generated files, enforces scopes', () async {
    final tmp = Directory.systemTemp.createTempSync('bistre_lints_cli_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final appLib = Directory('${tmp.path}/apps/bistre_app/lib')
      ..createSync(recursive: true);
    final l10nDir = Directory('${appLib.path}/l10n')..createSync();
    final testDir = Directory('${tmp.path}/apps/bistre_app/test')
      ..createSync(recursive: true);

    // Generated file must be ignored even if it contains patterns.
    File('${l10nDir.path}/l10n_keys.g.dart').writeAsStringSync('''
import 'package:flutter/material.dart';
''');
    // App lib violation: forbidden Material import + non-directional Alignment.
    File('${appLib.path}/bad_widget.dart').writeAsStringSync('''
import 'package:flutter/material.dart';
final a = Alignment.topLeft;
''');
    // Test file: UI kit import is enforced across all apps/bistre_app/**,
    // while Alignment.topLeft is scoped strictly to apps/bistre_app/lib/**.
    File('${testDir.path}/widget_test.dart').writeAsStringSync('''
import 'package:flutter/cupertino.dart';
final okInTest = Alignment.topLeft;
''');

    final violations = await runBistreLintsOnPaths(<String>[tmp.path]);
    expect(violations, hasLength(3));
    expect(violations.map((v) => v.format()).toList(), <Matcher>[
      allOf(
        contains(
          'apps/bistre_app/lib/bad_widget.dart:1:1 [bistre_forbid_ui_kits]',
        ),
        contains('(see docs/ARCHITECTURE.md).'),
      ),
      allOf(
        contains(
          'apps/bistre_app/lib/bad_widget.dart:2:11 [bistre_forbid_non_directional_geometry]',
        ),
        contains('(see docs/UI_DESIGN.md).'),
      ),
      allOf(
        contains(
          'apps/bistre_app/test/widget_test.dart:1:1 [bistre_forbid_ui_kits]',
        ),
        contains('(see docs/ARCHITECTURE.md).'),
      ),
    ]);
  });
}
