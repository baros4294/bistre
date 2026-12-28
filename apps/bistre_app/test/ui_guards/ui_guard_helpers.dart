import 'dart:math' as math;

import 'package:bistre_app/design/theme/bistre_theme.dart';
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

bool _isVisibleSide(BorderSide side) =>
    side.style != BorderStyle.none && side.width > 0 && side.color.a > 0;

bool _hasNonZeroBorderRadius(BorderRadiusGeometry? radius) {
  if (radius == null) return false;
  final resolved = radius.resolve(TextDirection.ltr);
  return resolved.topLeft.x > 0 ||
      resolved.topRight.x > 0 ||
      resolved.bottomLeft.x > 0 ||
      resolved.bottomRight.x > 0;
}

bool _decorationHasRoundedCorners(Decoration decoration) {
  if (decoration is BoxDecoration) {
    return _hasNonZeroBorderRadius(decoration.borderRadius);
  }
  if (decoration is ShapeDecoration) {
    final shape = decoration.shape;
    if (shape is RoundedRectangleBorder) {
      return _hasNonZeroBorderRadius(shape.borderRadius);
    }
    if (shape is ContinuousRectangleBorder) {
      return _hasNonZeroBorderRadius(shape.borderRadius);
    }
  }
  return false;
}

bool _isColorizedAccentSide(BorderSide side) =>
    BistreOklch.fromArgb(side.color.toARGB32()).c > 0.03;

/// Guard 6: Walks the mounted widget subtree at [root] and returns any
/// standalone colorized left-border blockquote/callout violations (bars with
/// `width > 1.5 dp` or left-only/start-only colorized accents without a
/// rounded-rectangle container).
List<String> findStandaloneColorizedBlockquoteViolations(
  WidgetTester tester,
  Finder root,
) {
  final violations = <String>[];
  final rootEl = tester.element(root.first);

  void visit(Element el, bool insideRoundedContainer) {
    final widget = el.widget;
    var nextInsideRounded = insideRoundedContainer;

    if (widget is MultiChildRenderObjectWidget) {
      nextInsideRounded = false;
    } else if (widget is ClipRRect) {
      if (_hasNonZeroBorderRadius(widget.borderRadius)) {
        nextInsideRounded = true;
      }
    } else if (widget is PhysicalModel) {
      if (_hasNonZeroBorderRadius(widget.borderRadius)) {
        nextInsideRounded = true;
      }
    } else if (widget is DecoratedBox) {
      final hasOwnRounded = _decorationHasRoundedCorners(widget.decoration);
      if (widget.decoration is BoxDecoration) {
        final box = widget.decoration as BoxDecoration;
        final border = box.border;
        BorderSide? startSide;
        var hasOpposite = false;
        if (border is Border) {
          startSide = border.left;
          hasOpposite = _isVisibleSide(border.right);
        } else if (border is BorderDirectional) {
          startSide = border.start;
          hasOpposite = _isVisibleSide(border.end);
        }
        if (startSide != null && _isVisibleSide(startSide)) {
          final violatesWidth = startSide.width > 1.5;
          final violatesColor =
              !hasOpposite && _isColorizedAccentSide(startSide);
          if ((violatesWidth || violatesColor) &&
              !insideRoundedContainer &&
              !hasOwnRounded) {
            violations.add(
              'Standalone colorized left-border bar (width=${startSide.width.toStringAsFixed(1)} dp, leftOnly=${!hasOpposite}) without rounded-rectangle container',
            );
          }
        }
      }
      if (hasOwnRounded) {
        nextInsideRounded = true;
      }
    }

    el.visitChildren((child) => visit(child, nextInsideRounded));
  }

  visit(rootEl, false);
  return violations;
}

/// Guard 6: Asserts that [root] contains zero standalone colorized left-border
/// blockquote/callout bars without a rounded-rectangle container.
void expectNoStandaloneColorizedBlockquoteBars(
  WidgetTester tester,
  Finder root, {
  String? reason,
}) {
  final violations = findStandaloneColorizedBlockquoteViolations(tester, root);
  expect(
    violations,
    isEmpty,
    reason:
        reason ??
        'Standalone colorized left-border bars without rounded-rectangle corners found: $violations',
  );
}
