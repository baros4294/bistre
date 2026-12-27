import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_text_style.dart';

/// 3. `InkText`: Semantic text primitive bound to Sepia Book typography & contrast tokens.
class InkText extends StatelessWidget {
  const InkText(
    this.data, {
    super.key,
    this.role = InkTextRole.bodyProse,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  });

  const InkText.caption(
    this.data, {
    super.key,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.captionMeta;

  const InkText.label(
    this.data, {
    super.key,
    this.color,
    this.maxLines,
    this.overflow,
    this.softWrap,
    this.singleLine = false,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.labelStrong,
       fontWeight = null,
       textAlign = null;

  const InkText.compact(
    this.data, {
    super.key,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = false,
    this.tabularFigures = false,
  }) : role = InkTextRole.bodyCompact;

  const InkText.title(
    this.data, {
    super.key,
    this.color,
    this.singleLine = false,
    this.textAlign,
    this.textDirection,
    this.isHeader = true,
    this.tabularFigures = false,
  }) : role = InkTextRole.titleMedium,
       fontWeight = null,
       maxLines = null,
       overflow = null,
       softWrap = null;

  final String data;
  final InkTextRole role;
  final Color? color;
  final FontWeight? fontWeight;
  final int? maxLines;
  final TextOverflow? overflow;
  final bool singleLine, isHeader, tabularFigures;
  final bool? softWrap;
  final TextAlign? textAlign;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      data,
      style: resolveInkTextStyle(
        role,
        BistreTheme.of(context),
        color: color,
        boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
        fontWeight: fontWeight,
        tabularFigures: tabularFigures,
      ),
      maxLines: maxLines ?? (singleLine ? 1 : null),
      overflow: overflow ?? (singleLine ? TextOverflow.ellipsis : null),
      softWrap: softWrap,
      textAlign: textAlign,
      textDirection:
          textDirection ??
          (role == InkTextRole.codeBlock || role == InkTextRole.kbdKey
              ? TextDirection.ltr
              : null),
    );
    return isHeader ? Semantics(header: true, child: text) : text;
  }
}

/// Renders a `+`-separated keyboard shortcut combo as compact keycap pills.
Widget buildPaletteKeycaps(BistreThemeData theme, String combo) {
  final fill = theme.reducedEffects
      ? theme.bgElevated
      : BistreHsv.blendOver(
          theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.65),
          theme.bgElevated,
        );
  final border = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final bevel = theme.reducedEffects
      ? null
      : <BoxShadow>[
          BoxShadow(
            color: (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
              alpha: theme.isDark ? 0.42 : 0.10,
            ),
            offset: const Offset(0, 1),
          ),
        ];
  return Directionality(
    textDirection: TextDirection.ltr,
    child: bistreRow([
      for (final k in combo.split('+'))
        DecoratedBox(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.chip,
            borderColor: border,
            boxShadow: bevel,
          ),
          child: BistreSpacing.xy(6.5, 2.5).pad(
            InkText(k, role: InkTextRole.kbdKey, color: theme.inkSecondary),
          ),
        ),
    ], spacing: 3),
  );
}
