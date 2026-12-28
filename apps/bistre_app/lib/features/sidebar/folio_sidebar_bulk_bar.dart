import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'folio_sidebar_thread_tile.dart' show SidebarPinMark;

/// Editorial `16 x 16` inline bulk-selection checkbox that reveals smoothly
/// via GPU-composited VSYNC transitions (`0 ms` snap under reduced motion).
class SidebarBulkCheckbox extends StatefulWidget {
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
  State<SidebarBulkCheckbox> createState() => _SidebarBulkCheckboxState();
}

class _SidebarBulkCheckboxState extends State<SidebarBulkCheckbox>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;
  Animation<Offset>? _slide;

  void _sync({required bool animate}) {
    final target = widget.visible ? 1.0 : 0.0;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!animate || reduced) {
      if (_ctrl != null) {
        _ctrl!.stop();
        _ctrl!.value = target;
      }
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        value: widget.visible ? 0.0 : 1.0,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
      _slide = Tween<Offset>(
        begin: const Offset(-0.22, 0),
        end: Offset.zero,
      ).animate(_curved!);
    }
    ctrl
      ..duration = BistreMotion.micro
      ..reverseDuration = BistreMotion.leaving;
    unawaited(widget.visible ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!.value = widget.visible ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant SidebarBulkCheckbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) _sync(animate: true);
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  Widget _buildBox(BistreThemeData theme) {
    final fill = widget.checked
        ? (theme.reducedEffects ? theme.inkPrimary : theme.accentWax)
        : null;
    final border = widget.checked
        ? (theme.reducedEffects ? theme.borderControl : theme.accentWax)
        : (theme.reducedEffects ? theme.borderControl : theme.inkMuted);
    final checkColor = theme.reducedEffects
        ? theme.bgSurface
        : theme.onAccentWax;
    return BistreSpacing.only(e: 7).pad(
      Semantics(
        checked: widget.checked,
        button: true,
        label: widget.semanticsLabel,
        child: BistreInteractive(
          semanticsLabel: widget.semanticsLabel,
          showDefaultFocusRing: false,
          onTap: widget.onTap,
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
              child: widget.checked
                  ? Center(child: BistreUiIcon.check.glyph(10, checkColor))
                  : null,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final ctrl = _ctrl;
    final box = _buildBox(theme);
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;

    if (ctrl == null) {
      return widget.visible ? box : const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: ctrl,
      child: box,
      builder: (_, child) {
        if (!widget.visible && ctrl.value == 0.0) {
          return const SizedBox.shrink();
        }
        if (widget.visible && ctrl.value == 1.0) return child!;
        return RepaintBoundary(
          child: ClipRect(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: _curved!.value.clamp(0.0, 1.0),
              child: FadeTransition(
                opacity: _curved!,
                child: SlideTransition(
                  position: _slide!,
                  textDirection: dir,
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Flush hairline-ruled bulk action bar docked above the sidebar footer.
/// Zero nested rounded boxes or pill soup; tabular LTR selection count,
/// smart Pin/Unpin, Archive/Unarchive, Delete with inline confirm, and Clear.
class SidebarBulkActionBar extends StatefulWidget {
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

  @override
  State<SidebarBulkActionBar> createState() => _SidebarBulkActionBarState();
}

class _SidebarBulkActionBarState extends State<SidebarBulkActionBar>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;
  Animation<Offset>? _slide;

  void _sync({required bool animate}) {
    final target = widget.visible ? 1.0 : 0.0;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!animate || reduced) {
      if (_ctrl != null) {
        _ctrl!.stop();
        _ctrl!.value = target;
      }
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        value: widget.visible ? 0.0 : 1.0,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
      _slide = Tween<Offset>(
        begin: const Offset(0, 0.14),
        end: Offset.zero,
      ).animate(_curved!);
    }
    ctrl
      ..duration = BistreMotion.arriving
      ..reverseDuration = BistreMotion.leaving;
    unawaited(widget.visible ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!.value = widget.visible ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant SidebarBulkActionBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) _sync(animate: true);
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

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
    final hasSelection = widget.selectedCount > 0;
    final countRaw = '${widget.selectedCount}';
    final countText = l10n.t(L10nKey.sidebarBulkSelectedCount, {
      'count': l10n.textDirection == TextDirection.rtl
          ? l10n.isolateLtr(countRaw)
          : countRaw,
    });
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
            InkText(
              countRaw,
              role: InkTextRole.labelStrong,
              color: theme.inkPrimary,
              tabularFigures: true,
              textDirection: TextDirection.ltr,
              singleLine: true,
            ),
            const SizedBox(width: 5),
            InkText.caption(
              countText.replaceFirst(countRaw, '').trim(),
              color: theme.inkSecondary,
              singleLine: true,
            ).exp,
            bistreCloseButton(
              l10n.t(L10nKey.sidebarBulkClear),
              widget.onClear,
              size: 12,
              dimension: 26,
            ),
          ], max: true),
        ),
        BistreSpacing.steb(8, 2, 8, 7).pad(
          widget.confirmingDelete
              ? _buildConfirmRow(theme, l10n, hasSelection)
              : _buildActionRow(theme, l10n, hasSelection),
        ),
      ]),
    );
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
          widget.allPinned ? L10nKey.sidebarBulkUnpin : L10nKey.sidebarBulkPin,
        ),
        leading: SidebarPinMark(
          pinned: widget.allPinned,
          size: 12,
          color: enabled
              ? (widget.allPinned ? theme.accentBrass : theme.inkSecondary)
              : theme.inkMuted,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
        onTap: widget.onTogglePin,
      ).exp,
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_archive_btn'),
        enabled: enabled,
        label: l10n.t(
          widget.allArchived
              ? L10nKey.sidebarBulkUnarchive
              : L10nKey.sidebarBulkArchive,
        ),
        leading: BistreUiIcon.folder.glyph(
          12,
          enabled ? theme.inkSecondary : theme.inkMuted,
        ),
        onTap: widget.onToggleArchive,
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
        onTap: widget.onRequestDelete,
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
        onTap: widget.onRequestDelete,
      ).exp,
      _BulkBarButton(
        key: const ValueKey<String>('sidebar_bulk_cancel_delete_btn'),
        label: l10n.t(L10nKey.threadCancel),
        onTap: widget.onCancelDelete,
      ),
    ],
    spacing: 4,
    max: true,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = _ctrl;
    final bar = _buildBar(theme, l10n);

    Widget content;
    if (ctrl == null) {
      content = bar;
    } else {
      content = AnimatedBuilder(
        animation: ctrl,
        child: bar,
        builder: (_, child) {
          if (!ctrl.isAnimating) return child!;
          return RepaintBoundary(
            child: FadeTransition(
              opacity: _curved!,
              child: SlideTransition(position: _slide!, child: child),
            ),
          );
        },
      );
    }

    return DisclosureReveal(
      open: widget.visible,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: content,
    );
  }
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
class SidebarKineticEntry extends StatefulWidget {
  const SidebarKineticEntry({
    super.key,
    required this.animateOnMount,
    required this.reduceMotionOverride,
    required this.child,
  });

  final bool animateOnMount, reduceMotionOverride;
  final Widget child;

  @override
  State<SidebarKineticEntry> createState() => _SidebarKineticEntryState();
}

class _SidebarKineticEntryState extends State<SidebarKineticEntry>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;
  Animation<Offset>? _slide;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.animateOnMount || _ctrl != null) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return;
    }
    final ctrl = _ctrl = AnimationController(
      vsync: this,
      duration: BistreMotion.arriving,
    );
    _curved = CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut);
    _slide = Tween<Offset>(
      begin: const Offset(0, -0.10),
      end: Offset.zero,
    ).animate(_curved!);
    unawaited(ctrl.forward());
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    if (ctrl == null) return widget.child;
    return AnimatedBuilder(
      animation: ctrl,
      child: widget.child,
      builder: (_, child) {
        if (!ctrl.isAnimating && ctrl.value >= 1.0) return child!;
        return RepaintBoundary(
          child: FadeTransition(
            opacity: _curved!,
            child: SlideTransition(position: _slide!, child: child),
          ),
        );
      },
    );
  }
}
