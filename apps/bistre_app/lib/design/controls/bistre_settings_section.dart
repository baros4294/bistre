import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_settings_anchor.dart';

export 'bistre_settings_anchor.dart';

/// Responsive horizontal page padding for settings views: `16 dp` on phones (`< 720 dp`) so
/// segmented controls and input rows keep generous breathing room, `28 dp` on desktop.
EdgeInsetsDirectional settingsPagePadding(
  BuildContext context, {
  double top = 22,
  double bottom = 36,
}) {
  final horizontal = isPhoneWidth(context) ? 16.0 : 28.0;
  return BistreSpacing.steb(horizontal, top, horizontal, bottom);
}

/// Shared Settings page and subpage title exposing `Semantics(header: true)` and optional
/// programmatic focus handoff (`skipTraversal: true` so Tab order stays uncluttered).
class SettingsPageHeader extends StatelessWidget {
  const SettingsPageHeader({
    super.key,
    required this.title,
    this.role = InkTextRole.titleLarge,
    this.color,
    this.maxLines,
    this.overflow,
    this.focusNode,
  });

  final String title;
  final InkTextRole role;
  final Color? color;
  final int? maxLines;
  final TextOverflow? overflow;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final heading = InkText(
      title,
      role: role,
      color: color,
      maxLines: maxLines,
      overflow: overflow,
      isHeader: true,
    );
    final node = focusNode;
    if (node == null) return heading;
    return Focus(focusNode: node, skipTraversal: true, child: heading);
  }
}

Widget _buildSectionHeading(
  BistreThemeData theme,
  String title,
  String? subtitle,
) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  spacing: 3,
  children: [
    SettingsPageHeader(title: title, role: InkTextRole.titleMedium),
    if (subtitle != null && subtitle.isNotEmpty)
      InkText.caption(subtitle, color: theme.inkMuted),
  ],
);

/// Spacious vertical settings card & section header enforcing consistent Studio Atelier rhythm.
class BistreSettingsSection extends StatelessWidget {
  const BistreSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    this.anchorKey,
    required this.children,
  });

  /// Empty when the page title above already names the card (no heading repeats it).
  final String title;
  final String? subtitle, anchorKey;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final section = RepaintBoundary(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: BistreSpacing.s12,
        children: [
          if (title.isNotEmpty) _buildSectionHeading(theme, title, subtitle),
          FolioSurface(
            tone: FolioTone.elevated,
            padding: EdgeInsetsDirectional.zero,
            borderRadius: 12,
            boxShadow: theme.cardShadow,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    children[i],
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
    if (anchorKey == null) return section;
    return BistreSettingAnchor(
      anchorKey: anchorKey!,
      borderRadius: BorderRadius.circular(12),
      child: section,
    );
  }
}

/// Row-level lazy sliver counterpart to [BistreSettingsSection] for `CustomScrollView` pages.
///
/// Builds only rows currently within the viewport + `cacheExtent`, painting one shared card
/// background, hairline outline, and shadow via `DecoratedSliver`.
class SliverSettingsSection extends StatelessWidget {
  const SliverSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    required this.itemCount,
    required this.itemBuilder,
  });

  final String title;
  final String? subtitle;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SliverMainAxisGroup(
      slivers: [
        if (title.isNotEmpty)
          SliverToBoxAdapter(
            child: BistreSpacing.only(b: BistreSpacing.s12)
                .pad(_buildSectionHeading(theme, title, subtitle)),
          ),
        DecoratedSliver(
          decoration: BoxDecoration(
            color: theme.bgElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: theme.borderHairline),
            boxShadow: theme.cardShadow,
          ),
          sliver: SliverPadding(
            padding: const EdgeInsetsDirectional.all(1),
            sliver: SliverList.separated(
              itemCount: itemCount,
              separatorBuilder: (_, _) => const FolioDivider(),
              itemBuilder: itemBuilder,
            ),
          ),
        ),
      ],
    );
  }
}

/// Clean standardized row inside a `BistreSettingsSection` or `SliverSettingsSection`.
class BistreSettingRow extends StatelessWidget {
  const BistreSettingRow({
    super.key,
    required this.label,
    this.description,
    this.trailing,
    this.bottom,
    this.bottomSpacing = BistreSpacing.s12,
    this.forceStacked,
    this.anchorKey,
  });

