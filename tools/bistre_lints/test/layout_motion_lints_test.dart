import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('resolves import prefixes across geometry, timer, animation rules', () {
    final res = analyzeLintSource('''
import 'dart:async' as a;
import 'package:flutter/widgets.dart' as w;

w.Widget sneak() {
  final e = w.EdgeInsets.only(left: 8);
  final al = w.Alignment.centerLeft;
  final ta = w.TextAlign.left;
  final t = a.Timer.periodic(Duration.zero, (_) {});
  return w.Opacity(
    opacity: 0.5,
    child: w.ClipRect(
      clipBehavior: w.Clip.antiAliasWithSaveLayer,
      child: w.SizedBox(),
    ),
  );
}
''', filePath: '/repo/apps/bistre_app/lib/design/test_motion.dart');
    expect(res.byRule('bistre_forbid_non_directional_geometry'), hasLength(3));
    expect(res.byRule('bistre_forbid_layout_animations'), hasLength(3));
  });

  test('bans physical EdgeInsets and BorderRadius.horizontal', () {
    final res = analyzeLintSource('''
void f() {
  final a = EdgeInsets.all(8);
  final b = EdgeInsets.symmetric(horizontal: 12, vertical: 6);
  final c = EdgeInsets.only(top: 4);
  final d = EdgeInsets.fromLTRB(1, 2, 3, 4);
  final e = BorderRadius.horizontal(left: Radius.circular(8));
  final f = BorderRadius.only(topLeft: Radius.circular(4));
  final ok1 = EdgeInsetsDirectional.all(8);
  final ok2 = EdgeInsetsDirectional.symmetric(horizontal: 12);
  final ok3 = EdgeInsetsDirectional.only(top: 4, start: 8);
  final ok4 = BorderRadiusDirectional.horizontal(start: Radius.circular(8));
}
''');
    expect(res.byRule('bistre_forbid_non_directional_geometry'), hasLength(6));
  });

  test('requires disposing Picture returned by endRecording', () {
    final res = analyzeLintSource('''
void bad(dynamic rec) {
  final pic = rec.endRecording();
}

void good(dynamic rec) {
  final pic = rec.endRecording();
  try {
    pic.toString();
  } finally {
    pic.dispose();
  }
}
''');
    expect(res.byRule('bistre_forbid_undisposed_resources'), hasLength(1));
  });

  test('forbids static FadeTransition and raw OverlayEntry outside design', () {
    const snippet = '''
import 'package:flutter/widgets.dart' as w;

Widget buildBad(Animation<double> anim) {
  final e1 = OverlayEntry(builder: (_) => SizedBox());
  final e2 = w.OverlayEntry(builder: (_) => w.SizedBox());
  return Column(
    children: [
      FadeTransition(
        opacity: const AlwaysStoppedAnimation<double>(0.65),
        child: SizedBox(),
      ),
      w.FadeTransition(
        opacity: w.AlwaysStoppedAnimation(0.5),
        child: w.SizedBox(),
      ),
      FadeTransition(
        opacity: anim,
        child: SizedBox(),
      ),
    ],
  );
}
''';
    expect(
      analyzeLintSource(snippet).byRule('bistre_forbid_layout_animations'),
      hasLength(4),
    );
    expect(
      analyzeLintSource(
        snippet,
        filePath: '/repo/apps/bistre_app/lib/design/overlays/custom.dart',
      ).byRule('bistre_forbid_layout_animations'),
      hasLength(2),
    );
  });

  test('bans direct or cascaded canvas.saveLayer calls in lib/', () {
    final bad = analyzeLintSource(
      '''
void paintBad(Canvas canvas, Rect rect, Paint paint) {
  canvas.saveLayer(rect, paint);
  canvas
    ..saveLayer(rect, paint)
    ..restore();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/primitives/sample_painter.dart',
    );
    expect(resCount(bad, 'bistre_forbid_layout_animations'), 2);

    final good = analyzeLintSource(
      '''
void paintGood(Canvas canvas, Path path, Paint paint) {
  canvas
    ..save()
    ..drawPath(path, paint)
    ..restore();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/primitives/sample_painter.dart',
    );
    expect(good.byRule('bistre_forbid_layout_animations'), isEmpty);
  });

  test('bans RSuperellipse, MaskFilter.blur, and Path.combine in lib/', () {
    final bad = analyzeLintSource('''
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart' as w;

w.Widget buildBad(ui.Canvas canvas, ui.Path a, ui.Path b, ui.Paint paint) {
  final blur = ui.MaskFilter.blur(ui.BlurStyle.normal, 4.0);
  final joined = ui.Path.combine(ui.PathOperation.difference, a, b);
  canvas.drawRSuperellipse(null, paint);
  canvas.clipRSuperellipse(null);
  joined.addRSuperellipse(null);
  final shape = w.RoundedSuperellipseBorder();
  return w.ClipRSuperellipse(child: w.SizedBox());
}
''', filePath: '/repo/apps/bistre_app/lib/design/primitives/bad_skia.dart');
    expect(resCount(bad, 'bistre_forbid_expensive_skia_ops'), 7);

    final good = analyzeLintSource('''
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart' as w;

w.Widget buildGood(ui.Canvas canvas, ui.RRect rrect, ui.Paint paint) {
  canvas.drawRRect(rrect, paint);
  final path = ui.Path()..fillType = ui.PathFillType.evenOdd;
  canvas.drawPath(path, paint);
  return w.ClipRRect(child: w.SizedBox());
}
''', filePath: '/repo/apps/bistre_app/lib/design/primitives/good_skia.dart');
    expect(good.byRule('bistre_forbid_expensive_skia_ops'), isEmpty);
  });
}

int resCount(LintResult res, String rule) => res.byRule(rule).length;
