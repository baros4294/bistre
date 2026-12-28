import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';

/// Vertical drill-down row inside a [BistreSettingsSection]: optional leading icon,
/// label, optional muted description, and trailing `chevronEnd` (zero nested card borders).
class SettingsDrilldownRow extends StatelessWidget {
  const SettingsDrilldownRow({
    super.key,
    required this.label,
    required this.onTap,
    this.description,
    this.icon,
    this.anchorKey,
  });

  final String label;
  final String? description, anchorKey;
  final BistreUiIcon? icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final tile = buildSettingsHoverTile(
      label: label,
      borderRadius: BorderRadius.zero,
      onTap: onTap,
      builder: (_, hovered) => bistrePanel(
        hovered ? theme.hoverTint : null,
        padding: BistreSpacing.xy(
          icon == null ? BistreSpacing.s4 : BistreSpacing.s16,
          13,
        ),
        child: bistreRow(
          [
            if (icon case final lead?)
              SizedBox.square(
                dimension: 32,
                child: bistrePanel(
                  BistreHsv.blendOver(
                    theme.accentBrass.withValues(
                      alpha: theme.isDark ? 0.14 : 0.08,
                    ),
                    theme.bgSurface,
                  ),
                  radius: BistreRadius.control,
                  border: theme.reducedEffects ? theme.borderControl : null,
                  child: lead.glyph(15, theme.accentBrass).centered,
                ),
              ),
            bistreColumn(
              [
                InkText.compact(
                  label,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                ),
                if (description != null && description!.isNotEmpty)
                  InkText.caption(description!, color: theme.inkMuted),
              ],
              spacing: 2,
              start: true,
            ).exp,
            BistreUiIcon.chevronEnd.glyph(14, theme.inkMuted),
          ],
          spacing: BistreSpacing.s12,
          max: true,
        ),
      ).constrain(minHeight: minTapTarget),
    );
    return anchorKey == null
        ? tile
        : BistreSettingAnchor(anchorKey: anchorKey!, child: tile);
  }
}

/// Shared hover + press-feedback + keyboard-accessible row wrapper for Settings items.
Widget buildSettingsHoverTile({
  Key? key,
  FocusNode? focusNode,
  required String label,
  required VoidCallback onTap,
  required Widget Function(BuildContext context, bool hovered) builder,
  BorderRadius borderRadius = BistreRadius.control,
  bool? selected,
  bool? excludeSemantics,
  String? semanticsValue,
  bool repaintBoundary = false,
}) {
  final tile = BistreInteractive(
    key: key,
    focusNode: focusNode,
    semanticsLabel: label,
    selected: selected,
    excludeSemantics: excludeSemantics,
    semanticsValue: semanticsValue,
    insetFocusRing: borderRadius == BorderRadius.zero,
    focusBorderRadius: borderRadius.topLeft.x,
    onTap: onTap,
    builder: (ctx, hovered, _) => builder(ctx, hovered),
  );
  return repaintBoundary ? RepaintBoundary(child: tile) : tile;
}

/// Shared selectable option row with hover/press feedback, keyboard activation, and check mark.
Widget buildSettingsOptionTile(
  BuildContext context, {
  required String label,
  required bool selected,
  required VoidCallback onTap,
  bool highlighted = false,
  Widget? leading,
  bool compact = false,
  bool cardRow = false,
  double? minHeight,
}) {
  final theme = BistreTheme.of(context);
  final selectedFill = cardRow
      ? BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.12 : 0.07),
          theme.bgElevated,
        )
      : theme.hoverTint;
  final pad = cardRow
      ? BistreSpacing.xy(BistreSpacing.s16, 11)
      : (compact ? BistreSpacing.xy(8, 6) : BistreSpacing.xy(10, 7));
  final targetH =
      minHeight ?? (cardRow ? (isTouchPlatform ? 44.0 : 40.0) : minTapTarget);
  return buildSettingsHoverTile(
    label: label,
    selected: selected,
    borderRadius: cardRow ? BorderRadius.zero : BistreRadius.control,
    onTap: onTap,
    builder: (_, hovered) => bistrePanel(
      selected
          ? selectedFill
          : (highlighted || hovered ? theme.hoverTint : null),
      radius: cardRow ? BorderRadius.zero : BistreRadius.control,
      child: pad.pad(
        bistreRow([
          if (leading case final lead?) ...[lead, const SizedBox(width: 8)],
          InkText(
            label,
            role: compact ? InkTextRole.captionMeta : InkTextRole.bodyCompact,
            color: selected ? theme.inkPrimary : theme.inkSecondary,
            fontWeight: selected && cardRow ? FontWeight.w600 : null,
            maxLines: compact ? 1 : null,
            overflow: compact ? TextOverflow.ellipsis : null,
          ).exp,
          if (selected) const BistreIcon.accent(BistreUiIcon.check, size: 13),
        ], max: true),
      ),
    ).constrain(minHeight: targetH),
  );
}

