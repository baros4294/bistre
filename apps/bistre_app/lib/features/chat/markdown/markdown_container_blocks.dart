import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_streaming_body.dart' show MarkdownBlockBuilder;

/// Builds a Markdown blockquote or localized GFM callout block with a
/// directional 2.5 px start-edge rule and open vertical spacing.
Widget buildMarkdownBlockQuote(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n, {
  required CalloutKind? callout,
  required List<DisplayBlock> blocks,
  required TextStyle baseStyle,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) {
  final calloutKey = switch (callout) {
    CalloutKind.note => L10nKey.chatCalloutNote,
    CalloutKind.tip => L10nKey.chatCalloutTip,
    CalloutKind.important => L10nKey.chatCalloutImportant,
    CalloutKind.warning => L10nKey.chatCalloutWarning,
    CalloutKind.caution => L10nKey.chatCalloutCaution,
    CalloutKind.unknown || null => null,
  };
  final isCallout = calloutKey != null;
  final quoteStyle = baseStyle.copyWith(
    color: theme.inkSecondary,
    fontStyle: isCallout ? null : FontStyle.italic,
  );
  final accent = switch (callout) {
    CalloutKind.tip => theme.statusOk,
    CalloutKind.important => theme.accentWax,
    CalloutKind.warning => theme.statusWarn,
    CalloutKind.caution => theme.statusErr,
    CalloutKind.note || CalloutKind.unknown || null => theme.accentBrass,
  };
  final calloutIcon = switch (callout) {
    CalloutKind.tip => BistreUiIcon.think,
    CalloutKind.warning || CalloutKind.caution => BistreUiIcon.shield,
    CalloutKind.note || CalloutKind.important => BistreUiIcon.info,
    CalloutKind.unknown || null => null,
  };
  final calloutWash = isCallout
      ? theme.surfaceWash(
          accent,
          darkAlpha: 0.09,
          lightAlpha: 0.05,
          blendOver: theme.bgCanvas,
          highContrastSurface: theme.bgSurface,
        )
      : null;
  final calloutInk = isCallout
      ? BistreAccentOption.readableInk(
          accent,
          <Color>[calloutWash!],
          theme.inkPrimary,
          minRatio: theme.reducedEffects ? 7.0 : 4.5,
        )
      : accent;
  final railColor = isCallout
      ? calloutInk
      : (theme.reducedEffects
            ? theme.borderControl
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.64 : 0.54));

  Widget content = Padding(
    padding: isCallout
        ? const EdgeInsetsDirectional.fromSTEB(18, 10, 12, 10)
        : const EdgeInsetsDirectional.fromSTEB(18, 3, 4, 3),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: isCallout ? 7 : 8,
      children: [
        if (calloutKey != null)
          bistreRow([
            if (calloutIcon != null) calloutIcon.glyph(13, calloutInk),
            Text(
              l10n?.t(calloutKey) ?? '#${calloutKey.index}',
              style:
                  BistreTypography.labelStrong(
                    calloutInk,
                    config: theme.typography,
                    isRtl: Directionality.maybeOf(context) == TextDirection.rtl,
                  ).copyWith(
                    letterSpacing:
                        Directionality.maybeOf(context) == TextDirection.rtl
                        ? 0.0
                        : 0.35,
                  ),
            ).flexible,
          ], spacing: 6),
        for (final child in blocks)
          if (blockBuilder(context, theme, l10n, child, quoteStyle, gap: gap)
              case final w?)
            w,
      ],
    ),
  );
  if (calloutWash != null) {
    final hcRule = BorderSide(color: theme.borderControl);
    content = DecoratedBox(
      decoration: BoxDecoration(
        color: calloutWash,
        border: theme.reducedEffects
            ? Border(top: hcRule, bottom: hcRule)
            : null,
      ),
      child: content,
    );
  }
  return Stack(
    children: [
      content,
      PositionedDirectional(
        start: 0,
        top: isCallout ? 0 : 2,
        bottom: isCallout ? 0 : 2,
        width: 2.5,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: railColor,
            borderRadius: BorderRadius.circular(1.25),
          ),
        ),
      ),
    ],
  );
}

/// Builds an ordered, unordered, or GFM task list block with aligned hanging indents.
Widget buildMarkdownList(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n, {
  required bool ordered,
  required int start,
  required List<DisplayListItem> items,
  required TextStyle baseStyle,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) {
  final hasTask = items.any((item) => item.checked != null);
  final fontSize = baseStyle.fontSize ?? theme.typography.baseFontSizePx;
  final scaledFontSize = MediaQuery.textScalerOf(context).scale(fontSize);
  final scale = (scaledFontSize / 14.0).clamp(0.85, 3.0);
  final maxNum = start + (items.isEmpty ? 0 : items.length - 1);
  final digits = maxNum.toString().length;
  final markerWidth = hasTask
      ? 20.0 * scale
      : (ordered
            ? (digits <= 1
                      ? 22.0
                      : digits == 2
                      ? 30.0
                      : 38.0) *
                  scale
            : 14.0 * scale);
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: 7,
    children: [
      for (var i = 0; i < items.length; i++)
        _buildListItem(
          context,
          theme,
          l10n,
          items[i],
          baseStyle,
          ordered: ordered,
          number: start + i,
          markerWidth: markerWidth,
          fontSize: fontSize,
          gap: gap,
          blockBuilder: blockBuilder,
        ),
    ],
  );
}

