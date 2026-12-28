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

/// Formats a non-negative duration in milliseconds into localized compact telemetry.
String formatStudioDurationMs(BistreLocalizationController l10n, int ms) =>
    ms <= 0 ? '' : l10n.formatDuration(ms, showMilliseconds: true);

/// Formats a signed millisecond delta (`+1.2s`, `-340 ms`, `0 ms`) with RTL isolation.
String formatStudioDeltaMs(BistreLocalizationController l10n, int deltaMs) {
  if (deltaMs == 0) return l10n.formatDuration(0, showMilliseconds: true);
  final sign = deltaMs > 0 ? '+' : '-';
  final formatted = '$sign${formatStudioDurationMs(l10n, deltaMs.abs())}';
  return l10n.textDirection == TextDirection.rtl
      ? l10n.isolateLtr(formatted)
      : formatted;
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

/// Formats [epochMs] as an ISO date + clock time (`YYYY-MM-DD HH:mm` or
/// `YYYY-MM-DD h:mm AM/PM`), defaulting to [BistreLocalizationController.use24HourClock].
String formatStudioIsoTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs, {
  bool? use24Hour,
}) {
  if (epochMs <= 0) return '';
  return l10n.formatIsoDateTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// Formats [epochMs] as a compact clock time (`HH:mm` or `h:mm AM/PM`),
/// defaulting to [BistreLocalizationController.use24HourClock].
String formatStudioClockTime(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs, {
  bool? use24Hour,
}) {
  if (epochMs <= 0) return '';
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

/// Flush hairline ledger row with a directional `2.5 px` start-edge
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
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      spacing: 6,
      children: [
        Flexible(
          flex: 2,
          child: InkText.caption(
            label,
            color: theme.inkMuted,
            singleLine: true,
          ),
        ),
        Flexible(
          flex: 4,
          child: bistreRow([
            Flexible(
              child: StudioLtrMetricText(
                value,
                color: valueColor ?? theme.inkPrimary,
                fontWeight: valueWeight ?? FontWeight.w500,
                textAlign: TextAlign.end,
              ),
            ),
            ?trailing,
          ], spacing: 6),
        ),
      ],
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
