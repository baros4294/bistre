import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import '../theme/lazy_font_gate.dart';
import 'bistre_keycap.dart';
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

  const InkText.editorial(
    this.data, {
    super.key,
    this.role = InkTextRole.editorialDisplay,
    this.color,
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.singleLine = false,
    this.softWrap,
    this.textAlign,
    this.textDirection,
    this.isHeader = true,
    this.tabularFigures = false,
  });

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
    if (role == InkTextRole.codeBlock && !LazyFontGate.mono.isLoaded) {
      unawaited(LazyFontGate.mono.ensureLoaded());
    }
    LazyFontGate.ensureArabicForText(data);
    final effectiveDirection =
        textDirection ??
        (role == InkTextRole.codeBlock || role == InkTextRole.kbdKey
            ? TextDirection.ltr
            : null);
    final isRtl =
        (effectiveDirection ?? Directionality.maybeOf(context)) ==
        TextDirection.rtl;
    final text = Text(
      data,
      style: resolveInkTextStyle(
        role,
        BistreTheme.of(context),
        color: color,
        boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
        fontWeight: fontWeight,
        tabularFigures: tabularFigures,
        isRtl: isRtl,
      ),
      maxLines: maxLines ?? (singleLine ? 1 : null),
      overflow: overflow ?? (singleLine ? TextOverflow.ellipsis : null),
      softWrap: softWrap,
      textAlign: textAlign,
      textDirection: effectiveDirection,
    );
    return isHeader ? Semantics(header: true, child: text) : text;
  }
}

/// Renders a `+`-separated keyboard shortcut combo as engraved tabular Inter keycaps.
Widget buildPaletteKeycaps(
  BistreThemeData theme,
  String combo, {
  bool highlighted = false,
  String query = '',
  bool compact = true,
}) => BistreKeycapGroup(
  combo: combo,
  highlighted: highlighted,
  query: query,
  compact: compact,
  reduceMotionOverride: theme.reducedEffects,
);
