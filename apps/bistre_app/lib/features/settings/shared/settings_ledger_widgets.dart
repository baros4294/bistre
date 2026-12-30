import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';

/// Closed permission policy states for Agent and MCP tool lists.
enum AgentPermissionPolicy { allow, off, ask }

/// Parses a persisted permission string into its closed [AgentPermissionPolicy].
AgentPermissionPolicy parseAgentPermissionPolicy(String raw) => switch (raw) {
  'allow' => AgentPermissionPolicy.allow,
  'off' => AgentPermissionPolicy.off,
  _ => AgentPermissionPolicy.ask,
};

/// Resolves the raw semantic policy color (before High Contrast promotion).
Color resolveAgentPermissionBaseColor(
  BistreThemeData theme,
  String effectivePermission,
) => switch (parseAgentPermissionPolicy(effectivePermission)) {
  AgentPermissionPolicy.allow => theme.statusOk,
  AgentPermissionPolicy.off => theme.inkMuted,
  AgentPermissionPolicy.ask => theme.accentBrass,
};

/// Formats [epochMs] as an ISO date + clock time (`YYYY-MM-DD HH:mm`
/// or `YYYY-MM-DD h:mm AM/PM`), respecting [BistreLocalizationController.use24HourClock].
String formatSystemIsoTimestamp(
  BuildContext context,
  BistreLocalizationController l10n,
  int epochMs,
) => l10n.formatIsoDateTime(DateTime.fromMillisecondsSinceEpoch(epochMs));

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
  static const Duration _kConfirmHoldDuration = Duration(milliseconds: 1100);

  late final AnimationController _confirmCtrl =
      AnimationController(vsync: this, duration: _kConfirmHoldDuration)
        ..addStatusListener((status) {
          if (status == AnimationStatus.completed && mounted) {
            setState(() => _confirmed = false);
          }
        });
  Timer? _reducedResetTimer;
  bool _confirmed = false;

  @override
  void dispose() {
    _reducedResetTimer?.cancel();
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
    _reducedResetTimer?.cancel();
    setState(() => _confirmed = true);
    if (reduced) {
      _confirmCtrl.stop();
      _reducedResetTimer = Timer(_kConfirmHoldDuration, () {
        if (mounted) setState(() => _confirmed = false);
      });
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
