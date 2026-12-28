import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Guard 1: Asserts that every sibling control in an action bar shares the
/// same vertical center within [maxDelta] logical pixels (default `1.5 dp`).
void expectHorizontalCenterAlignment(
  WidgetTester tester,
  List<Finder> siblings, {
  double maxDelta = 1.5,
  String? reason,
}) {
  expect(
    siblings.length,
    greaterThanOrEqualTo(2),
    reason: reason ?? 'Need at least two sibling controls to verify alignment.',
  );
  final centers = <double>[
    for (final finder in siblings) tester.getCenter(finder).dy,
  ];
  final minY = centers.reduce(math.min);
  final maxY = centers.reduce(math.max);
  expect(
    maxY - minY,
    lessThanOrEqualTo(maxDelta),
    reason:
        '${reason ?? 'Action bar siblings'} centerY spread ${(maxY - minY).toStringAsFixed(2)} dp exceeds $maxDelta dp ($centers)',
  );
}

/// Guard 2: Asserts that stacked column controls (for example Settings
/// dropdowns) share uniform widths and right edges within [maxDelta] logical
/// pixels (default `0.5 dp`), and that any trailing chevron sits strictly on
/// the trailing half of its control.
void expectUniformColumnControls(
  WidgetTester tester,
  List<Finder> controls, {
  List<Finder> chevrons = const <Finder>[],
  double maxDelta = 0.5,
  bool isRtl = false,
  String? reason,
}) {
  expect(
    controls.length,
    greaterThanOrEqualTo(2),
    reason: reason ?? 'Need at least two stacked controls to check uniformity.',
  );
  final rects = <Rect>[for (final finder in controls) tester.getRect(finder)];
  final widths = <double>[for (final r in rects) r.width];
  final rightEdges = <double>[for (final r in rects) isRtl ? r.left : r.right];
  final widthDelta = widths.reduce(math.max) - widths.reduce(math.min);
  final edgeDelta = rightEdges.reduce(math.max) - rightEdges.reduce(math.min);

  expect(
    widthDelta,
    lessThanOrEqualTo(maxDelta),
    reason:
        '${reason ?? 'Column controls'} width delta ${widthDelta.toStringAsFixed(2)} dp exceeds $maxDelta dp ($widths)',
  );
  expect(
    edgeDelta,
    lessThanOrEqualTo(maxDelta),
    reason:
        '${reason ?? 'Column controls'} trailing edge delta ${edgeDelta.toStringAsFixed(2)} dp exceeds $maxDelta dp ($rightEdges)',
  );

  for (var i = 0; i < chevrons.length && i < rects.length; i++) {
    final controlRect = rects[i];
    final chevronCenterX = tester.getCenter(chevrons[i]).dx;
    if (isRtl) {
      expect(
        chevronCenterX,
        lessThan(controlRect.center.dx),
        reason: 'Chevron #$i must sit on the trailing (left) half in RTL.',
      );
    } else {
      expect(
        chevronCenterX,
        greaterThan(controlRect.center.dx),
        reason: 'Chevron #$i must sit on the trailing (right) half in LTR.',
      );
    }
  }
}
