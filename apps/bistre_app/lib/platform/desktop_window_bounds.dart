import 'dart:convert';

/// Persisted normal/maximized desktop window bounds.
class DesktopWindowBounds {
  const DesktopWindowBounds({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.maximized,
  });

  final int x;
  final int y;
  final int width;
  final int height;
  final bool maximized;

  String toJsonString() => jsonEncode(<String, Object?>{
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  });

  static DesktopWindowBounds? tryParseJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, Object?>) return null;
      final x = (decoded['x'] as num?)?.toInt();
      final y = (decoded['y'] as num?)?.toInt();
      final width = (decoded['width'] as num?)?.toInt();
      final height = (decoded['height'] as num?)?.toInt();
      final maximized = decoded['maximized'] as bool? ?? false;
      if (x == null || y == null || width == null || height == null) {
        return null;
      }
      if (width < 720 || height < 520) return null;
      return DesktopWindowBounds(
        x: x,
        y: y,
        width: width,
        height: height,
        maximized: maximized,
      );
    } on FormatException {
      return null;
    }
  }
}

/// Persisted floating Quick Ask mini-window bounds.
/// `x` and `y` are omitted on Wayland so invalid `(0, 0)` positions are never persisted.
class QuickAskWindowBounds {
  const QuickAskWindowBounds({
    this.x,
    this.y,
    required this.width,
    required this.height,
  });

  static const String kvKey = 'ui.quick_ask_bounds';
  static const int minWidth = 360;
  static const int minHeight = 320;
  static const int maxWidth = 1200;
  static const int maxHeight = 1000;

  final int? x;
  final int? y;
  final int width;
  final int height;

  String toJsonString() => jsonEncode(<String, Object?>{
    if (x != null) 'x': x,
    if (y != null) 'y': y,
    'width': width,
    'height': height,
  });

  Map<String, Object?> toHostMap() => <String, Object?>{
    if (x != null) 'x': x,
    if (y != null) 'y': y,
    'width': width,
    'height': height,
  };

  static QuickAskWindowBounds? tryParseMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final w = (raw['width'] as num?)?.toInt();
    final h = (raw['height'] as num?)?.toInt();
    if (w == null || h == null) return null;
    if (w < minWidth || h < minHeight || w > maxWidth || h > maxHeight) {
      return null;
    }
    return QuickAskWindowBounds(
      x: (raw['x'] as num?)?.toInt(),
      y: (raw['y'] as num?)?.toInt(),
      width: w,
      height: h,
    );
  }

  static QuickAskWindowBounds? tryParseJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      return tryParseMap(jsonDecode(trimmed));
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is QuickAskWindowBounds &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}
