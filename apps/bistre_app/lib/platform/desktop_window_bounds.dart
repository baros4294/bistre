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

  final int x, y, width, height;
  final bool maximized;

  Map<String, Object?> toHostMap() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  String toJsonString() => jsonEncode(toHostMap());

  static DesktopWindowBounds? tryParseMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final x = (raw['x'] as num?)?.toInt();
    final y = (raw['y'] as num?)?.toInt();
    final w = (raw['width'] as num?)?.toInt();
    final h = (raw['height'] as num?)?.toInt();
    if (x == null ||
        y == null ||
        w == null ||
        h == null ||
        w < 720 ||
        h < 520) {
      return null;
    }
    return DesktopWindowBounds(
      x: x,
      y: y,
      width: w,
      height: h,
      maximized: raw['maximized'] as bool? ?? false,
    );
  }

  static DesktopWindowBounds? tryParseJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      return tryParseMap(jsonDecode(trimmed));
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
  static const int minWidth = 360, minHeight = 320, maxWidth = 1200;
  static const int maxHeight = 1000;

  final int? x, y;
  final int width, height;

  String toJsonString() => jsonEncode(toHostMap());

  Map<String, Object?> toHostMap() => {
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
