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