/// Renders a list of master-pane entities as a card section on phones or spaced tiles on desktop.
List<Widget> buildSettingsEntityList<T>(
  Iterable<T> items, {
  required bool phone,
  required Widget Function(T item, bool cardRow) itemBuilder,
}) {
  if (phone) {
    return [
      BistreSettingsSection(
        children: [for (final item in items) itemBuilder(item, true)],
      ),
    ];
  }
  return [
    for (final item in items) ...[
      itemBuilder(item, false),
      const SizedBox(height: 4),
    ],
  ];
}

/// Shared master-list tile for Settings master-detail views (such as Providers).
class SettingsEntityTile extends StatelessWidget {
  const SettingsEntityTile({
    super.key,
    required this.label,
    required this.leading,
    required this.selected,
    required this.onTap,
    this.subtitle = '',
    this.muted = false,
    this.trailing,
    this.cardRow = false,
    this.suppressActiveChrome = false,
  });

  final String label, subtitle;
  final Widget leading;
  final Widget? trailing;
  final bool selected, muted, cardRow, suppressActiveChrome;
  final VoidCallback onTap;

  BoxDecoration _decoration(BistreThemeData theme, bool hovered) {
    final showCardChrome = !cardRow && selected && !suppressActiveChrome;
    final fill = cardRow
        ? (hovered ? theme.hoverTint : null)
        : (showCardChrome
              ? theme.bgElevated
              : (!selected && hovered ? theme.hoverTint : null));
    return BoxDecoration(
      color: fill,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      border: showCardChrome && theme.reducedEffects
          ? Border.all(color: theme.borderControl)
          : null,
    );
  }

  Widget _buildRow(BistreThemeData theme) {
    final strong = selected || cardRow;
    final showRubric = !cardRow && selected && !suppressActiveChrome;
    return bistreRow([
      if (showRubric) ...[
        SizedBox(
          width: 2.5,
          height: 18,
          child: bistrePanel(theme.accentBrass, radius: BistreRadius.tiny),
        ),
        const SizedBox(width: 8.5),
      ] else if (!cardRow && selected)
        const SizedBox(width: 11),
      leading,
      const SizedBox(width: 10),
      bistreColumn([
        InkText(
          label,
          role: strong ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
          color: muted ? theme.inkMuted : theme.inkPrimary,
          singleLine: true,
        ),
        if (subtitle.isNotEmpty) InkText.caption(subtitle, singleLine: true),
      ], start: true).exp,
      if (trailing case final trailing?) ...[
        const SizedBox(width: 8),
        trailing,
      ],
      if (cardRow) ...[
        const SizedBox(width: 8),
        BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
      ],
    ], max: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return buildSettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      repaintBoundary: true,
      onTap: onTap,
      builder: (_, hovered) => DecoratedBox(
        decoration: _decoration(theme, hovered),
        child: BistreSpacing.xy(
          cardRow ? BistreSpacing.s16 : 10,
          cardRow ? 12 : 9,
        ).pad(_buildRow(theme)),
      ).constrain(minHeight: minTapTarget),
    );
  }
}

/// Settings master-detail shell that collapses nested rails cleanly at narrow effective
/// widths / 200% text-scale zoom and wraps both scroll panes in [ScrollEdgeFade].
class SettingsMasterDetailPane extends StatefulWidget {
  const SettingsMasterDetailPane({
    super.key,
    required this.masterChildrenBuilder,
    required this.detailChildrenBuilder,
    required this.showingDetail,
    this.onWideChanged,
    this.desktopRailWidth = 248,
    this.masterScrollController,
    this.detailScrollController,
    this.mobileBackLabel,
    this.onMobileBack,
  });

  final List<Widget> Function(BuildContext context, bool wide)
  masterChildrenBuilder;
  final List<Widget> Function(BuildContext context, bool wide)
  detailChildrenBuilder;
  final bool showingDetail;
  final ValueChanged<bool>? onWideChanged;
  final double desktopRailWidth;
  final ScrollController? masterScrollController, detailScrollController;
  final String? mobileBackLabel;
  final VoidCallback? onMobileBack;

  @override
  State<SettingsMasterDetailPane> createState() =>
      _SettingsMasterDetailPaneState();
}

class _SettingsMasterDetailPaneState extends State<SettingsMasterDetailPane> {
  final FocusNode _masterPaneFocus = FocusNode(
    debugLabel: 'settings_master_pane',
  );
  final FocusNode _detailPaneFocus = FocusNode(
    debugLabel: 'settings_detail_pane',
  );
  FocusNode? _masterReturnFocus;
  ScrollController? _ownedMaster, _ownedDetail;
  SettingsAnchorScopeState? _anchorScope;
  bool _lastWide = true;

  ScrollController get _masterCtrl =>
      widget.masterScrollController ?? (_ownedMaster ??= ScrollController());

  ScrollController get _detailCtrl =>
      widget.detailScrollController ?? (_ownedDetail ??= ScrollController());

