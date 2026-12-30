import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'folio_sidebar_pin_mark.dart' show SidebarPinMark;

/// `16 x 16` inline bulk-selection checkbox that reveals smoothly
/// via GPU-composited VSYNC transitions (`0 ms` snap under reduced motion).
class SidebarBulkCheckbox extends StatelessWidget {
  const SidebarBulkCheckbox({
    super.key,
    required this.visible,
    required this.checked,
    required this.semanticsLabel,
    required this.onTap,
    this.reduceMotionOverride = false,
  });

  final bool visible, checked, reduceMotionOverride;
  final String semanticsLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final fill = checked
        ? (theme.reducedEffects ? theme.inkPrimary : theme.accentWax)
        : null;
    final border = checked
        ? (theme.reducedEffects ? theme.borderControl : theme.accentWax)
        : (theme.reducedEffects ? theme.borderControl : theme.inkMuted);
    final checkColor = theme.reducedEffects
        ? theme.bgSurface
        : theme.onAccentWax;
    return FolioFadeSlide(
      fade: true,
      beginOffset: const Offset(-0.22, 0),
      duration: BistreMotion.micro,
      reduceMotionOverride: reduceMotionOverride,
      child: BistreSpacing.only(e: 7).pad(
        Semantics(
          checked: checked,
          child: BistreInteractive(
            semanticsLabel: semanticsLabel,
            showDefaultFocusRing: false,
            onTap: onTap,
            builder: (context, hovered, focused) => SizedBox.square(
              dimension: 16 * iconScaleOf(context),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: fill ?? (hovered ? theme.hoverTint : null),
                  borderRadius: const BorderRadius.all(Radius.circular(4)),
                  border: Border.all(
                    color: focused ? theme.accentBrass : border,
                    width: focused ? 1.5 : 1.2,
                  ),
                ),
                child: checked
                    ? Center(child: BistreUiIcon.check.glyph(10, checkColor))
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Flush hairline-ruled bulk action bar docked above the sidebar footer.
/// Uses critically damped [DisclosureReveal] (`0 ms` under reduced motion),
/// tabular LTR selection count, smart Pin/Unpin, Archive/Unarchive,
/// Delete with inline confirm, and Clear.
class SidebarBulkActionBar extends StatelessWidget {
  const SidebarBulkActionBar({
    super.key,
    required this.visible,
    required this.selectedCount,
    required this.allPinned,
    required this.allArchived,
    required this.confirmingDelete,
    required this.onTogglePin,
    required this.onToggleArchive,
    required this.onRequestDelete,
    required this.onCancelDelete,
    required this.onClear,
    this.reduceMotionOverride = false,
  });

  final bool visible, allPinned, allArchived, confirmingDelete;
  final bool reduceMotionOverride;
  final int selectedCount;
  final VoidCallback onTogglePin, onToggleArchive, onRequestDelete;
  final VoidCallback onCancelDelete, onClear;

  Widget _buildBar(BistreThemeData theme, BistreLocalizationController l10n) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentWax;
    final barBg = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.09 : 0.05),
            theme.bgSurface,
          );
    final hasSelection = selectedCount > 0;
    return ColoredBox(
      key: const ValueKey<String>('sidebar_bulk_action_bar'),
      color: barBg,
      child: bistreColumn([
        const FolioDivider(),
        BistreSpacing.steb(10, 7, 6, 4).pad(
          bistreRow([
            DecoratedBox(
              decoration: BoxDecoration(
                color: railColor,
                borderRadius: const BorderRadius.all(Radius.circular(2)),
              ),
              child: const SizedBox(width: 2.5, height: 14),
            ),
            const SizedBox(width: 7),
            _buildSelectionLabel(theme, l10n).exp,
            bistreCloseButton(
              l10n.t(L10nKey.sidebarBulkClear),
              onClear,
              size: 12,
              dimension: 26,
            ),
          ], max: true),
        ),
        BistreSpacing.steb(8, 2, 8, 7).pad(
          confirmingDelete
              ? _buildConfirmRow(theme, l10n, hasSelection)
              : _buildActionRow(theme, l10n, hasSelection),
        ),
      ]),
    );
  }

  Widget _buildSelectionLabel(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    const token = '\uE000';
    final template = l10n.t(L10nKey.sidebarBulkSelectedCount, const {
      'count': token,
    });
    final idx = template.indexOf(token);
    final prefix = (idx >= 0 ? template.substring(0, idx) : '').trim();
    final suffix =
        (idx >= 0 ? template.substring(idx + token.length) : template).trim();
    final countWidget = InkText(
      '$selectedCount',
      key: const ValueKey<String>('sidebar_bulk_count_value'),
      role: InkTextRole.labelStrong,
      color: theme.inkPrimary,
      tabularFigures: true,
      textDirection: TextDirection.ltr,
      singleLine: true,
    );
    Widget caption(String text) => Flexible(
      child: InkText.caption(text, color: theme.inkSecondary, singleLine: true),
    );
    return bistreRow([
      if (prefix.isNotEmpty) ...[caption(prefix), const SizedBox(width: 5)],
      countWidget,
      if (suffix.isNotEmpty) ...[const SizedBox(width: 5), caption(suffix)],
    ], max: true);
  }

  Widget _buildActionRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool enabled,
  ) => bistreRow(
    [
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_pin_btn'),
        enabled: enabled,
        label: l10n.t(
          allPinned ? L10nKey.sidebarBulkUnpin : L10nKey.sidebarBulkPin,
        ),
        leading: SidebarPinMark(
          pinned: allPinned,
          size: 12,
          color: enabled
              ? (allPinned ? theme.accentBrass : theme.inkSecondary)
              : theme.inkMuted,
          reduceMotionOverride: reduceMotionOverride,
        ),
        onTap: onTogglePin,
      ).exp,
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_archive_btn'),
        enabled: enabled,
        label: l10n.t(
          allArchived
              ? L10nKey.sidebarBulkUnarchive
              : L10nKey.sidebarBulkArchive,
        ),
        leading: BistreUiIcon.folder.glyph(
          12,
          enabled ? theme.inkSecondary : theme.inkMuted,
        ),
        onTap: onToggleArchive,
      ).exp,
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_delete_btn'),
        enabled: enabled,
        destructive: true,
        label: l10n.t(L10nKey.sidebarBulkDelete),
        leading: BistreUiIcon.trash.glyph(
          12,
          enabled ? theme.statusErr : theme.inkMuted,
        ),
        onTap: onRequestDelete,
      ).exp,
    ],
    spacing: 2,
    max: true,
  );

  Widget _buildConfirmRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool enabled,
  ) => bistreRow(
    [
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_confirm_delete_btn'),
        enabled: enabled,
        destructive: true,
        emphasize: true,
        label: l10n.t(L10nKey.sidebarBulkConfirmDelete),
        leading: BistreUiIcon.trash.glyph(12, theme.statusErr),
        onTap: onRequestDelete,
      ).exp,
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_cancel_delete_btn'),
        label: l10n.t(L10nKey.threadCancel),
        onTap: onCancelDelete,
      ),
    ],
    spacing: 4,
    max: true,
  );

  @override
  Widget build(BuildContext context) => DisclosureReveal(
    open: visible,
    initialOpen: false,
    reduceMotionOverride: reduceMotionOverride,
    childBuilder: (context) =>
        _buildBar(BistreTheme.of(context), BistreLocalizations.of(context)),
  );
}

