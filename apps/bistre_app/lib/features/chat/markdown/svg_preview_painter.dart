import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';

/// Most numbers one path may hold; a longer `d` draws what came before the cut.
const int kMaxSvgPathNumbers = 20000;

/// Most path commands/segments one `<path>` may emit (bounds zero-number `Z` floods).
const int kMaxSvgPathCommands = 10000;

/// Most vertices one `<polygon>` or `<polyline>` may emit.
const int kMaxSvgPolygonVertices = 1024;

const double _kMaxSvgStrokeWidth = 1024.0;

int _lastSvgPathCommands = 0;

/// Number of commands emitted by the most recent [parseSvgPathData] call.
@visibleForTesting
int get debugLastSvgPathCommands => _lastSvgPathCommands;

bool _isFiniteOffset(Offset p) => p.dx.isFinite && p.dy.isFinite;

/// Parses up to [kMaxSvgPolygonVertices] finite `(x, y)` pairs from an SVG `points` string.
List<Offset> parseSvgPolygonPoints(String raw) {
  final reader = _PathReader(raw);
  final points = <Offset>[];
  while (points.length < kMaxSvgPolygonVertices) {
    final pt = reader.point();
    if (pt == null) break;
    points.add(pt);
  }
  return points;
}

/// Builds a [Path] from SVG path data (`M L H V C S Q T A Z`, absolute and relative, with
/// implicit repeats and compact arc flags). Reading stops at the first malformed/non-finite
/// token, [kMaxSvgPathNumbers], or [kMaxSvgPathCommands]; what was read before still draws.
Path parseSvgPathData(String data) {
  final path = Path();
  final reader = _PathReader(data);
  var cur = Offset.zero;
  var start = Offset.zero;
  // The previous curve's second control point, for the smooth forms S and T.
  Offset? lastCubic;
  Offset? lastQuad;
  String? cmd;
  var commands = 0;
  try {
    while (commands < kMaxSvgPathCommands) {
      final next = reader.command();
      if (next != null) {
        cmd = next;
      } else if (cmd == null || !reader.hasNumber) {
        break;
      } else if (cmd == 'M' || cmd == 'm') {
        // Pairs after a move are lines.
        cmd = cmd == 'M' ? 'L' : 'l';
      }
      final c = cmd;
      final rel = c == c.toLowerCase();
      Offset? at(Offset p) {
        final out = rel ? cur + p : p;
        return _isFiniteOffset(out) ? out : null;
      }

      var cubic = false;
      var quad = false;
      switch (c.toUpperCase()) {
        case 'Z':
          path.close();
          cur = start;
          cmd = null;
        case 'M':
          final p = reader.point();
          final dst = p == null ? null : at(p);
          if (dst == null) return path;
          cur = dst;
          start = cur;
          path.moveTo(cur.dx, cur.dy);
        case 'L':
          final p = reader.point();
          final dst = p == null ? null : at(p);
          if (dst == null) return path;
          cur = dst;
          path.lineTo(cur.dx, cur.dy);
        case 'H':
          final x = reader.number();
          if (x == null) return path;
          final dst = Offset(rel ? cur.dx + x : x, cur.dy);
          if (!_isFiniteOffset(dst)) return path;
          cur = dst;
          path.lineTo(cur.dx, cur.dy);
        case 'V':
          final y = reader.number();
          if (y == null) return path;
          final dst = Offset(cur.dx, rel ? cur.dy + y : y);
          if (!_isFiniteOffset(dst)) return path;
          cur = dst;
          path.lineTo(cur.dx, cur.dy);
        case 'C':
          final a = reader.point();
          final b = reader.point();
          final p = reader.point();
          final c1 = a == null ? null : at(a);
          final c2 = b == null ? null : at(b);
          final dst = p == null ? null : at(p);
          if (c1 == null || c2 == null || dst == null) return path;
          cur = dst;
          path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, cur.dx, cur.dy);
          lastCubic = c2;
          cubic = true;
        case 'S':
          final b = reader.point();
          final p = reader.point();
          final c1 = lastCubic == null ? cur : cur * 2 - lastCubic;
          final c2 = b == null ? null : at(b);
          final dst = p == null ? null : at(p);
          if (!_isFiniteOffset(c1) || c2 == null || dst == null) return path;
          cur = dst;
          path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, cur.dx, cur.dy);
          lastCubic = c2;
          cubic = true;
        case 'Q':
          final a = reader.point();
          final p = reader.point();
          final c1 = a == null ? null : at(a);
          final dst = p == null ? null : at(p);
          if (c1 == null || dst == null) return path;
          cur = dst;
          path.quadraticBezierTo(c1.dx, c1.dy, cur.dx, cur.dy);
          lastQuad = c1;
          quad = true;
        case 'T':
          final p = reader.point();
          final c1 = lastQuad == null ? cur : cur * 2 - lastQuad;
          final dst = p == null ? null : at(p);
          if (!_isFiniteOffset(c1) || dst == null) return path;
          cur = dst;
          path.quadraticBezierTo(c1.dx, c1.dy, cur.dx, cur.dy);
          lastQuad = c1;
          quad = true;
        case 'A':
          final rx = reader.number();
          final ry = reader.number();
          final rotation = reader.number();
          final large = reader.flag();
          final sweep = reader.flag();
          final p = reader.point();
          final dst = p == null ? null : at(p);
          if (rx == null ||
              ry == null ||
              rotation == null ||
              large == null ||
              sweep == null ||
              dst == null) {
            return path;
          }
          cur = dst;
          if (rx == 0 || ry == 0) {
            path.lineTo(cur.dx, cur.dy);
          } else {
            // SVG's sweep flag 1 turns toward positive angles: clockwise on a y-down canvas.
            path.arcToPoint(
              cur,
              radius: Radius.elliptical(rx.abs(), ry.abs()),
              rotation: rotation,
              largeArc: large,
              clockwise: sweep,
            );
          }
        default:
          return path;
      }
      commands++;
      if (!cubic) lastCubic = null;
      if (!quad) lastQuad = null;
    }
    return path;
  } finally {
    _lastSvgPathCommands = commands;
  }
}

