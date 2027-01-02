import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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

/// Unified responsive toolbar for Settings ledgers (Providers, MCP, Memory,
/// Schedules, Shortcuts): optional primary `+ Add` and outlined secondary actions,
/// flex-width [BistreSearchField], optional single filter dropdown, and one
/// non-duplicated tabular count readout.
class SettingsLedgerToolbar extends StatelessWidget {
  const SettingsLedgerToolbar({
    super.key,
    this.primaryAction,
    this.secondaryActions = const <Widget>[],
    this.searchController,
    this.searchFocusNode,
    this.searchPlaceholder,
    this.searchSemanticsLabel,
    this.searchInputKey,
    this.searchClearKey,
    this.counterKey,
    this.onSearchChanged,
    this.onSearchClear,
    this.filterBuilder,
    this.visibleCount,
    this.totalCount,
    this.isFiltered = false,
    this.showSearch = true,
  });

  final Widget? primaryAction;
  final List<Widget> secondaryActions;
  final TextEditingController? searchController;
  final FocusNode? searchFocusNode;
  final String? searchPlaceholder, searchSemanticsLabel;
  final Key? searchInputKey, searchClearKey, counterKey;
  final ValueChanged<String>? onSearchChanged;
  final VoidCallback? onSearchClear;
  final Widget Function(bool fullWidth)? filterBuilder;
  final int? visibleCount, totalCount;
  final bool isFiltered, showSearch;

  String? _countText() {
    final total = totalCount;
    if (total == null || total <= 0) return null;
    final visible = visibleCount;
    if (isFiltered && visible != null) return '$visible / $total';
    return '$total';
  }

  Widget _buildSearch(BistreLocalizationController l10n, String? countText) =>
      BistreSearchField(
        controller: searchController!,
        focusNode: searchFocusNode!,
        inputKey: searchInputKey,
        clearKey: searchClearKey,
        counterKey: counterKey,
        counterText: countText,
        placeholder:
            searchPlaceholder ?? l10n.t(L10nKey.settingsSearchPlaceholder),
        semanticsLabel:
            searchSemanticsLabel ??
            searchPlaceholder ??
            l10n.t(L10nKey.settingsSearchPlaceholder),
        clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
        compact: true,
        onChanged: onSearchChanged,
        onClear: onSearchClear,
      );

  Widget _buildActionsBand(
    BistreThemeData theme, {
    required bool hasSearch,
    required String? countText,
  }) {
    final actions = (primaryAction != null || secondaryActions.isNotEmpty)
        ? BistreActionBar(primary: primaryAction, secondary: secondaryActions)
        : null;
    if (hasSearch || (filterBuilder == null && countText == null)) {
      return actions ?? const SizedBox.shrink();
    }
    final showStandaloneCount =
        countText != null && (filterBuilder == null || isFiltered);
    final meta = bistreWrap(
      [
        if (filterBuilder case final buildFilter?) buildFilter(false),
        if (showStandaloneCount)
          SettingsLtrMetricText(
            countText,
            key: counterKey,
            color: theme.inkMuted,
            fontWeight: FontWeight.w600,
          ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      center: true,
    );
    return actions == null
        ? meta
        : bistreWrap(
            [actions, meta],
            spacing: BistreSpacing.s12,
            runSpacing: BistreSpacing.s8,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasSearch =
        showSearch && searchController != null && searchFocusNode != null;
    final countText = _countText();
    final hasActionsRow =
        primaryAction != null ||
        secondaryActions.isNotEmpty ||
        (!hasSearch && (filterBuilder != null || countText != null));

    return LayoutBuilder(
      builder: (context, constraints) {
        final stackFilter =
            constraints.maxWidth < BistreBreakpoints.compactPane ||
            textScaleOf(context) >= 1.3;
        return bistreColumn([
          if (hasActionsRow)
            _buildActionsBand(
              theme,
              hasSearch: hasSearch,
              countText: countText,
            ),
          if (hasSearch)
            if (filterBuilder case final buildFilter?)
              stackFilter
                  ? bistreColumn([
                      _buildSearch(l10n, countText),
                      buildFilter(true),
                    ], spacing: BistreSpacing.s8)
                  : bistreRow(
                      [_buildSearch(l10n, countText).exp, buildFilter(false)],
                      spacing: BistreSpacing.s12,
                      max: true,
                    )
            else
              _buildSearch(l10n, countText),
        ], spacing: 10);
      },
    );
  }
}
