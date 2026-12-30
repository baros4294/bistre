import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('forbids Material, Cupertino, state frameworks, and HTTP/SQL imports while allowing widgets.dart', () {
    final collector = analyzeLintSource('''
import 'package:flutter/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';
import 'package:sqflite/sqflite.dart';
''');
    expect(collector.forbiddenImports, <String>[
      'package:flutter/material.dart',
      'package:flutter/cupertino.dart',
      'package:material_ui/material_ui.dart',
      'package:flutter_localizations/flutter_localizations.dart',
      'package:flutter_riverpod/flutter_riverpod.dart',
      'package:dio/dio.dart',
      'package:sqflite/sqflite.dart',
    ]);
  });

  test('catches empty catches, catch (_) { return null; }, and expression-bodied .catchError((_) => null)', () {
    final collector = analyzeLintSource('''
Future<Object?> bad(Future<Object?> f, void Function(Object) log) async {
  try { await f; } catch (_) {}
  try { await f; } catch (_) { return null; }
  try { await f; } on Object { return null; }
  try { await f; } on FormatException {}
  try { await f; } on FormatException { /* narrow typed reason */ }
  try { await f; } on FormatException { return null; }
  f.catchError((_) {});
  f.catchError((_) => null);
  f.catchError((_) => {});
  f.catchError((_) { return null; });
  f.catchError((Object e) => log(e));
  return null;
}
''');
    expect(collector.emptyCatches, hasLength(8));
  });

  test('catches silent return false, empty list, and empty string in broad catches and catchError', () {
    final collector = analyzeLintSource('''
Future<Object?> silentReturns(Future<Object?> f, void Function(Object) log) async {
  try { await f; } catch (_) { return false; }
  try { await f; } on Exception { return []; }
  try { await f; } on Object { return const []; }
  try { await f; } on Error { return ''; }
  try { await f; } catch (_) { return ""; }
  f.catchError((_) => false);
  f.catchError((_) => []);
  f.catchError((_) => const []);
  f.catchError((_) => '');
  f.catchError((_) { return false; });
  try { await f; } on Exception catch (e) { log(e); return false; }
  try { await f; } catch (_) { return true; }
  try { await f; } catch (_) { return ['ok']; }
  try { await f; } catch (_) { return 'ok'; }
  try { await f; } on FormatException { return false; }
  f.catchError((_) => true);
  return null;
}
''');
    expect(collector.emptyCatches, hasLength(10));
  });

  test('quarantines dart:io *Sync calls in lib/features/**', () {
    final collector = analyzeLintSource('''
void badFeatureIo(dynamic file) {
  if (file.existsSync()) {
    final s = file.readAsStringSync();
    file.writeAsStringSync(s);
  }
}
Future<void> goodAsyncIo(dynamic file) async {
  if (await file.exists()) {
    await file.readAsString();
  }
}
''');
    expect(collector.syncIoCalls, hasLength(3));
  });

  test('forbids undisposed ui.ImmutableBuffer and TextPainter', () {
    final collector = analyzeLintSource('''
import 'dart:ui' as ui;

Future<void> bad(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
}

Future<void> good(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
    try {
      tp.width;
    } finally {
      tp.dispose();
    }
  } finally {
    buf.dispose();
  }
}
''');
    expect(collector.undisposedResources, hasLength(2));
  });

  test('requires _disposed or mounted guard after await before ValueNotifier.value =', () {
    final collector = analyzeLintSource('''
Future<void> badWrite(Future<int> fut, dynamic countNotifier) async {
  final n = await fut;
  countNotifier.value = n;
}

Future<void> goodGuardReturn(Future<int> fut, dynamic countNotifier, bool _disposed) async {
  final n = await fut;
  if (_disposed) return;
  countNotifier.value = n;
}

Future<void> goodGuardIf(Future<int> fut, dynamic countNotifier, bool mounted) async {
  final n = await fut;
  if (mounted) {
    countNotifier.value = n;
  }
}
''');
    expect(collector.unguardedNotifierWrites, hasLength(1));
  });

  test('requires .isFinite check inside CustomPainter.paint', () {
    final collector = analyzeLintSource('''
class BadPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint());
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class GoodPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    canvas.drawRect(Offset.zero & size, Paint());
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
''');
    expect(collector.nonFinitePainters, hasLength(1));
  });

  test('forbids direct ui.instantiateImageCodecWithSize and ImageDescriptor disposed outside try/finally', () {
    final collector = analyzeLintSource('''
import 'dart:ui' as ui;

Future<void> badCodec(dynamic buf) async {
  final codec = await ui.instantiateImageCodecWithSize(buf);
}

Future<void> badDescriptorNoTry(dynamic buf) async {
  final desc = await ui.ImageDescriptor.encoded(buf);
  desc.dispose();
}

Future<void> goodDescriptor(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final desc = await ui.ImageDescriptor.encoded(buf);
    try {
      desc.width;
    } finally {
      desc.dispose();
    }
  } finally {
    buf.dispose();
  }
}
''');
    expect(collector.undisposedResources, hasLength(2));
  });

  test('forbids control-flow nesting deeper than 6 while allowing early returns, else-if chains, and nested closures', () {
    final bad = analyzeLintSource('''
void deeplyNested(bool a, bool b, List<int> items, int mode) {
  if (a) {
    for (final x in items) {
      if (b) {
        switch (mode) {
          case 1:
            while (x > 0) {
              try {
                if (x == 1) {
                  return;
                }
              } catch (e) {
                rethrow;
              }
            }
        }
      }
    }
  }
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/deep.dart');
    expect(bad.deepNesting, hasLength(1));

    final good = analyzeLintSource('''
int flatWithGuards(bool a, bool b, List<int> items, int mode) {
  if (!a || !b) return 0;
  for (final x in items) {
    if (x == 0) {
      continue;
    } else if (x == 1) {
      return 1;
    } else if (x == 2) {
      return 2;
    } else if (x == 3) {
      return 3;
    } else if (x == 4) {
      return 4;
    } else if (x == 5) {
      return 5;
    } else if (x == 6) {
      return 6;
    }
  }
  if (a) {
    if (b) {
      if (mode == 1) {
        final cb = () {
          if (a) {
            if (b) {
              if (mode == 1) {
                return 1;
              }
            }
          }
          return 0;
        };
        return cb();
      }
    }
  }
  return 0;
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/flat.dart');
    expect(good.deepNesting, isEmpty);
  });

  test('forbids hardcoded extra provider preset URLs and canned prompt template catalogs', () {
    final bad = analyzeLintSource('''
const String deepseekUrl = 'https://api.deepseek.com/v1';
const String ollamaUrl = 'http://127.0.0.1:11434/v1';
const List<String> starterTemplates = <String>['Coding', 'Writing'];
List<String> _templateOptions() => const <String>[];
const List<String> STARTER_PROMPTS = <String>['Hello'];
const List<String> PROMPT_TEMPLATES = <String>['Template'];
const List<String> CANNED_PROMPTS = <String>['Canned'];
const List<String> SYSTEM_PROMPT_TEMPLATES = <String>['System'];
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad_presets.dart');
    expect(bad.hardcodedPresetsAndTemplates, hasLength(8));

    final good = analyzeLintSource(
      '''
const List<String> builtInProviders = <String>[
  'https://openrouter.ai/api/v1',
  'https://api.openai.com/v1',
  'https://api.anthropic.com/v1',
  'https://generativelanguage.googleapis.com/v1beta',
];
''',
      filePath:
          '/repo/apps/bistre_app/lib/features/settings/good_providers.dart',
    );
    expect(good.hardcodedPresetsAndTemplates, isEmpty);

    final enforcedWorkbench = analyzeLintSource(
      '''
List<String> _templateOptions() => const <String>[];
''',
      filePath: '/repo/apps/bistre_app/lib/features/assistants/system_prompt_workbench.dart',
    );
    expect(enforcedWorkbench.hardcodedPresetsAndTemplates, hasLength(1));
  });
}
