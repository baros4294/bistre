import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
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

/// Returns the directional start-edge rail color for an effective tool permission.
Color resolvePermissionPolicyRailColor(
  BistreThemeData theme,
  String effectivePermission,
) => theme.reducedEffects
    ? theme.borderControl
    : resolveAgentPermissionBaseColor(theme, effectivePermission);

/// Recessed hairline search field with a localized [ListenableBuilder] focus
/// scope, optional clear button, and LTR-pinned tabular matched/total counter.
class SettingsLedgerSearchField extends StatelessWidget {
  const SettingsLedgerSearchField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.placeholder,
    required this.semanticsLabel,
    required this.clearSemanticsLabel,
    required this.visibleCount,
    required this.totalCount,
    required this.onChanged,
    required this.onClear,
    this.inputKey,
    this.countKey,
    this.compact = false,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query, placeholder, semanticsLabel, clearSemanticsLabel;
  final int visibleCount, totalCount;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;
  final Key? inputKey, countKey;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final countText = query.trim().isEmpty
        ? '$totalCount'
        : '$visibleCount / $totalCount';
    return bistreRow(
      [
        ListenableBuilder(
          listenable: focusNode,
          builder: (_, child) {
            final focused = focusNode.hasFocus;
            final fill = focused || theme.reducedEffects
                ? theme.bgElevated
                : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
            final border = focused
                ? theme.accentBrass
                : (theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline);
            return EaseDecoration(
              decoration: bistreBox(
                color: fill,
                radius: BistreRadius.control,
                borderColor: border,
                borderWidth: focused ? 1.5 : 1,
              ),
              child: BistreSpacing.xy(compact ? 8 : 10, compact ? 5 : 6).pad(
                bistreRow([
                  BistreUiIcon.search.glyph(
                    compact ? 12 : 13,
                    focused ? theme.accentBrass : theme.inkSecondary,
                  ),
                  SizedBox(width: compact ? 6 : 8),
                  child!,
                ], max: true),
              ),
            );
          },
          child: bistreRow([
            QuillInput(
              key: inputKey,
              controller: controller,
              focusNode: focusNode,
              placeholder: placeholder,
              semanticsLabel: semanticsLabel,
              maxLines: 1,
              submitOnEnter: false,
              frameless: true,
              showFocusBorder: false,
              onSubmitted: () {},
              onChanged: onChanged,
            ).exp,
            if (query.isNotEmpty)
              bistreCloseButton(
                clearSemanticsLabel,
                onClear,
                size: compact ? 11 : 12,
                dimension: compact ? 22 : 24,
              ),
          ], max: true).exp,
        ).exp,
        Directionality(
          textDirection: TextDirection.ltr,
          child: SettingsLtrMetricText(
            countText,
            key: countKey,
            color: theme.inkMuted,
          ),
        ),
      ],
      spacing: compact ? BistreSpacing.s8 : BistreSpacing.s12,
      max: true,
    );
  }
}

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

/// Flush hairline ledger row with clean vertical rhythm and zero vertical accent bars.
class SettingsRubricRow extends StatelessWidget {
  const SettingsRubricRow({
    super.key,
    required this.rubricColor,
    required this.child,
    this.rubricKey,
    this.padding = const EdgeInsetsDirectional.fromSTEB(0, 8, 0, 8),
    this.rubricInset = 6.0,
  });

  final Color rubricColor;
  final Widget child;
  final Key? rubricKey;
  final EdgeInsetsGeometry padding;
  final double rubricInset;

  @override
  Widget build(BuildContext context) {
    final content = Padding(padding: padding, child: child);
    return rubricKey == null
        ? content
        : KeyedSubtree(key: rubricKey, child: content);
  }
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
