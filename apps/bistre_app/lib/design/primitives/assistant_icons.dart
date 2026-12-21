import 'package:flutter/widgets.dart';

import '../../l10n/l10n_keys.g.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';
import 'ink_primitives.dart';

/// Curated 24x24 editorial vector preset icons for assistants (`preset:<slug>`).
enum AssistantPresetIcon {
  quill('quill', L10nKey.assistantPresetQuill),
  code('code', L10nKey.assistantPresetCode),
  compass('compass', L10nKey.assistantPresetCompass),
  flask('flask', L10nKey.assistantPresetFlask),
  book('book', L10nKey.assistantPresetBook),
  palette('palette', L10nKey.assistantPresetPalette),
  owl('owl', L10nKey.assistantPresetOwl),
  leaf('leaf', L10nKey.assistantPresetLeaf),
  bolt('bolt', L10nKey.assistantPresetBolt),
  scales('scales', L10nKey.assistantPresetScales),
  globe('globe', L10nKey.assistantPresetGlobe),
  spark('spark', L10nKey.assistantPresetSpark);

  const AssistantPresetIcon(this.slug, this.labelKey);
  final String slug;
  final L10nKey labelKey;

  String get storedSlug => '${AssistantIcon.presetPrefix}$slug';
  String get assetPath => 'assets/icons/assistants/$slug.vec';

  static AssistantPresetIcon? fromStored(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (!trimmed.startsWith(AssistantIcon.presetPrefix)) return null;
    final stem = trimmed.substring(AssistantIcon.presetPrefix.length).trim();
    return values.where((item) => item.slug == stem).firstOrNull;
  }
}

/// Renders an assistant's avatar: curated `preset:<slug>` editorial `.vec`, user-chosen
/// `emoji:<grapheme>` (scoped exception in `docs/DESIGN.md` §1 & §3.5), a matching
/// offline `.vec` [LabIcon], or the default [BistreUiIcon.assistant] vector glyph.
class AssistantIcon extends StatelessWidget {
  const AssistantIcon({
    super.key,
    required this.iconSlug,
    this.size = 16,
    this.color,
  });

  static const String presetPrefix = 'preset:';
  static const String emojiPrefix = 'emoji:';

  static String? emojiFromSlug(String slug) {
    final trimmed = slug.trim();
    if (!trimmed.startsWith(emojiPrefix)) return null;
    final body = trimmed.substring(emojiPrefix.length).trim();
    return body.isEmpty ? null : body;
  }

  final String iconSlug;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final preset = AssistantPresetIcon.fromStored(iconSlug);
    if (preset != null) {
      return EngravedIcon(
        assetPath: preset.assetPath,
        semanticsLabel: '',
        size: size,
        color: color ?? BistreTheme.of(context).inkSecondary,
      );
    }
    final emoji = emojiFromSlug(iconSlug);
    if (emoji != null) {
      return SizedBox.square(
        dimension: size,
        child: Center(
          child: Text(
            emoji,
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              fontSize: size * 0.92,
              height: 1.0,
              color: color ?? BistreTheme.of(context).inkPrimary,
            ),
          ),
        ),
      );
    }
    final slug = iconSlug.trim();
    if (slug.isNotEmpty && LabIconCatalog.resolve(iconSlug: slug) != null) {
      return LabIcon(iconSlug: slug, size: size);
    }
    return BistreIcon(
      BistreUiIcon.assistant,
      size: size,
      color: color ?? BistreTheme.of(context).inkSecondary,
    );
  }
}

/// Standard close/dismiss icon button using [BistreUiIcon.close].
BistreIconButton bistreCloseButton(
  String semanticsLabel,
  VoidCallback? onPressed, {
  Key? key,
  double size = 13,
  double dimension = 28,
}) => BistreIconButton(
  key: key,
  icon: BistreUiIcon.close,
  size: size,
  dimension: dimension,
  semanticsLabel: semanticsLabel,
  onPressed: onPressed,
);