/// Reads SVG path data left to right; every read is bounded by the text and the number cap.
class _PathReader {
  _PathReader(this._s);

  final String _s;
  int _i = 0;
  int _numbers = 0;

  static final RegExp _numberAt = RegExp(
    r'[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?',
  );

  void _skip() {
    while (_i < _s.length && ' \t\r\n,'.contains(_s[_i])) {
      _i++;
    }
  }

  bool get hasNumber {
    _skip();
    return _numbers < kMaxSvgPathNumbers &&
        _numberAt.matchAsPrefix(_s, _i) != null;
  }

  String? command() {
    _skip();
    if (_i >= _s.length) return null;
    final ch = _s[_i];
    if (!'MmLlHhVvCcSsQqTtAaZz'.contains(ch)) return null;
    _i++;
    return ch;
  }

  double? number() {
    _skip();
    if (_numbers >= kMaxSvgPathNumbers) return null;
    final m = _numberAt.matchAsPrefix(_s, _i);
    if (m == null) return null;
    _i = m.end;
    _numbers++;
    final v = double.tryParse(m.group(0)!);
    return v != null && v.isFinite ? v : null;
  }

  Offset? point() {
    final x = number();
    if (x == null) return null;
    final y = number();
    return y == null ? null : Offset(x, y);
  }

  /// An arc flag is one `0` or `1`, which may touch the next number (`a1 1 0 011 1`).
  bool? flag() {
    _skip();
    if (_i >= _s.length || (_s[_i] != '0' && _s[_i] != '1')) return null;
    return _s[_i++] == '1';
  }
}

/// Safe, offline pure-Dart renderer for SVG geometry (`rect`, `circle`, `ellipse`, `line`,
/// `polygon`, `polyline`, `path`) inside fenced `svg` blocks. Ignores scripts, external links,
/// and filters.
class SafeSvgPreviewPainter extends CustomPainter {
  const SafeSvgPreviewPainter({
    required this.svgSource,
    required this.fallbackStroke,
    required this.fallbackFill,
  });

