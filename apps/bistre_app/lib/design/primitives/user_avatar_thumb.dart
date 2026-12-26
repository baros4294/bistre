import 'dart:io';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';

/// Returns true for Windows UNC shares, mixed-slash network paths, and NT device prefixes
/// (`\\server\share`, `//server/share`, `/\server\share`, `\??\`, `\\?\`, `\\.\`,
/// `GLOBALROOT`, `Global\UNC`, case-insensitive) without touching the filesystem.
bool _isWindowsUncPath(String raw) {
  final n = raw.trim().replaceAll(r'\', '/').toLowerCase();
  if (n.startsWith('/??/') ||
      n.startsWith('//?/') ||
      n.startsWith('//./') ||
      n.contains('/globalroot/') ||
      n.endsWith('/globalroot') ||
      n.contains('/global/unc/') ||
      n.endsWith('/global/unc')) {
    return true;
  }
  return n.length >= 3 &&
      n.codeUnitAt(0) == 0x2F &&
      n.codeUnitAt(1) == 0x2F &&
      n.codeUnitAt(2) != 0x2F;
}

/// Circular local profile avatar thumbnail decoded at bounded display pixels via [ResizeImage].
/// Performs zero synchronous filesystem existence checks during build and falls back cleanly
/// to [fallbackIcon] when [path] is empty, a Windows UNC path, or unreadable.
class UserAvatarThumb extends StatelessWidget {
  const UserAvatarThumb({
    super.key,
    required this.path,
    required this.size,
    this.fallbackIcon = BistreUiIcon.assistant,
    this.fallbackColor,
  });

  final String path;
  final double size;
  final BistreUiIcon fallbackIcon;
  final Color? fallbackColor;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final decodePx = (size * dpr).round().clamp(16, 256);
    final iconColor = fallbackColor ?? theme.inkMuted;
    final fallback = fallbackIcon.glyph(
      (size * 0.52).clamp(11.0, 20.0),
      iconColor,
    );

    final trimmed = path.trim();
    final blocked = trimmed.isEmpty || _isWindowsUncPath(trimmed);
    return ClipOval(
      child: Container(
        width: size,
        height: size,
        color: theme.bgSurface,
        alignment: Alignment.center,
        child: blocked
            ? fallback
            : Image(
                image: ResizeImage(
                  FileImage(File(trimmed)),
                  width: decodePx,
                  height: decodePx,
                  policy: ResizeImagePolicy.fit,
                ),
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => fallback,
              ),
      ),
    );
  }
}
