import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

enum InkTextRole {
  titleLarge,
  titleMedium,
  bodyProse,
  bodyCompact,
  labelStrong,
  captionMeta,
  codeBlock,
}

/// 3. `InkText`: Semantic text primitive bound to Sepia Book typography & contrast tokens.
class InkText extends StatelessWidget {
  const InkText(
    this.data, {
    super.key,
    this.role = InkTextRole.bodyProse,
    this.color,
    this.maxLines,
    this.overflow,
    this.softWrap,
    this.textAlign,
    this.isHeader = false,
  });

  final String data;
  final InkTextRole role;
  final Color? color;
  final int? maxLines;
  final TextOverflow? overflow;
  final bool? softWrap;
  final TextAlign? textAlign;
  final bool isHeader;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final baseColor =
        color ??
        switch (role) {
          InkTextRole.captionMeta => theme.inkMuted,
          InkTextRole.labelStrong => theme.inkSecondary,
          _ => theme.inkPrimary,
        };
    final cfg = theme.typography;
    final styleBuilder = switch (role) {
      InkTextRole.titleLarge => BistreTypography.titleLarge,
      InkTextRole.titleMedium => BistreTypography.titleMedium,
      InkTextRole.bodyProse => BistreTypography.bodyProse,
      InkTextRole.bodyCompact => BistreTypography.bodyCompact,
      InkTextRole.labelStrong => BistreTypography.labelStrong,
      InkTextRole.captionMeta => BistreTypography.captionMeta,
      InkTextRole.codeBlock => BistreTypography.codeBlock,
    };
    final style = styleBuilder(baseColor, config: cfg);

    final boldText = MediaQuery.maybeBoldTextOf(context) ?? false;
    final effectiveStyle = !boldText
        ? style
        : style.copyWith(
            fontWeight: switch (style.fontWeight) {
              FontWeight.w400 || null => FontWeight.w600,
              FontWeight.w500 => FontWeight.w700,
              final other => other,
            },
          );

    final text = Text(
      data,
      style: effectiveStyle,
      maxLines: maxLines,
      overflow: overflow,
      softWrap: softWrap,
      textAlign: textAlign,
    );
    return isHeader ? Semantics(header: true, child: text) : text;
  }
}
