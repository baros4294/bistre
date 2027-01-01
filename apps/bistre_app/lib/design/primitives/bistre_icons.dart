import 'dart:io';

import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'engraved_icon.dart';

export 'bistre_icon_button.dart';

/// Bistre's offline-compiled `.vec` UI icons (`assets/icons/ui/*.vec`).
enum BistreUiIcon {
  bistreMark('bistre_mark'),
  sidebar('sidebar'),
  studio('studio'),
  newChat('new_chat'),
  plus('plus'),
  pin('pin'),
  pinFilled('pin_filled'),
  search('search'),
  settings('settings'),
  send('send'),
  queue('queue'),
  stop('stop'),
  copy('copy'),
  check('check'),
  reply('reply'),
  refresh('refresh'),
  trash('trash'),
  edit('edit'),
  close('close'),
  arrowBack('arrow_back'),
  chevronStart('chevron_start'),
  chevronEnd('chevron_end'),
  chevronDown('chevron_down'),
  chevronUp('chevron_up'),
  assistant('assistant'),
  sliders('sliders'),
  globe('globe'),
  shield('shield'),
  keyboard('keyboard'),
  sun('sun'),
  moon('moon'),
  systemTheme('system_theme'),
  document('document'),
  key('key'),
  server('server'),
  eye('eye'),
  eyeOff('eye_off'),
  download('download'),
  folder('folder'),
  exportIcon('export'),
  palette('palette'),
  code('code'),
  chat('chat'),
  think('think'),
  terminal('terminal'),
  branchTree('branch_tree'),
  rewind('rewind'),
  paperclip('paperclip'),
  awake('awake'),
  mcpPlug('mcp_plug'),
  tableGrid('table_grid'),
  diagram('diagram'),
  memory('memory'),
  bookOpen('book_open'),
  info('info'),
  wrap('wrap'),
  mic('mic'),
  volume('volume'),
  audioLines('audio_lines'),
  user('user');

  const BistreUiIcon(this.fileStem);
  final String fileStem;

  String get assetPath => 'assets/icons/ui/$fileStem.vec';

  /// Horizontal directional glyphs mirror in RTL so navigation and flow cues match reading order.
  bool get mirrorsInRtl => switch (this) {
    arrowBack || chevronStart || chevronEnd || send || wrap => true,
    volume || sidebar || studio || reply || rewind || exportIcon => true,
    queue || branchTree => true,
    _ => false,
  };

  /// Shorthand for `BistreIcon(this, size: size, color: color)`.
  BistreIcon glyph([double size = 16, Color? color]) =>
      BistreIcon(this, size: size, color: color);
}

/// Renders one of Bistre's pre-compiled `.vec` UI icons tinted to the active ink color.
class BistreIcon extends StatelessWidget {
  const BistreIcon(
    this.icon, {
    super.key,
    this.size = 16,
    this.color,
    this.semanticsLabel = '',
  }) : accent = false;

  /// Renders [icon] tinted with `theme.accentBrass` so call sites stay `const`.
  const BistreIcon.accent(
    this.icon, {
    super.key,
    this.size = 16,
    this.semanticsLabel = '',
  }) : color = null,
       accent = true;

  static Widget? optional(
    BistreUiIcon? icon, {
    double size = 16,
    Color? color,
  }) => icon == null ? null : BistreIcon(icon, size: size, color: color);

  final BistreUiIcon icon;
  final double size;
  final Color? color;
  final bool accent;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final glyph = EngravedIcon(
      assetPath: icon.assetPath,
      semanticsLabel: semanticsLabel,
      // Grows with the text size (capped), so icons keep pace with the words beside them.
      size: size * iconScaleOf(context),
      color: color ?? (accent ? theme.accentBrass : theme.inkSecondary),
    );
    if (icon.mirrorsInRtl && Directionality.of(context) == TextDirection.rtl) {
      return Transform.flip(flipX: true, child: glyph);
    }
    return glyph;
  }
}

/// High-detail pure-vector sculpted Bistre brand icon rendered directly from
/// `assets/icons/bistre_icon.vec` via [EngravedIcon] with zero raster PNG fallback.
class BistreBrandMark extends StatelessWidget {
  const BistreBrandMark({
    super.key,
    required this.size,
    this.semanticsLabel = '',
    this.framed = true,
  });

  final double size;
  final String semanticsLabel;
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final radius = BorderRadius.circular(size * 0.22);
    Widget mark = EngravedIcon(
      assetPath: 'assets/icons/bistre_icon.vec',
      semanticsLabel: semanticsLabel,
      size: size,
    );
    if (framed && !theme.reducedEffects) {
      mark = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
                alpha: theme.isDark ? 0.44 : 0.14,
              ),
              blurRadius: size >= 44 ? 10 : 4,
              offset: Offset(0, size >= 44 ? 3.5 : 1.5),
            ),
          ],
        ),
        child: mark,
      );
    }
    return mark;
  }
}