  final String label;
  final String? description, anchorKey;
  final Widget? trailing, bottom;
  final double bottomSpacing;
  final bool? forceStacked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final labels = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        InkText.compact(label, color: theme.inkPrimary),
        if (description != null && description!.isNotEmpty)
          InkText.caption(description!, color: theme.inkMuted),
      ],
    );
    final row = BistreSpacing.xy(BistreSpacing.s16, 14).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The control stays on its label's row whenever its real width fits beside a
          // readable label (a switch, a compact picker, a short button), on a phone and at
          // 200% text alike; only a control too wide for that drops below the label.
          trailing == null
              ? labels
              : LabelControlLayout(
                  label: labels,
                  control: trailing!,
                  forceStacked: forceStacked,
                ),
          if (bottom != null) ...[
            if (bottomSpacing > 0) SizedBox(height: bottomSpacing),
            bottom!,
          ],
        ],
      ),
    );
    if (anchorKey == null) return row;
    return BistreSettingAnchor(anchorKey: anchorKey!, child: row);
  }
}

/// Quiet inline status note (small checkmark + caption text, no bordered pill) for
/// normal "already OK" states such as granted permissions or up-to-date status.
class BistreStatusNote extends StatelessWidget {
  const BistreStatusNote({
    super.key,
    required this.label,
    this.icon = BistreUiIcon.check,
    this.color,
  });

  final String label;
  final BistreUiIcon icon;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final iconColor = color ?? theme.statusOk;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BistreIcon(icon, size: 13, color: iconColor),
        const SizedBox(width: 5),
        InkText.caption(
          label,
          color: theme.inkSecondary,
          singleLine: true,
        ).flexible,
      ],
    );
  }
}

/// Layout mode chosen by [BistreActionBar] from measured intrinsic child widths.
enum BistreActionBarMode { inline, twoColumn, stacked }

/// Responsive action bar for settings cards and form footers.
///
/// Measures each child's intrinsic width (DESIGN §1.2(8)): places all actions on one inline row
/// when they fit, falls back to a full-width primary CTA above equal 2-column secondary pairs
/// when every pair fits side-by-side, and stacks full-width otherwise.
class BistreActionBar extends MultiChildRenderObjectWidget {
  BistreActionBar({
    super.key,
    this.primary,
    this.secondary = const <Widget>[],
    this.spacing = BistreSpacing.s8,
  }) : super(children: <Widget>[if (primary != null) primary, ...secondary]);

  final Widget? primary;
  final List<Widget> secondary;
  final double spacing;

  @override
  RenderBistreActionBar createRenderObject(BuildContext context) =>
      RenderBistreActionBar(
        textDirection: Directionality.of(context),
        spacing: spacing,
        hasPrimary: primary != null,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderBistreActionBar renderObject,
  ) =>
      renderObject.update(Directionality.of(context), spacing, primary != null);
}

class _ActionBarParentData extends ContainerBoxParentData<RenderBox> {}

/// Render object for [BistreActionBar]; [mode] reports the last measured layout mode.
class RenderBistreActionBar extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ActionBarParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _ActionBarParentData> {
  RenderBistreActionBar({
    required TextDirection textDirection,
    required double spacing,
    required bool hasPrimary,
  }) : _textDirection = textDirection,
       _spacing = spacing,
       _hasPrimary = hasPrimary;

  TextDirection _textDirection;
  double _spacing;
  bool _hasPrimary;
  BistreActionBarMode _mode = BistreActionBarMode.inline;

  /// Layout mode selected on the most recent layout pass.
  BistreActionBarMode get mode => _mode;

