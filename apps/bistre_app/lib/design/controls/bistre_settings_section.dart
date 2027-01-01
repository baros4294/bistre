import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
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
    this.fontWeight,
    this.maxLines,
    this.overflow,
    this.focusNode,
  });

  final String title;
  final InkTextRole role;
  final Color? color;
  final FontWeight? fontWeight;
  final int? maxLines;
  final TextOverflow? overflow;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final heading = InkText(
      title,
      role: role,
      color: color,
      fontWeight: fontWeight,
      maxLines: maxLines,
      overflow: overflow,
      isHeader: true,
    );
    return focusNode == null
        ? heading
        : Focus(focusNode: focusNode, skipTraversal: true, child: heading);
  }
}

Widget _buildSectionHeading(
  BistreThemeData theme,
  String title,
  String? subtitle,
) => BistreSpacing.only(s: 2).pad(
  bistreColumn([
    SettingsPageHeader(
      title: title,
      role: InkTextRole.titleMedium,
      fontWeight: FontWeight.w600,
    ),
    if (subtitle != null && subtitle.isNotEmpty)
      InkText.caption(subtitle, color: theme.inkMuted),
  ], spacing: 2),
);

/// Sculpted vertical settings card grouping rows under an optional editorial
/// heading with internal 1 px hairline dividers and warm paper elevation.
class BistreSettingsSection extends StatelessWidget {
  const BistreSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    this.anchorKey,
    this.flush = false,
    required this.children,
  });

  /// Empty when the page title above already names the section (no heading repeats it).
  final String title;
  final String? subtitle, anchorKey;
  final bool flush;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final section = RepaintBoundary(
      child: bistreColumn([
        if (title.isNotEmpty) _buildSectionHeading(theme, title, subtitle),
        if (children.isNotEmpty)
          FolioSurface(
            tone: FolioTone.elevated,
            padding: EdgeInsetsDirectional.zero,
            borderRadius: BistreRadius.r12,
            boxShadow: folioCardShadows(theme),
            child: ClipRRect(
              borderRadius: const BorderRadius.all(
                Radius.circular(BistreRadius.r12 - 1),
              ),
              child: Padding(
                padding: flush
                    ? EdgeInsetsDirectional.zero
                    : BistreSpacing.xy(12, 2),
                child: bistreColumn([
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    children[i],
                  ],
                ]),
              ),
            ),
          ),
      ], spacing: BistreSpacing.s8),
    );
    return anchorKey == null
        ? section
        : BistreSettingAnchor(
            anchorKey: anchorKey!,
            borderRadius: BistreRadius.surface,
            child: section,
          );
  }
}

/// Clean standardized row inside a `BistreSettingsSection`.
class BistreSettingRow extends StatelessWidget {
  const BistreSettingRow({
    super.key,
    required this.label,
    this.description,
    this.trailing,
    this.bottom,
    this.bottomSpacing = BistreSpacing.s12,
    this.forceStacked,
    this.maxTrailingWidth,
    this.clampedTrailing = false,
    this.anchorKey,
  });

  final String label;
  final String? description, anchorKey;
  final Widget? trailing, bottom;
  final double bottomSpacing;
  final double? maxTrailingWidth;
  final bool? forceStacked;
  final bool clampedTrailing;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final labels = bistreColumn(
      [
        InkText.compact(label, color: theme.inkPrimary),
        if (description != null && description!.isNotEmpty)
          InkText.caption(description!, color: theme.inkMuted),
      ],
      spacing: 2,
      start: true,
    );
    final row = BistreSpacing.xy(BistreSpacing.s4, 14).pad(
      bistreColumn([
        trailing == null
            ? labels
            : LabelControlLayout(
                label: labels,
                control: trailing!,
                forceStacked: forceStacked,
                maxTrailingWidth: maxTrailingWidth,
                clampedTrailing: clampedTrailing,
              ),
        if (bottom != null) ...[
          if (bottomSpacing > 0) SizedBox(height: bottomSpacing),
          bottom!,
        ],
      ]),
    );
    return anchorKey == null
        ? row
        : BistreSettingAnchor(anchorKey: anchorKey!, child: row);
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
    final t = BistreTheme.of(context);
    return bistreRow([
      BistreIcon(icon, size: 13, color: color ?? t.statusOk),
      InkText.caption(label, color: t.inkSecondary, singleLine: true).flexible,
    ], spacing: 5);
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
  }) : super(children: <Widget>[?primary, ...secondary]);

  final Widget? primary;
  final List<Widget> secondary;
  final double spacing;

  _ActionBarCfg _cfg(BuildContext c) => (
    dir: Directionality.of(c),
    spacing: spacing,
    hasPrimary: primary != null,
  );

  @override
  RenderBistreActionBar createRenderObject(BuildContext context) =>
      RenderBistreActionBar(_cfg(context));

  @override
  void updateRenderObject(BuildContext context, RenderBistreActionBar ro) =>
      ro.cfg = _cfg(context);
}