  final String svgSource;
  final Color fallbackStroke;
  final Color fallbackFill;

  static final RegExp _tagPattern = RegExp(
    r'<(rect|circle|ellipse|line|polygon|polyline|path)\b([^>]*)/?>',
    caseSensitive: false,
  );
  static final RegExp _viewBoxPattern = RegExp(
    r'''viewBox\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _attrPattern = RegExp(
    r'''([A-Za-z_-]+)\s*=\s*["']([^"']*)["']''',
  );

  static final RegExp _wsCommaPattern = RegExp(r'[\s,]+');

  static Map<String, String> _parseAttrs(String raw) {
    final map = <String, String>{};
    for (final m in _attrPattern.allMatches(raw)) {
      map[m.group(1)!.toLowerCase()] = m.group(2)!.trim();
    }
    return map;
  }

  static double _num(Map<String, String> attrs, String key, [double def = 0]) {
    final raw = attrs[key];
    if (raw == null) return def;
    final m = _PathReader._numberAt.matchAsPrefix(raw.trim());
    if (m == null) return def;
    final v = double.tryParse(m.group(0)!);
    return v != null && v.isFinite ? v : def;
  }

  static Color? _parseColor(String? raw, Color fallback) {
    if (raw == null || raw.isEmpty) return null;
    final s = raw.trim().toLowerCase();
    if (s == 'none' || s == 'transparent') return null;
    if (s == 'currentcolor') return fallback;
    if (s.startsWith('#')) {
      final hex = s.substring(1);
      if (hex.length == 3) {
        final expanded =
            '#${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
        return BistreAccentOption.tryParseHex(expanded) ?? fallback;
      }
      if (hex.length == 6) {
        return BistreAccentOption.tryParseHex(s) ?? fallback;
      }
    }
    return fallback;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.width <= 0 || size.height <= 0) return;
    var vbX = 0.0;
    var vbY = 0.0;
    var vbW = 200.0;
    var vbH = 200.0;
    final vbMatch = _viewBoxPattern.firstMatch(svgSource);
    if (vbMatch != null) {
      final parts = vbMatch
          .group(1)!
          .trim()
          .split(_wsCommaPattern)
          .map(double.tryParse)
          .whereType<double>()
          .toList(growable: false);
      if (parts.length == 4 &&
          parts[0].isFinite &&
          parts[1].isFinite &&
          parts[2].isFinite &&
          parts[3].isFinite &&
          parts[2] > 0 &&
          parts[3] > 0) {
        vbX = parts[0];
        vbY = parts[1];
        vbW = parts[2];
        vbH = parts[3];
      }
    }

    final scaleX = size.width / vbW;
    final scaleY = size.height / vbH;
    final scale = scaleX < scaleY ? scaleX : scaleY;
    if (!scale.isFinite || scale <= 0) return;
    final dx = (size.width - vbW * scale) / 2 - vbX * scale;
    final dy = (size.height - vbH * scale) / 2 - vbY * scale;
    if (!dx.isFinite || !dy.isFinite) return;

    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(dx, dy);
    canvas.scale(scale, scale);

    for (final m in _tagPattern.allMatches(svgSource).take(128)) {
      final tag = m.group(1)!.toLowerCase();
      final attrs = _parseAttrs(m.group(2) ?? '');
      final fillColor = _parseColor(
        attrs['fill'] ?? (tag == 'line' ? 'none' : 'currentColor'),
        fallbackFill,
      );
      final strokeColor = _parseColor(attrs['stroke'], fallbackStroke);
      final rawSw = _num(attrs, 'stroke-width', 1.5);
      final strokeWidth = rawSw >= 0
          ? rawSw.clamp(0.0, _kMaxSvgStrokeWidth)
          : 1.5;

      Paint? fillPaint;
      if (fillColor != null) {
        fillPaint = Paint()
          ..style = PaintingStyle.fill
          ..color = fillColor;
      }
      Paint? strokePaint;
      if (strokeColor != null) {
        strokePaint = Paint()
          ..style = PaintingStyle.stroke
          ..color = strokeColor
          ..strokeWidth = strokeWidth;
      }

      switch (tag) {
        case 'rect':
          final x = _num(attrs, 'x');
          final y = _num(attrs, 'y');
          final w = _num(attrs, 'width');
          final h = _num(attrs, 'height');
          if (w < 0 || h < 0 || !(x + w).isFinite || !(y + h).isFinite) {
            continue;
          }
          final rect = Rect.fromLTWH(x, y, w, h);
          final rx = _num(attrs, 'rx');
          if (rx > 0) {
            final safeRx = math.min(rx, math.min(w, h) / 2);
            final rrect = RRect.fromRectAndRadius(
              rect,
              Radius.circular(safeRx),
            );
            if (fillPaint != null) canvas.drawRRect(rrect, fillPaint);
            if (strokePaint != null) canvas.drawRRect(rrect, strokePaint);
          } else {
            if (fillPaint != null) canvas.drawRect(rect, fillPaint);
            if (strokePaint != null) canvas.drawRect(rect, strokePaint);
          }
        case 'circle':
          final cx = _num(attrs, 'cx');
          final cy = _num(attrs, 'cy');
          final r = _num(attrs, 'r');
          if (r <= 0 ||
              !(cx + r).isFinite ||
              !(cx - r).isFinite ||
              !(cy + r).isFinite ||
              !(cy - r).isFinite) {
            continue;
          }
          final c = Offset(cx, cy);
          if (fillPaint != null) canvas.drawCircle(c, r, fillPaint);
          if (strokePaint != null) canvas.drawCircle(c, r, strokePaint);
        case 'ellipse':
          final cx = _num(attrs, 'cx');
          final cy = _num(attrs, 'cy');
          final rx = _num(attrs, 'rx');
          final ry = _num(attrs, 'ry');
          if (rx <= 0 ||
              ry <= 0 ||
              !(rx * 2).isFinite ||
              !(ry * 2).isFinite ||
              !(cx + rx).isFinite ||
              !(cy + ry).isFinite) {
            continue;
          }
          final rect = Rect.fromCenter(
            center: Offset(cx, cy),
            width: rx * 2,
            height: ry * 2,
          );
          if (fillPaint != null) canvas.drawOval(rect, fillPaint);
          if (strokePaint != null) canvas.drawOval(rect, strokePaint);
        case 'line':
          final p1 = Offset(_num(attrs, 'x1'), _num(attrs, 'y1'));
          final p2 = Offset(_num(attrs, 'x2'), _num(attrs, 'y2'));
          final lp =
              strokePaint ??
              (Paint()
                ..style = PaintingStyle.stroke
                ..color = fallbackStroke
                ..strokeWidth = strokeWidth);
          canvas.drawLine(p1, p2, lp);
        case 'path':
          final path = parseSvgPathData(attrs['d'] ?? '');
          if (attrs['fill-rule'] == 'evenodd') {
            path.fillType = PathFillType.evenOdd;
          }
          if (fillPaint != null) canvas.drawPath(path, fillPaint);
          if (strokePaint != null) canvas.drawPath(path, strokePaint);
        case 'polygon':
        case 'polyline':
          final pts = parseSvgPolygonPoints(attrs['points'] ?? '');
          if (pts.length >= 2) {
            final path = Path()..moveTo(pts[0].dx, pts[0].dy);
            for (var i = 1; i < pts.length; i++) {
              path.lineTo(pts[i].dx, pts[i].dy);
            }
            if (tag == 'polygon') path.close();
            if (fillPaint != null && tag == 'polygon') {
              canvas.drawPath(path, fillPaint);
            }
            if (strokePaint != null) canvas.drawPath(path, strokePaint);
          }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(SafeSvgPreviewPainter oldDelegate) =>
      oldDelegate.svgSource != svgSource ||
      oldDelegate.fallbackStroke != fallbackStroke ||
      oldDelegate.fallbackFill != fallbackFill;
}
