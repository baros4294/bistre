import 'package:flutter/widgets.dart';

import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';

/// Standard width for directional start-edge semantic rubric rails in Studio ledgers.
const double kStudioRubricWidth = 2.5;

/// Viewport width threshold at which Studio row actions reveal quietly on hover/focus.
const double kStudioDesktopActionBreakpoint = 720.0;

/// Returns whether [context] is on a desktop-width surface where secondary row actions
/// should reveal quietly on hover or focus-within without layout jump.
bool isStudioDesktopWidth(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= kStudioDesktopActionBreakpoint;

/// Formats a non-negative duration in milliseconds into compact tabular telemetry.
String formatStudioDurationMs(int ms) {
  if (ms <= 0) return '';
  if (ms < 1000) return '$ms ms';
  final secs = ms / 1000.0;
  if (secs < 60.0) return '${secs.toStringAsFixed(1)}s';
  final mins = ms ~/ 60000;
  final remSecs = (ms % 60000) ~/ 1000;
  return remSecs > 0 ? '${mins}m ${remSecs}s' : '${mins}m';
}

/// Formats a signed millisecond delta (`+1.2s`, `-340 ms`, `0 ms`) for LTR tabular columns.
String formatStudioDeltaMs(int deltaMs) {
  if (deltaMs == 0) return '0 ms';
  final sign = deltaMs > 0 ? '+' : '-';
  return '$sign${formatStudioDurationMs(deltaMs.abs())}';
}

/// Formats a signed micro-USD cost delta (`+$0.006`, `-$0.004`, `$0.00`).
String formatStudioDeltaUsd(
  BistreLocalizationController l10n,
  int deltaMicros,
) {
  if (deltaMicros == 0) return formatLocalizedUsd(l10n, 0);
  final sign = deltaMicros > 0 ? '+' : '-';
  return '$sign${formatLocalizedUsd(l10n, deltaMicros.abs())}';
}

/// Formats [epochMs] as an ISO date + system-aware clock time (`YYYY-MM-DD HH:mm`
/// or `YYYY-MM-DD h:mm AM/PM`), respecting `MediaQuery.maybeAlwaysUse24HourFormatOf`
/// and defaulting to universal 24-hour format.
String formatStudioIsoTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs,
) {
  if (epochMs <= 0) return '';
  final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
  return l10n.formatIsoDateTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// Formats [epochMs] as a compact system-aware clock time (`HH:mm` or `h:mm AM/PM`),
/// respecting `MediaQuery.maybeAlwaysUse24HourFormatOf` and defaulting to 24-hour.
String formatStudioClockTime(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs,
) {
  if (epochMs <= 0) return '';
  final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
  return l10n.formatClockTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// LTR-pinned tabular-figures metric text for latency, duration, token counts, cost,
/// diff deltas, and ISO timestamps so Arabic RTL never reverses numeric units.
class StudioLtrMetricText extends StatelessWidget {
  const StudioLtrMetricText(
    this.text, {
    super.key,
    this.color,
    this.fontWeight,
    this.role = InkTextRole.captionMeta,
    this.textAlign,
  });

  final String text;
  final Color? color;
  final FontWeight? fontWeight;
  final InkTextRole role;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: InkText(
        text,
        role: role,
        color: color ?? theme.inkSecondary,
        fontWeight: fontWeight,
        tabularFigures: true,
        singleLine: true,
        textAlign: textAlign,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// Flush hairline editorial ledger row with a directional `2.5 px` start-edge
/// semantic rubric rail (`PositionedDirectional`), zero nested boxes or shadows.
class StudioRubricRow extends StatelessWidget {
  const StudioRubricRow({
    super.key,
    required this.rubricColor,
    required this.child,
    this.rubricKey,
    this.padding = const EdgeInsetsDirectional.fromSTEB(11, 7, 4, 7),
    this.rubricInset = 5.0,
    this.rubricVisible = true,
  });

  final Color rubricColor;
  final Widget child;
  final Key? rubricKey;
  final EdgeInsetsGeometry padding;
  final double rubricInset;
  final bool rubricVisible;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Padding(padding: padding, child: child),
      if (rubricVisible)
        PositionedDirectional(
          start: 0,
          top: rubricInset,
          bottom: rubricInset,
          width: kStudioRubricWidth,
          child: DecoratedBox(
            key: rubricKey,
            decoration: BoxDecoration(color: rubricColor),
          ),
        ),
    ],
  );
}

/// Right-aligned tabular telemetry row pairing a concise label with an LTR-pinned
/// numeric/timestamp readout and consistent horizontal guttering.
class StudioTelemetryRow extends StatelessWidget {
  const StudioTelemetryRow({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
    this.valueWeight,
    this.trailing,
  });

  final String label;
  final String value;
  final Color? valueColor;
  final FontWeight? valueWeight;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return bistreRow(
      [
        InkText.caption(
          label,
          color: theme.inkMuted,
          singleLine: true,
        ).flexible,
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: StudioLtrMetricText(
            value,
            color: valueColor ?? theme.inkPrimary,
            fontWeight: valueWeight ?? FontWeight.w500,
            textAlign: TextAlign.end,
          ),
        ).exp,
        ?trailing,
      ],
      spacing: 8,
      max: true,
    );
  }
}

/// GPU-composited indeterminate hairline activity rule for running Studio jobs.
/// Snaps cleanly to a static hairline under reduced motion.
class StudioLiveHairlineRule extends StatelessWidget {
  const StudioLiveHairlineRule({
    super.key,
    this.color,
    this.height = 2.0,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final Color? color;
  final double height;
  final bool reduceMotionOverride;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) => FolioProgressBar(
    progress: -1,
    color: color,
    height: height,
    borderless: true,
    reduceMotionOverride: reduceMotionOverride,
    semanticsLabel: semanticsLabel,
  );
}
