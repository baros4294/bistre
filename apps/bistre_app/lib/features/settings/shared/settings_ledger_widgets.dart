import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';

/// Standard width for directional start-edge semantic rubric rails in Settings ledgers.
const double kSettingsLedgerRubricWidth = 2.5;

/// Formats [epochMs] as an ISO date + system-aware clock time (`YYYY-MM-DD HH:mm`
/// or `YYYY-MM-DD h:mm AM/PM`), respecting `MediaQuery.maybeAlwaysUse24HourFormatOf`.
String formatSystemIsoTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs,
) {
  final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
  return l10n.formatIsoDateTime(
    DateTime.fromMillisecondsSinceEpoch(epochMs),
    use24Hour: use24Hour,
  );
}

/// LTR-pinned tabular-figures metric text for timestamps, byte sizes, latencies, and counts.
class SettingsLtrMetricText extends StatelessWidget {
  const SettingsLtrMetricText(
    this.text, {
    super.key,
    this.color,
    this.fontWeight,
    this.role = InkTextRole.captionMeta,
  });

  final String text;
  final Color? color;
  final FontWeight? fontWeight;
  final InkTextRole role;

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
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// Flush hairline editorial ledger row with a directional 2.5 px start-edge
/// semantic rubric rail (`PositionedDirectional`), zero nested boxes or drop shadows.
class SettingsRubricRow extends StatelessWidget {
  const SettingsRubricRow({
    super.key,
    required this.rubricColor,
    required this.child,
    this.rubricKey,
    this.padding = const EdgeInsetsDirectional.fromSTEB(12, 8, 0, 8),
    this.rubricInset = 6.0,
  });

  final Color rubricColor;
  final Widget child;
  final Key? rubricKey;
  final EdgeInsetsGeometry padding;
  final double rubricInset;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Padding(padding: padding, child: child),
      PositionedDirectional(
        start: 0,
        top: rubricInset,
        bottom: rubricInset,
        width: kSettingsLedgerRubricWidth,
        child: DecoratedBox(
          key: rubricKey,
          decoration: BoxDecoration(color: rubricColor),
        ),
      ),
    ],
  );
}

/// GPU-composited indeterminate hairline activity rule for live probes and
/// maintenance operations. Snaps cleanly to a static hairline under reduced motion.
class LiveHairlineActivityRule extends StatelessWidget {
  const LiveHairlineActivityRule({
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

/// Quiet borderless secondary action (`EngravedButton(borderless: true, quiet: true)`)
/// with VSYNC check/completion micro-motion and `Semantics(liveRegion: true)` feedback.
class SettingsQuietActionButton extends StatefulWidget {
  const SettingsQuietActionButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.confirmedLabel,
    this.icon,
    this.iconColor,
    this.reduceMotionOverride = false,
  });

  final String label;
  final String? confirmedLabel;
  final BistreUiIcon? icon;
  final Color? iconColor;
  final Future<void> Function()? onPressed;
  final bool reduceMotionOverride;

  @override
  State<SettingsQuietActionButton> createState() =>
      _SettingsQuietActionButtonState();
}

class _SettingsQuietActionButtonState extends State<SettingsQuietActionButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _confirmCtrl =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1100),
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          setState(() => _confirmed = false);
        }
      });
  bool _confirmed = false;

  @override
  void dispose() {
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _handlePress() async {
    final fn = widget.onPressed;
    if (fn == null) return;
    await fn();
    if (!mounted) return;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    setState(() => _confirmed = true);
    if (reduced) {
      _confirmCtrl.value = 1.0;
    } else {
      await _confirmCtrl.forward(from: 0.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final activeLabel = _confirmed && widget.confirmedLabel != null
        ? widget.confirmedLabel!
        : widget.label;
    final button = EngravedButton(
      label: activeLabel,
      compact: true,
      borderless: true,
      quiet: true,
      icon: _confirmed ? BistreUiIcon.check : widget.icon,
      iconColor: _confirmed ? theme.statusOk : widget.iconColor,
      onPressed: widget.onPressed == null ? null : _handlePress,
    );
    if (!_confirmed || widget.confirmedLabel == null) return button;
    return Semantics(
      liveRegion: true,
      label: widget.confirmedLabel,
      child: button,
    );
  }
}