/// Entry describing one offline-compiled AI lab/provider `.vec` mark.
@immutable
class LabIconEntry {
  const LabIconEntry({
    required this.slug,
    required this.displayName,
    this.isMonochromeBrand = false,
  });
  final String slug, displayName;
  final bool isMonochromeBrand;
  String get assetPath => 'assets/icons/labs/$slug.vec';
}

/// Pure offline registry of 6 pre-compiled `.vec` AI lab icons for the built-in providers.
class LabIconCatalog {
  const LabIconCatalog._();

  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(
    '*openai:OpenAI,gemini:Gemini,google:Google,claude:Claude,'
            '*anthropic:Anthropic,openrouter:OpenRouter'
        .split(',')
        .map((e) {
          final mono = e.startsWith('*');
          final parts = (mono ? e.substring(1) : e).split(':');
          return LabIconEntry(
            slug: parts[0],
            displayName: parts[1],
            isMonochromeBrand: mono,
          );
        }),
  );

  static final Map<String, LabIconEntry> _bySlug = {
    for (final e in all) e.slug: e,
  };

  /// Resolves an opaque local icon slug, provider dialect, provider name, or model ID
  /// to a bundled offline `.vec` entry.
  static LabIconEntry? resolve({
    String? iconSlug,
    String? dialect,
    String? providerName,
    String? modelId,
  }) {
    final s = iconSlug?.trim().toLowerCase() ?? '';
    if (s.isNotEmpty && _bySlug.containsKey(s)) return _bySlug[s];

    final d = dialect?.trim().toLowerCase() ?? '';
    final dialectProbe = d == 'custom_openai' ? '' : d;
    final probe = '${modelId ?? ''} ${providerName ?? ''} $dialectProbe'
        .toLowerCase();
    for (final entry in _probeAliases) {
      if (probe.contains(entry.$1)) return _bySlug[entry.$2];
    }
    return probe.contains('gpt-') ||
            _oSeries.hasMatch(modelId?.toLowerCase() ?? '')
        ? _bySlug['openai']
        : null;
  }

  static final List<(String, String)> _probeAliases =
      'claude,anthropic:claude,gemini,google,openrouter,openai'
          .split(',')
          .map((e) {
            final p = e.split(':');
            return (p[0], p.length > 1 ? p[1] : p[0]);
          })
          .toList(growable: false);

  /// An `o1`/`o3`/`o4` model id (optionally after a `vendor/` prefix), never a name that
  /// merely contains those letters ("solo1", "pro3").
  static final RegExp _oSeries = RegExp(r'(?:^|/)o[134](?:$|[-_.])');
}

/// Renders an authentic full-color (or theme-adaptive monochrome brand) AI lab icon,
/// with optional user-provided local `.png`/`.webp` custom image support.
class LabIcon extends StatelessWidget {
  const LabIcon({
    super.key,
    this.iconSlug,
    this.customIconPath,
    this.dialect,
    this.providerName,
    this.modelId,
    this.size = 18,
    this.framed = false,
  });

  final String? iconSlug, customIconPath, dialect, providerName, modelId;
  final double size;
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final customPath = customIconPath?.trim() ?? '';
    final Widget mark = customPath.isNotEmpty && !isWindowsUncPath(customPath)
        ? ClipRRect(
            borderRadius: BistreRadius.tiny,
            child: Image.file(
              File(customPath),
              width: size,
              height: size,
              cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                  .ceil(),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) =>
                  BistreIcon(BistreUiIcon.server, size: size),
            ),
          )
        : switch (LabIconCatalog.resolve(
            iconSlug: iconSlug,
            dialect: dialect,
            providerName: providerName,
            modelId: modelId,
          )) {
            final entry? => EngravedIcon(
              assetPath: entry.assetPath,
              semanticsLabel: entry.displayName,
              size: size,
              color: entry.isMonochromeBrand ? theme.inkPrimary : null,
            ),
            null => BistreUiIcon.server.glyph(size, theme.inkSecondary),
          };
    if (!framed) return mark;
    return SizedBox.square(
      dimension: size + 12,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.control,
        border: theme.borderHairline,
        child: mark.centered,
      ),
    );
  }
}

/// Returns true for Windows UNC shares, mixed-slash network paths, and NT device prefixes
/// (`\\server\share`, `//server/share`, `/\server\share`, `\??\`, `\\?\`, `\\.\`,
/// `GLOBALROOT`, `Global\UNC`, case-insensitive) without touching the filesystem.
bool isWindowsUncPath(String raw) {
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
    final fallback = fallbackIcon.glyph(
      (size * 0.52).clamp(11.0, 20.0),
      fallbackColor ?? theme.inkMuted,
    );
    final trimmed = path.trim();
    return ClipOval(
      child: Container(
        width: size,
        height: size,
        color: theme.bgSurface,
        alignment: Alignment.center,
        child: trimmed.isEmpty || isWindowsUncPath(trimmed)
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