  ScrollController? _activeScrollController() =>
      _lastWide || widget.showingDetail ? _detailCtrl : _masterCtrl;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextScope = SettingsAnchorScope.maybeOf(context, listen: false);
    if (!identical(_anchorScope, nextScope)) {
      _anchorScope?.unregisterScrollController(_activeScrollController);
      _anchorScope = nextScope;
      _anchorScope?.registerScrollController(_activeScrollController);
    }
  }

  int _transitionGen = 0;

  @override
  void didUpdateWidget(covariant SettingsMasterDetailPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_lastWide || oldWidget.showingDetail == widget.showingDetail) return;
    _transitionGen++;
    if (widget.showingDetail) {
      _masterReturnFocus = FocusManager.instance.primaryFocus;
      restoreFocusNextFrame(_detailPaneFocus);
    } else {
      final backTarget = _masterReturnFocus;
      _masterReturnFocus = null;
      restoreFocusNextFrame(backTarget ?? _masterPaneFocus);
    }
  }

  @override
  void dispose() {
    _anchorScope?.unregisterScrollController(_activeScrollController);
    _ownedMaster?.dispose();
    _ownedDetail?.dispose();
    _masterPaneFocus.dispose();
    _detailPaneFocus.dispose();
    super.dispose();
  }

  static Widget _mutedOffstage({
    required bool offstage,
    required Widget child,
  }) => ExcludeFocus(
    excluding: offstage,
    child: ExcludeSemantics(
      excluding: offstage,
      child: IgnorePointer(
        ignoring: offstage,
        child: TickerMode(
          enabled: !offstage,
          child: Offstage(offstage: offstage, child: child),
        ),
      ),
    ),
  );

  Widget _scrollPane(
    BuildContext context, {
    required ScrollController controller,
    required EdgeInsetsGeometry padding,
    required List<Widget> children,
  }) => ScrollEdgeFade(
    fadeColor: BistreTheme.of(context).bgCanvas,
    child: ListView(
      controller: controller,
      padding: padding,
      children: children,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveWidth = constraints.maxWidth / textScaleOf(context);
        final wide = effectiveWidth >= BistreBreakpoints.phone;
        _lastWide = wide;
        widget.onWideChanged?.call(wide);
        final master = Focus(
          focusNode: _masterPaneFocus,
          skipTraversal: true,
          child: _scrollPane(
            context,
            controller: _masterCtrl,
            padding: wide
                ? BistreSpacing.steb(16, 18, 12, 24)
                : const EdgeInsetsDirectional.all(BistreSpacing.s16),
            children: widget.masterChildrenBuilder(context, wide),
          ),
        );
        final backLabel = widget.mobileBackLabel;
        final detail = Focus(
          focusNode: _detailPaneFocus,
          skipTraversal: true,
          child: _scrollPane(
            context,
            controller: _detailCtrl,
            padding: wide
                ? settingsPagePadding(context, top: 22, bottom: 36)
                : const EdgeInsetsDirectional.all(BistreSpacing.s16),
            children: [
              if (!wide &&
                  backLabel != null &&
                  widget.onMobileBack != null) ...[
                EngravedButton(
                  label: backLabel,
                  compact: true,
                  icon: BistreUiIcon.arrowBack,
                  iconColor: theme.inkPrimary,
                  onPressed: widget.onMobileBack,
                ).align(AlignmentDirectional.centerStart),
                const SizedBox(height: BistreSpacing.s12),
              ],
              ...widget.detailChildrenBuilder(context, wide),
            ],
          ),
        );
        if (wide) {
          final railW = math.min(
            textScaledWidth(
              context,
              (constraints.maxWidth * 0.25).clamp(
                widget.desktopRailWidth,
                312.0,
              ),
            ),
            constraints.maxWidth * 0.36,
          );
          return bistreRow(
            [
              SizedBox(width: railW, child: master),
              const FolioDivider(vertical: true),
              detail.exp,
            ],
            max: true,
            crossAxisAlignment: CrossAxisAlignment.stretch,
          );
        }
        final animatedMaster = _transitionGen > 0 && !widget.showingDetail
            ? RepaintBoundary(
                child: FolioFadeSlide(
                  key: ValueKey<int>(_transitionGen),
                  beginOffset: const Offset(-0.04, 0),
                  fade: true,
                  child: master,
                ),
              )
            : master;
        final animatedDetail = _transitionGen > 0 && widget.showingDetail
            ? RepaintBoundary(
                child: FolioFadeSlide(
                  key: ValueKey<int>(_transitionGen),
                  beginOffset: const Offset(0.04, 0),
                  fade: true,
                  child: detail,
                ),
              )
            : detail;
        return Stack(
          fit: StackFit.expand,
          children: [
            _mutedOffstage(
              offstage: widget.showingDetail,
              child: animatedMaster,
            ),
            _mutedOffstage(
              offstage: !widget.showingDetail,
              child: animatedDetail,
            ),
          ],
        );
      },
    );
  }
}