typedef _ActionBarCfg = ({TextDirection dir, double spacing, bool hasPrimary});

/// Render object for [BistreActionBar]; [mode] reports the last measured layout mode.
class RenderBistreActionBar extends BistreMultiChildRenderBox {
  RenderBistreActionBar(this._cfg);

  _ActionBarCfg _cfg;
  BistreActionBarMode _mode = BistreActionBarMode.inline;

  /// Layout mode selected on the most recent layout pass.
  BistreActionBarMode get mode => _mode;

  set cfg(_ActionBarCfg v) {
    if (v == _cfg) return;
    _cfg = v;
    markNeedsLayout();
  }

  BistreActionBarMode _pickMode(List<RenderBox> kids, double maxW) {
    if (!maxW.isFinite) return BistreActionBarMode.inline;
    final w = [for (final c in kids) c.getMaxIntrinsicWidth(double.infinity)];
    if (w.fold(0.0, (s, v) => s + v) + (kids.length - 1) * _cfg.spacing <=
        maxW) {
      return BistreActionBarMode.inline;
    }
    final s = _cfg.hasPrimary ? 1 : 0;
    if (kids.length - s < 2) return BistreActionBarMode.stacked;
    final colW = math.max(0.0, (maxW - _cfg.spacing) / 2);
    for (var i = s; i + 1 < kids.length; i += 2) {
      if (w[i] > colW || w[i + 1] > colW) return BistreActionBarMode.stacked;
    }
    return BistreActionBarMode.twoColumn;
  }

  Size _layoutInline(List<RenderBox> kids, BoxConstraints c, bool dry) {
    final box = BoxConstraints(maxWidth: c.maxWidth);
    final sizes = [for (final k in kids) measureChild(k, box, dry)];
    final outW = c.constrainWidth(
      sizes.fold(0.0, (s, sz) => s + sz.width) +
          (kids.length - 1) * _cfg.spacing,
    );
    final rowH = sizes.fold(0.0, (h, sz) => math.max(h, sz.height));
    if (!dry) {
      final rtl = _cfg.dir == TextDirection.rtl;
      var x = 0.0;
      for (var i = 0; i < kids.length; i++) {
        final sz = sizes[i];
        final dx = rtl ? outW - x - sz.width : x;
        placeChild(kids[i], dx, (rowH - sz.height) / 2);
        x += sz.width + _cfg.spacing;
      }
    }
    return c.constrain(Size(outW, rowH));
  }

  Size _layoutRows(
    List<RenderBox> kids,
    BoxConstraints c,
    BistreActionBarMode chosen,
    bool dry,
  ) {
    final maxW = c.maxWidth, rtl = _cfg.dir == TextDirection.rtl;
    final sp = _cfg.spacing, fullC = BoxConstraints.tightFor(width: maxW);
    var y = 0.0, idx = 0;
    void placeFull(RenderBox k) {
      if (y > 0) y += sp;
      final sz = measureChild(k, fullC, dry);
      if (!dry) placeChild(k, 0, y);
      y += sz.height;
    }

    if (_cfg.hasPrimary) placeFull(kids[idx++]);
    if (chosen == BistreActionBarMode.stacked) {
      while (idx < kids.length) placeFull(kids[idx++]);
      return c.constrain(Size(maxW, y));
    }
    final colW = math.max(0.0, (maxW - sp) / 2);
    final colC = BoxConstraints.tightFor(width: colW);
    while (idx + 1 < kids.length) {
      if (y > 0) y += sp;
      final a = kids[idx++], b = kids[idx++];
      final sa = measureChild(a, colC, dry), sb = measureChild(b, colC, dry);
      final rowH = math.max(sa.height, sb.height);
      if (!dry) {
        placeChild(a, rtl ? maxW - colW : 0, y + (rowH - sa.height) / 2);
        placeChild(b, rtl ? 0 : colW + sp, y + (rowH - sb.height) / 2);
      }
      y += rowH;
    }
    if (idx < kids.length) placeFull(kids[idx]);
    return c.constrain(Size(maxW, y));
  }

  @override
  Size layoutChildren(BoxConstraints c, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.isEmpty) {
      if (!dry) _mode = BistreActionBarMode.inline;
      return c.smallest;
    }
    final chosen = _pickMode(kids, c.maxWidth);
    if (!dry) _mode = chosen;
    return chosen == BistreActionBarMode.inline
        ? _layoutInline(kids, c, dry)
        : _layoutRows(kids, c, chosen, dry);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final kids = getChildrenAsList();
    return kids.isEmpty
        ? 0.0
        : kids.fold(0.0, (w, c) => w + c.getMaxIntrinsicWidth(height)) +
              (kids.length - 1) * _cfg.spacing;
  }
}
