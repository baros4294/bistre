import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('bans Material, Cupertino, state frameworks, HTTP/SQL imports', () {
    final res = analyzeLintSource('''
import 'package:flutter/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';
import 'package:sqflite/sqflite.dart';
export 'package:flutter/material.dart';
''');
    expect(res.byRule('bistre_forbid_ui_kits'), hasLength(8));
  });

  test('catches empty catches, silent null returns, empty catchError', () {
    final res = analyzeLintSource('''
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
    expect(res.byRule('bistre_forbid_empty_catch'), hasLength(8));
  });

  test('catches silent false/empty returns in broad catches', () {
    final res = analyzeLintSource('''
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
    expect(res.byRule('bistre_forbid_empty_catch'), hasLength(10));
  });

  test(
    'quarantines dart:io *Sync calls outside audited bootstrap/host files',
    () {
      const snippet = '''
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
''';
      expect(
        analyzeLintSource(snippet).byRule('bistre_forbid_sync_io_in_features'),
        hasLength(3),
      );
      expect(
        analyzeLintSource(
          snippet,
          filePath:
              '/repo/apps/bistre_app/lib/design/primitives/bistre_icons.dart',
        ).byRule('bistre_forbid_sync_io_in_features'),
        hasLength(3),
      );
      expect(
        analyzeLintSource(
          snippet,
          filePath: '/repo/apps/bistre_app/lib/platform/crash_recorder.dart',
        ).byRule('bistre_forbid_sync_io_in_features'),
        isEmpty,
      );
    },
  );

  test('forbids undisposed ui.ImmutableBuffer, TextPainter, direct codecs', () {
    final res = analyzeLintSource('''
import 'dart:ui' as ui;

Future<void> bad(dynamic bytes, dynamic buf) async {
  final b = await ui.ImmutableBuffer.fromUint8List(bytes);
  final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
  final codec = await ui.instantiateImageCodecWithSize(buf);
  final desc = await ui.ImageDescriptor.encoded(buf);
  desc.dispose();
}

Future<void> good(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final desc = await ui.ImageDescriptor.encoded(buf);
    try {
      final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
      try {
        tp.width;
      } finally {
        tp.dispose();
      }
    } finally {
      desc.dispose();
    }
  } finally {
    buf.dispose();
  }
}
''');
    expect(res.byRule('bistre_forbid_undisposed_resources'), hasLength(4));
  });

  test(
    'requires correctly polarized mounted/disposed guard before notifier write',
    () {
      final res = analyzeLintSource('''
Future<void> badUnguarded(Future<int> fut, dynamic countNotifier) async {
  final n = await fut;
  countNotifier.value = n;
}

Future<void> badInvertedReturnMounted(Future<int> fut, dynamic countNotifier, bool mounted) async {
  final n = await fut;
  if (mounted) return;
  countNotifier.value = n;
}

Future<void> badInvertedReturnNotDisposed(Future<int> fut, dynamic countNotifier, bool _disposed) async {
  final n = await fut;
  if (!_disposed) return;
  countNotifier.value = n;
}

Future<void> badInvertedIfBranch(Future<int> fut, dynamic countNotifier, bool mounted) async {
  final n = await fut;
  if (!mounted) {
    countNotifier.value = n;
  }
}

Future<void> goodGuards(Future<int> fut, dynamic countNotifier, bool _disposed, bool mounted) async {
  final n = await fut;
  if (!mounted || _disposed) return;
  countNotifier.value = n;
  final m = await fut;
  if (mounted && !_disposed) {
    countNotifier.value = m;
  }
  final k = await fut;
  if (!mounted) {
    return;
  } else {
    countNotifier.value = k;
  }
  final p = await fut;
  if (_disposed) {
    // skip dead branch
  } else {
    countNotifier.value = p;
  }
}
''');
      expect(
        res.byRule('bistre_require_mounted_before_notifier_write'),
        hasLength(4),
      );
    },
  );

  test('requires .isFinite check inside every CustomPainter.paint', () {
    final res = analyzeLintSource('''
class BadPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint());
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class BistreSliderPainter extends CustomPainter {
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
    expect(res.byRule('bistre_require_finite_custom_painter'), hasLength(2));
  });

  test(
    'bans hardcoded provider base URLs in Flutter lib without name denylist',
    () {
      final bad = analyzeLintSource('''
const String openaiUrl = 'https://api.openai.com/v1';
const String openrouterUrl = 'https://openrouter.ai/api/v1';
const String deepseekUrl = 'https://api.deepseek.com/v1';
const String ollamaUrl = 'http://127.0.0.1:11434/v1';
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad_presets.dart');
      expect(
        bad.byRule('bistre_forbid_hardcoded_presets_and_templates'),
        hasLength(4),
      );

      final good = analyzeLintSource(
        '''
List<String> _templateOptions() => const <String>[];
const String docsUrl = 'https://example.invalid/docs';
''',
        filePath:
            '/repo/apps/bistre_app/lib/features/settings/good_providers.dart',
      );
      expect(
        good.byRule('bistre_forbid_hardcoded_presets_and_templates'),
        isEmpty,
      );
    },
  );

  test('flags low-signal Dart tests with zero assertions or only takeException == null', () {
    final bad = analyzeLintSource('''
void main() {
  test('empty smoke', () {
    final x = 1 + 1;
  });
  testWidgets('only takeException', (tester) async {
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
  test('real check', () {
    expect(1 + 1, 2);
  });
}
''', filePath: '/repo/apps/bistre_app/test/example_widget_test.dart');
    expect(bad.byRule('bistre_require_test_assertions'), hasLength(2));

    final taggedDemo = analyzeLintSource('''
@Tags(<String>['demo'])
library;

void main() {
  testWidgets('capture scene', (tester) async {
    await tester.pump();
  });
}
''', filePath: '/repo/apps/bistre_app/test/demo_capture_desktop_test.dart');
    expect(taggedDemo.byRule('bistre_require_test_assertions'), isEmpty);
  });

  test('forbids hand-rolled binary wire encoders and GalleryGateway outside gallery/demo tests', () {
    final bad = analyzeLintSource('''
import 'support/gallery_gateway.dart';

class _BinWriter {}

void main() {
  final w = _BinWriter();
  final gw = GalleryGateway();
  expect(w, isNotNull);
  expect(gw, isNotNull);
}
''', filePath: '/repo/apps/bistre_app/test/example_codec_test.dart');
    expect(bad.byRule('bistre_forbid_test_wire_encoders'), hasLength(4));

    final galleryAllowed = analyzeLintSource('''
import 'support/gallery_gateway.dart';

void main() {
  final gw = GalleryGateway();
  expect(gw, isNotNull);
}
''', filePath: '/repo/apps/bistre_app/test/gallery_core_test.dart');
    expect(galleryAllowed.byRule('bistre_forbid_test_wire_encoders'), isEmpty);
  });

  test('enforces concise function and method names <= 32 chars without and bundling', () {
    final bad = analyzeLintSource('''
void thisTopLevelDartFunctionExceeds32() {}
void loadAndSave() {}
void androidCommandHandoffHandler() {}

class Sample {
  void thisClassMethodNameExceeds32Chars() {}
  void parse_and_format() {}

  @override
  void thisOverriddenMethodNameIsExemptFromLengthCheck() {}

  void conciseHelper() {}
}
''', filePath: '/repo/apps/bistre_app/lib/sample.dart');
    expect(bad.byRule('bistre_fn_name_concise'), hasLength(2));
    expect(bad.byRule('bistre_fn_name_no_bundling'), hasLength(2));
  });
}