  void update(TextDirection dir, double spacing, bool hasPrimary) {
    if (dir == _textDirection &&
        spacing == _spacing &&
        hasPrimary == _hasPrimary) {
      return;
    }
    _textDirection = dir;
    _spacing = spacing;
    _hasPrimary = hasPrimary;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ActionBarParentData) {
      child.parentData = _ActionBarParentData();
    }
  }

  BistreActionBarMode _pickMode(List<RenderBox> kids, double maxW) {
    if (!maxW.isFinite) return BistreActionBarMode.inline;
    final widths = <double>[
      for (final c in kids) c.getMaxIntrinsicWidth(double.infinity),
    ];
    final inlineW =
        widths.fold<double>(0.0, (s, w) => s + w) +
        (kids.length - 1) * _spacing;
    if (inlineW <= maxW) return BistreActionBarMode.inline;
    final secStart = _hasPrimary ? 1 : 0;
    final secCount = kids.length - secStart;
    if (secCount < 2) return BistreActionBarMode.stacked;
    final colW = math.max(0.0, (maxW - _spacing) / 2);
    for (var i = 0; i + 1 < secCount; i += 2) {
      if (widths[secStart + i] > colW || widths[secStart + i + 1] > colW) {
        return BistreActionBarMode.stacked;
      }
    }
    return BistreActionBarMode.twoColumn;
  }

  Size _measure(RenderBox child, BoxConstraints c, bool dry) => dry
      ? child.getDryLayout(c)
      : (child..layout(c, parentUsesSize: true)).size;

  void _place(RenderBox child, double dx, double dy) {
    (child.parentData! as _ActionBarParentData).offset = Offset(dx, dy);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _layout(constraints, dry: true);

  @override
  void performLayout() {
    size = _layout(constraints, dry: false);
  }

  Size _layoutInline(
    List<RenderBox> kids,
    BoxConstraints constraints,
    bool dry,
  ) {
    final sizes = <Size>[
      for (final c in kids)
        _measure(c, BoxConstraints(maxWidth: constraints.maxWidth), dry),
    ];
    final totalW =
        sizes.fold<double>(0.0, (s, sz) => s + sz.width) +
        (kids.length - 1) * _spacing;
    final rowH = sizes.fold<double>(0.0, (h, sz) => math.max(h, sz.height));
    final outW = constraints.constrainWidth(totalW);
    if (!dry) {
      final rtl = _textDirection == TextDirection.rtl;
      var x = 0.0;
      for (var i = 0; i < kids.length; i++) {
        final sz = sizes[i];
        _place(kids[i], rtl ? outW - x - sz.width : x, (rowH - sz.height) / 2);
        x += sz.width + _spacing;
      }
    }
    return constraints.constrain(Size(outW, rowH));
  }

  Size _layoutRows(
    List<RenderBox> kids,
    BoxConstraints constraints,
    BistreActionBarMode chosen,
    bool dry,
  ) {
    final maxW = constraints.maxWidth;
    final rtl = _textDirection == TextDirection.rtl;
    var y = 0.0;
    final fullC = BoxConstraints.tightFor(width: maxW);
    void placeFull(RenderBox c) {
      if (y > 0) y += _spacing;
      final sz = _measure(c, fullC, dry);
      if (!dry) _place(c, 0, y);
      y += sz.height;
    }

    var idx = 0;
    if (_hasPrimary) placeFull(kids[idx++]);
    if (chosen == BistreActionBarMode.stacked) {
      while (idx < kids.length) {
        placeFull(kids[idx++]);
      }
      return constraints.constrain(Size(maxW, y));
    }
    final colW = math.max(0.0, (maxW - _spacing) / 2);
    final colC = BoxConstraints.tightFor(width: colW);
    while (idx + 1 < kids.length) {
      if (y > 0) y += _spacing;
      final a = kids[idx++], b = kids[idx++];
      final sa = _measure(a, colC, dry), sb = _measure(b, colC, dry);
      final rowH = math.max(sa.height, sb.height);
      if (!dry) {
        _place(a, rtl ? maxW - colW : 0, y + (rowH - sa.height) / 2);
        _place(b, rtl ? 0 : colW + _spacing, y + (rowH - sb.height) / 2);
      }
      y += rowH;
    }
    if (idx < kids.length) placeFull(kids[idx]);
    return constraints.constrain(Size(maxW, y));
  }

  Size _layout(BoxConstraints constraints, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.isEmpty) {
      if (!dry) _mode = BistreActionBarMode.inline;
      return constraints.smallest;
    }
    final chosen = _pickMode(kids, constraints.maxWidth);
    if (!dry) _mode = chosen;
    return chosen == BistreActionBarMode.inline
        ? _layoutInline(kids, constraints, dry)
        : _layoutRows(kids, constraints, chosen, dry);
  }

  @override
  double computeMinIntrinsicWidth(double height) => getChildrenAsList().fold(
    0.0,
    (w, c) => math.max(w, c.getMinIntrinsicWidth(height)),
  );

  @override
  double computeMaxIntrinsicWidth(double height) {
    final kids = getChildrenAsList();
    if (kids.isEmpty) return 0.0;
    return kids.fold<double>(
          0.0,
          (w, c) => w + c.getMaxIntrinsicWidth(height),
        ) +
        (kids.length - 1) * _spacing;
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      computeDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