class _BulkBarButton extends StatelessWidget {
  const _BulkBarButton({
    super.key,
    required this.label,
    required this.onTap,
    this.leading,
    this.enabled = true,
    this.destructive = false,
    this.emphasize = false,
  });

  final String label;
  final VoidCallback onTap;
  final Widget? leading;
  final bool enabled, destructive, emphasize;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final fg = !enabled
        ? theme.inkMuted
        : destructive
        ? theme.statusErr
        : theme.inkPrimary;
    final tint = emphasize && destructive && !theme.reducedEffects
        ? BistreHsv.blendOver(
            theme.statusErr.withValues(alpha: theme.isDark ? 0.16 : 0.10),
            theme.bgSurface,
          )
        : null;
    return BistreInteractive(
      semanticsLabel: label,
      onTap: enabled ? onTap : null,
      showDefaultFocusRing: false,
      builder: (_, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: enabled && hovered ? theme.hoverTint : tint,
          borderRadius: BistreRadius.chip,
          border: focused
              ? Border.all(color: theme.accentBrass, width: 1.5)
              : null,
        ),
        child: BistreSpacing.xy(6, 6).pad(
          bistreRow([
            if (leading != null) ...[leading!, const SizedBox(width: 4)],
            Flexible(
              child: InkText.caption(label, color: fg, singleLine: true),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Lightweight GPU-composited VSYNC arrival wrapper for sidebar rows that
/// just transitioned across Pinned, Recent, or Archived sections.
/// Uses zero idle tickers and snaps in `0 ms` under reduced motion.
class SidebarKineticEntry extends StatelessWidget {
  const SidebarKineticEntry({
    super.key,
    required this.animateOnMount,
    required this.reduceMotionOverride,
    required this.child,
  });

  final bool animateOnMount, reduceMotionOverride;
  final Widget child;

  @override
  Widget build(BuildContext context) => !animateOnMount
      ? child
      : FolioFadeSlide(
          fade: true,
          beginOffset: const Offset(0, -0.10),
          duration: BistreMotion.arriving,
          reduceMotionOverride: reduceMotionOverride,
          child: child,
        );
}
