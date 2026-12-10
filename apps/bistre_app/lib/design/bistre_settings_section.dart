part of 'bistre_controls.dart';

/// Responsive horizontal page padding for settings views: `16 dp` on phones (`< 720 dp`) so
/// segmented controls and input rows keep generous breathing room, `28 dp` on desktop.
EdgeInsetsDirectional settingsPagePadding(
  BuildContext context, {
  double top = 22,
  double bottom = 36,
}) {
  final horizontal = MediaQuery.sizeOf(context).width < 720 ? 16.0 : 28.0;
  return EdgeInsetsDirectional.fromSTEB(horizontal, top, horizontal, bottom);
}

/// Spacious vertical settings card & section header enforcing consistent Studio Atelier rhythm.
class BistreSettingsSection extends StatelessWidget {
  const BistreSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    required this.children,
  });

  /// Empty when the page title above already names the card (no heading repeats it).
  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return RepaintBoundary(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            InkText(title, role: InkTextRole.titleMedium),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: 3),
              InkText(
                subtitle!,
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ],
            const SizedBox(height: BistreSpacing.s12),
          ],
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
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                bottom: BistreSpacing.s12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkText(title, role: InkTextRole.titleMedium),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    InkText(
                      subtitle!,
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ],
                ],
              ),
            ),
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
    this.forceStacked,
  });

  final String label;
  final String? description;
  final Widget? trailing;
  final Widget? bottom;

  /// Overrides per-row inline/stacked auto-detection so sibling rows align as one column.
  final bool? forceStacked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: BistreSpacing.s16,
        vertical: 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The control stays on its label's row whenever its real width fits beside a
          // readable label (a switch, a compact picker, a short button), on a phone and at
          // 200% text alike; only a control too wide for that drops below the label.
          Builder(
            builder: (context) {
              final labels = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkText(
                    label,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkPrimary,
                  ),
                  if (description != null && description!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    InkText(
                      description!,
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ],
                ],
              );
              if (trailing == null) return labels;
              return LabelControlLayout(
                label: labels,
                control: trailing!,
                forceStacked: forceStacked,
              );
            },
          ),
          if (bottom != null) ...[
            const SizedBox(height: BistreSpacing.s12),
            bottom!,
          ],
        ],
      ),
    );
  }
}