Widget _buildListItem(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  DisplayListItem item,
  TextStyle baseStyle, {
  required bool ordered,
  required int number,
  required double markerWidth,
  required double fontSize,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) {
  final lineHeight = fontSize * (baseStyle.height ?? 1.5);
  final itemStyle = item.checked == true
      ? baseStyle.copyWith(
          color: theme.inkSecondary,
          decoration: TextDecoration.lineThrough,
          decorationColor: theme.inkMuted,
        )
      : baseStyle;
  final Widget markerWidget;
  if (item.checked case final checked?) {
    final boxSide = (fontSize * 1.05).clamp(14.0, 22.0);
    final topPad = ((lineHeight - boxSide) * 0.5).clamp(2.0, 10.0);
    markerWidget = Semantics(
      checked: checked,
      child: SizedBox(
        width: markerWidth,
        child: Padding(
          padding: EdgeInsetsDirectional.only(top: topPad),
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: CustomPaint(
              size: Size.square(boxSide),
              painter: _TaskCheckboxPainter(
                checked: checked,
                fillColor: theme.accentBrass,
                checkColor: theme.onAccentWax,
                borderColor: theme.borderControl,
              ),
            ),
          ),
        ),
      ),
    );
  } else if (ordered) {
    final markerStyle = baseStyle.copyWith(
      color: theme.inkMuted,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    markerWidget = SizedBox(
      width: markerWidth,
      child: Text(
        '$number.',
        textAlign: TextAlign.end,
        textDirection: TextDirection.ltr,
        style: markerStyle,
      ),
    );
  } else {
    markerWidget = SizedBox(
      width: markerWidth,
      child: Text(
        '\u2022',
        textAlign: TextAlign.end,
        style: baseStyle.copyWith(
          color: theme.accentBrass,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsetsDirectional.only(end: 10),
        child: markerWidget,
      ),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: [
            for (final child in item.blocks)
              if (blockBuilder(context, theme, l10n, child, itemStyle, gap: gap)
                  case final w?)
                w,
          ],
        ),
      ),
    ],
  );
}

final class _TaskCheckboxPainter extends CustomPainter {
  const _TaskCheckboxPainter({
    required this.checked,
    required this.fillColor,
    required this.checkColor,
    required this.borderColor,
  });

  final bool checked;
  final Color fillColor, checkColor, borderColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Rect.fromLTWH(0.75, 0.75, size.width - 1.5, size.height - 1.5);
    final rrect = RRect.fromRectAndRadius(
      rect,
      Radius.circular((size.width * 0.24).clamp(3.0, 5.0)),
    );
    if (checked) {
      canvas.drawRRect(rrect, Paint()..color = fillColor);
      final w = size.width;
      final h = size.height;
      final checkPath = Path()
        ..moveTo(w * 0.26, h * 0.52)
        ..lineTo(w * 0.43, h * 0.70)
        ..lineTo(w * 0.75, h * 0.32);
      canvas.drawPath(
        checkPath,
        Paint()
          ..color = checkColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = (w * 0.125).clamp(1.5, 2.4)
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    } else {
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = borderColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.35,
      );
    }
  }

  @override
  bool shouldRepaint(_TaskCheckboxPainter oldDelegate) =>
      oldDelegate.checked != checked ||
      oldDelegate.fillColor != fillColor ||
      oldDelegate.checkColor != checkColor ||
      oldDelegate.borderColor != borderColor;
}

/// Collapsible `<details><summary>` disclosure block inside Markdown prose.
class MarkdownDetailsBlock extends StatefulWidget {
  const MarkdownDetailsBlock({
    super.key,
    required this.summary,
    required this.baseStyle,
    required this.bodyBuilder,
  });

  final String summary;
  final TextStyle baseStyle;
  final WidgetBuilder bodyBuilder;

  @override
  State<MarkdownDetailsBlock> createState() => _MarkdownDetailsBlockState();
}

class _MarkdownDetailsBlockState extends State<MarkdownDetailsBlock> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final summary = widget.summary.isEmpty
        ? (l10n?.t(L10nKey.chatDetailsDefaultSummary) ?? 'Details')
        : widget.summary;
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        AdaptiveTapTarget(
          child: PressableArea(
            label: summary,
            expanded: _open,
            onPressed: () => setState(() => _open = !_open),
            child: BistreSpacing.symV(3).pad(
              bistreRow(
                [
                  VSyncDisclosureChevron(
                    open: _open,
                    size: 12,
                    color: theme.inkMuted,
                  ),
                  Text(
                    summary,
                    style: widget.baseStyle.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ).exp,
                ],
                spacing: 6,
                max: true,
              ),
            ),
          ),
        ),
        DisclosureReveal(
          open: _open,
          childBuilder: (ctx) => Stack(
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 18, top: 6),
                child: widget.bodyBuilder(ctx),
              ),
              PositionedDirectional(
                start: 5,
                top: 8,
                bottom: 2,
                width: 1.5,
                child: ColoredBox(color: railColor),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
