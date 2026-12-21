import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Shared hover + press-feedback + keyboard-accessible row wrapper for Settings items.
class SettingsHoverTile extends StatelessWidget {
  const SettingsHoverTile({
    super.key,
    required this.label,
    required this.onTap,
    required this.builder,
    this.borderRadius = BistreRadius.control,
    this.selected,
    this.semanticsValue,
    this.repaintBoundary = false,
  });

  final String label;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, bool hovered) builder;
  final BorderRadius borderRadius;
  final bool? selected;
  final String? semanticsValue;
  final bool repaintBoundary;

  @override
  Widget build(BuildContext context) {
    final tile = BistreInteractive(
      semanticsLabel: label,
      selected: selected,
      semanticsValue: semanticsValue,
      focusBorderRadius: borderRadius.topLeft.x,
      onTap: onTap,
      builder: (ctx, hovered, _) => builder(ctx, hovered),
    );
    return repaintBoundary ? RepaintBoundary(child: tile) : tile;
  }
}

/// Shared selectable option row with hover/press feedback, keyboard activation, and check mark.
class SettingsOptionTile extends StatelessWidget {
  const SettingsOptionTile({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.highlighted = false,
    this.leading,
    this.compact = false,
    this.minHeight,
  });

  final String label;
  final bool selected;
  final bool highlighted;
  final Widget? leading;
  final bool compact;
  final double? minHeight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsHoverTile(
      label: label,
      selected: selected,
      onTap: onTap,
      builder: (_, hovered) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight ?? minTapTarget),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: selected || highlighted || hovered ? theme.hoverTint : null,
            borderRadius: BistreRadius.control,
          ),
          child: Padding(
            padding: compact
                ? const EdgeInsetsDirectional.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  )
                : const EdgeInsetsDirectional.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
            child: Row(
              children: [
                if (leading case final lead?) ...[
                  lead,
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: InkText(
                    label,
                    role: compact
                        ? InkTextRole.captionMeta
                        : InkTextRole.bodyCompact,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                    maxLines: compact ? 1 : null,
                    overflow: compact ? TextOverflow.ellipsis : null,
                  ),
                ),
                if (selected)
                  BistreIcon(
                    BistreUiIcon.check,
                    size: 13,
                    color: theme.accentBrass,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Back button + title header shared by Settings sub-pages.
class SettingsSubpageHeader extends StatelessWidget {
  const SettingsSubpageHeader({
    super.key,
    required this.onBack,
    this.title,
    this.trailing,
    this.headingFocusNode,
  });

  final VoidCallback onBack;
  final String? title;
  final Widget? trailing;
  final FocusNode? headingFocusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Row(
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.settingsBack),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.arrowBack,
            size: 13,
            color: theme.inkPrimary,
          ),
          onPressed: onBack,
        ),
        if (title case final heading?) ...[
          const SizedBox(width: 12),
          Expanded(
            child: SettingsPageHeader(
              title: heading,
              role: InkTextRole.titleMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              focusNode: headingFocusNode,
            ),
          ),
        ],
        if (trailing case final extra?) extra,
      ],
    );
  }
}

/// Renders a list of master-pane entities as a card section on phones or spaced tiles on desktop.
List<Widget> buildSettingsEntityList<T>(
  Iterable<T> items, {
  required bool phone,
  required Widget Function(T item, bool cardRow) itemBuilder,
}) {
  if (phone) {
    return <Widget>[
      BistreSettingsSection(
        children: [for (final item in items) itemBuilder(item, true)],
      ),
    ];
  }
  return <Widget>[
    for (final item in items) ...[
      itemBuilder(item, false),
      const SizedBox(height: 4),
    ],
  ];
}

/// Shared master-list tile for Providers, Assistants, and Projects Settings views.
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
  });

  final String label;
  final String subtitle;
  final Widget leading;
  final Widget? trailing;
  final bool selected;
  final bool muted;
  final bool cardRow;
  final VoidCallback onTap;

  BoxDecoration _decoration(BistreThemeData theme, bool hovered) {
    final fill = cardRow
        ? (hovered ? theme.hoverTint : null)
        : (selected ? theme.bgElevated : (hovered ? theme.hoverTint : null));
    final showCardChrome = !cardRow && selected;
    return BoxDecoration(
      color: fill,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      border: showCardChrome ? Border.all(color: theme.borderHairline) : null,
      boxShadow: showCardChrome ? theme.cardShadow : null,
    );
  }

  Widget _buildRow(BistreThemeData theme) {
    final strong = selected || cardRow;
    return Row(
      children: [
        leading,
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              InkText(
                label,
                role: strong
                    ? InkTextRole.labelStrong
                    : InkTextRole.bodyCompact,
                color: muted ? theme.inkMuted : theme.inkPrimary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (subtitle.isNotEmpty)
                InkText(
                  subtitle,
                  role: InkTextRole.captionMeta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        ),
        if (trailing case final trailing?) ...[
          const SizedBox(width: 8),
          trailing,
        ],
        if (cardRow) ...[
          const SizedBox(width: 8),
          BistreIcon(BistreUiIcon.chevronEnd, size: 13, color: theme.inkMuted),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      repaintBoundary: true,
      onTap: onTap,
      builder: (_, hovered) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: minTapTarget),
        child: DecoratedBox(
          decoration: _decoration(theme, hovered),
          child: Padding(
            padding: EdgeInsetsDirectional.symmetric(
              horizontal: cardRow ? BistreSpacing.s16 : 10,
              vertical: cardRow ? 12 : 9,
            ),
            child: _buildRow(theme),
          ),
        ),
      ),
    );
  }
}

/// Settings master-detail shell that collapses nested rails cleanly at narrow effective
/// widths / 200% text-scale zoom (`A-117`) and wraps both scroll panes in [ScrollEdgeFade].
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
  final ScrollController? masterScrollController;
  final ScrollController? detailScrollController;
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
  ScrollController? _ownedMaster;
  ScrollController? _ownedDetail;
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

  @override
  void didUpdateWidget(covariant SettingsMasterDetailPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_lastWide || oldWidget.showingDetail == widget.showingDetail) return;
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
                ? const EdgeInsetsDirectional.fromSTEB(16, 18, 12, 24)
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
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: EngravedButton(
                    label: backLabel,
                    compact: true,
                    leading: BistreIcon(
                      BistreUiIcon.arrowBack,
                      size: 13,
                      color: theme.inkPrimary,
                    ),
                    onPressed: widget.onMobileBack,
                  ),
                ),
                const SizedBox(height: BistreSpacing.s12),
              ],
              ...widget.detailChildrenBuilder(context, wide),
            ],
          ),
        );
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: textScaledWidth(context, widget.desktopRailWidth),
                child: master,
              ),
              const FolioDivider(vertical: true),
              Expanded(child: detail),
            ],
          );
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            _mutedOffstage(offstage: widget.showingDetail, child: master),
            _mutedOffstage(offstage: !widget.showingDetail, child: detail),
          ],
        );
      },
    );
  }
}
