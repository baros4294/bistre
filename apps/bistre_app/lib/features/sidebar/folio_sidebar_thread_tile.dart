import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_focus_ring.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/ink_text_style.dart';
import '../../design/primitives/tap_target_expander.dart';
import '../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_bulk_bar.dart';
import 'folio_sidebar_rows.dart';

export 'folio_sidebar_pin_mark.dart' show SidebarPinMark, SidebarPinMarkPainter;

const Map<ShortcutActivator, Intent> _kThreadEnterShortcut = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
};

/// Thread history row with a `2.5 px` start-edge `accentBrass`
/// active rail (RTL-mirrored), flat tonal active/hover hierarchy, subtle tabular
/// timestamp at rest, VSYNC live streaming indicator, and quiet hover/focus-reveal
/// row actions.
class ThreadListTile extends StatefulWidget {
  const ThreadListTile({
    super.key,
    required this.thread,
    required this.runState,
    required this.isSelected,
    required this.isConfirmingDelete,
    required this.isGeneratingTitle,
    required this.subtitle,
    required this.onTap,
    required this.onTogglePin,
    required this.onRename,
    required this.onRegenerateTitle,
    required this.onRequestDelete,
    this.onToggleArchive,
    this.onToggleBulkSelect,
    this.onEnterSelectionMode,
    this.selectionMode = false,
    this.isBulkSelected = false,
    this.isArchived = false,
    this.searchQuery = '',
    this.timestampLabel,
    this.inPinnedGroup = false,
    this.confirmBeforeDelete = false,
    this.onCancelDelete,
    this.reduceMotionOverride = false,
    this.focusNode,
  });

  final EngineThread thread;
  final ThreadRunState runState;
  final bool isSelected, isConfirmingDelete, isGeneratingTitle, inPinnedGroup;
  final bool selectionMode, isBulkSelected, isArchived;
  final String searchQuery;
  final String? subtitle, timestampLabel;
  final VoidCallback onTap, onTogglePin, onRename, onRegenerateTitle;
  final VoidCallback onRequestDelete;
  final VoidCallback? onCancelDelete, onToggleArchive;
  final VoidCallback? onToggleBulkSelect, onEnterSelectionMode;
  final bool confirmBeforeDelete, reduceMotionOverride;
  final FocusNode? focusNode;

  @override
  State<ThreadListTile> createState() => _ThreadListTileState();
}

class _ThreadListTileState extends State<ThreadListTile> {
  final FocusNode _menuFocus = FocusNode(debugLabel: 'thread_tile_actions');
  FolioOverlayController? _menuCtrl;
  bool _menuOpen = false;

  @override
  void dispose() {
    _menuFocus.dispose();
    super.dispose();
  }

  void _openMenuFromRest() {
    final ctrl = _menuCtrl ??= FolioOverlayController();
    setState(() => _menuOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ctrl.show();
    });
  }

  List<ContextMenuEntry> _buildEntries(BistreLocalizationController l10n) =>
      buildThreadContextMenuEntries(
        l10n: l10n,
        isPinned: widget.thread.isPinned,
        isArchived: widget.isArchived,
        onTogglePin: widget.onTogglePin,
        onToggleArchive: widget.onToggleArchive,
        onSelectThread: widget.onEnterSelectionMode,
        onRename: widget.onRename,
        onRegenerateTitle: widget.onRegenerateTitle,
        onRequestDelete: widget.onRequestDelete,
        isGeneratingTitle: widget.isGeneratingTitle,
        isConfirmingDelete: widget.isConfirmingDelete,
      );

  Widget _buildTitleText(BistreThemeData theme) {
    final title = widget.thread.title;
    final role = widget.isSelected || widget.isBulkSelected
        ? InkTextRole.labelStrong
        : InkTextRole.bodyCompact;
    final baseColor = widget.isArchived ? theme.inkSecondary : theme.inkPrimary;
    final q = widget.searchQuery.trim();
    if (q.isNotEmpty) {
      final ranges = findFuzzyHighlightRanges(title, q);
      if (ranges.isNotEmpty) {
        final baseStyle = resolveInkTextStyle(
          role,
          theme,
          color: baseColor,
          boldText: MediaQuery.boldTextOf(context),
        );
        final matchBg = theme.reducedEffects
            ? theme.bgElevated
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.24 : 0.18);
        final matchStyle = baseStyle.copyWith(
          color: theme.inkPrimary,
          fontWeight: FontWeight.w600,
          backgroundColor: matchBg,
        );
        final spans = <TextSpan>[];
        var cursor = 0;
        for (final r in ranges) {
          if (r.start > cursor) {
            spans.add(TextSpan(text: title.substring(cursor, r.start)));
          }
          spans.add(
            TextSpan(text: title.substring(r.start, r.end), style: matchStyle),
          );
          cursor = r.end;
        }
        if (cursor < title.length) {
          spans.add(TextSpan(text: title.substring(cursor)));
        }
        return Text.rich(
          TextSpan(style: baseStyle, children: spans),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
      }
    }
    return InkText(title, role: role, color: baseColor, singleLine: true);
  }

  Widget _buildLeading(BistreThemeData theme) => bistreColumn([
    OwnDirection(text: widget.thread.title, child: _buildTitleText(theme)),
    if (widget.subtitle case final sub? when sub.isNotEmpty)
      InkText.caption(sub, color: theme.inkMuted, singleLine: true),
  ], start: true);

  Widget? _buildRestingMeta(BistreThemeData theme) {
    final showPin = widget.thread.isPinned && !widget.inPinnedGroup;
    final ts = widget.timestampLabel;
    if (!showPin && (ts == null || ts.isEmpty)) return null;
    final tsColor = widget.isSelected || widget.isBulkSelected
        ? theme.inkSecondary
        : theme.inkMuted;
    return BistreSpacing.only(s: 6, e: 4).pad(
      bistreRow([
        if (showPin)
          SidebarPinMark(
            pinned: true,
            size: 10,
            color: theme.accentBrass,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        if (ts != null && ts.isNotEmpty)
          InkText.caption(
            ts,
            color: tsColor,
            tabularFigures: true,
            singleLine: true,
          ),
      ], spacing: 4),
    );
  }

  Widget _buildActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool visible,
  ) {
    final actionsLabel = l10n.t(L10nKey.shellHeaderChatActions);
    if (!visible) {
      return Semantics(
        button: true,
        enabled: true,
        label: actionsLabel,
        onTap: _openMenuFromRest,
        child: FocusableActionDetector(
          focusNode: _menuFocus,
          child: GestureDetector(
            onTap: _openMenuFromRest,
            child: const SizedBox(width: 1, height: 1),
          ),
        ),
      );
    }
    final overflowBtn = BistreOverflowMenuButton(
      controller: _menuCtrl,
      focusNode: _menuFocus,
      semanticsLabel: actionsLabel,
      idleColor: theme.inkSecondary,
      reduceMotionOverride: widget.reduceMotionOverride,
      onDismiss: widget.onCancelDelete,
      onOpenChanged: (open) {
        if (_menuOpen != open) setState(() => _menuOpen = open);
      },
      menuBuilder: (_, close) => contextMenuEntryList(_buildEntries(l10n), (e) {
        if (e.destructive) BistreHaptics.destructive();
        if (!e.destructive ||
            !widget.confirmBeforeDelete ||
            widget.isConfirmingDelete) {
          close(immediate: true);
        }
        e.onSelected!();
      }, autofocusFirst: true),
    );
    if (isTouchPlatform) return overflowBtn;
    final isPinned = widget.thread.isPinned;
    final pinColor = isPinned ? theme.accentBrass : theme.inkSecondary;
    return bistreRow([
      BistreInteractive(
        semanticsLabel: l10n.t(
          isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
        ),
        focusBorderRadius: 6,
        onTap: widget.onTogglePin,
        builder: (ctx, hovered, _) => SizedBox.square(
          dimension: 24 * iconScaleOf(ctx),
          child: DecoratedBox(
            decoration: bistreBox(
              color: hovered ? theme.hoverTint : null,
              radius: BistreRadius.chip,
              borderColor: hovered && theme.reducedEffects
                  ? theme.borderControl
                  : null,
            ),
            child: Center(
              child: SidebarPinMark(
                pinned: isPinned,
                size: 12,
                color: hovered && !isPinned ? theme.inkPrimary : pinColor,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ),
          ),
        ),
      ),
      overflowBtn,
    ], spacing: 2);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = widget.thread.title;
    final restingMeta = _buildRestingMeta(theme);

    return BistreSpacing.only(b: 2).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPress: isTouchPlatform ? _openMenuFromRest : null,
          child: BistreActionRow(
            selected: widget.isSelected,
            builder: (_, hovered, hasFocusWithin) {
              final showActions =
                  !widget.selectionMode &&
                  (hovered ||
                      hasFocusWithin ||
                      widget.isConfirmingDelete ||
                      _menuOpen ||
                      (isTouchPlatform && widget.isSelected));
              final activeFill = theme.reducedEffects
                  ? theme.bgElevated
                  : (theme.isDark
                        ? BistreHsv.blendOver(
                            theme.accentBrass.withValues(alpha: 0.11),
                            theme.bgElevated,
                          )
                        : BistreHsv.blendOver(
                            theme.accentBrass.withValues(alpha: 0.12),
                            theme.bgSurface,
                          ));
              final activeBorder = theme.reducedEffects
                  ? theme.borderControl
                  : theme.accentBrass.withValues(
                      alpha: theme.isDark ? 0.28 : 0.24,
                    );
              final bulkFill = theme.reducedEffects
                  ? theme.bgElevated
                  : BistreHsv.blendOver(
                      theme.accentWax.withValues(
                        alpha: theme.isDark ? 0.16 : 0.10,
                      ),
                      theme.bgSurface,
                    );
              final rowHighlighted = widget.isBulkSelected || widget.isSelected;
              final railColor = widget.isBulkSelected
                  ? (theme.reducedEffects ? theme.inkPrimary : theme.accentWax)
                  : (theme.reducedEffects
                        ? theme.inkPrimary
                        : theme.accentBrass);
              return BistreFocusWithinRing(
                hasFocusWithin: hasFocusWithin,
                borderRadius: BistreRadius.control,
                reduceMotionOverride: widget.reduceMotionOverride,
                child: EaseDecoration(
                  decoration: bistreBox(
                    color: widget.isBulkSelected
                        ? bulkFill
                        : widget.isSelected
                        ? activeFill
                        : (hovered ? theme.hoverTint : null),
                    radius: BistreRadius.control,
                    borderColor: widget.isBulkSelected
                        ? (theme.reducedEffects
                              ? theme.borderControl
                              : theme.accentWax.withValues(alpha: 0.30))
                        : widget.isSelected
                        ? activeBorder
                        : null,
                  ),
                  child: Stack(
                    children: [
                      BistreSpacing.steb(10, 5, 6, 5).pad(
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 24),
                          child: bistreRow([
                            if (widget.selectionMode)
                              SidebarBulkCheckbox(
                                visible: true,
                                checked: widget.isBulkSelected,
                                semanticsLabel: joinSemanticsLabel(
                                  l10n.t(L10nKey.threadSelect),
                                  title,
                                ),
                                reduceMotionOverride:
                                    widget.reduceMotionOverride,
                                onTap:
                                    widget.onToggleBulkSelect ?? widget.onTap,
                              ),
                            BistreInteractive(
                              focusNode: widget.focusNode,
                              selected: rowHighlighted,
                              showDefaultFocusRing: false,
                              semanticsLabel: joinSemanticsLabel(
                                title,
                                widget.subtitle,
                              ),
                              shortcuts: _kThreadEnterShortcut,
                              onTap: widget.onTap,
                              builder: (_, _, _) => _buildLeading(theme),
                            ).exp,
                            if (widget.runState != ThreadRunState.idle)
                              _ThreadRunMark(state: widget.runState),
                            if (!widget.selectionMode)
                              RestAccessibleActions(
                                visible: showActions,
                                child: showActions
                                    ? FolioFadeSlide(
                                        fade: true,
                                        beginOffset: const Offset(0.06, 0),
                                        duration: BistreMotion.micro,
                                        reduceMotionOverride:
                                            widget.reduceMotionOverride,
                                        child: _buildActions(theme, l10n, true),
                                      )
                                    : _buildActions(theme, l10n, false),
                              ),
                            if (!showActions && restingMeta != null)
                              restingMeta,
                          ], max: true),
                        ),
                      ),
                      if (rowHighlighted)
                        PositionedDirectional(
                          key: ValueKey<String>(
                            'sidebar_thread_rail_${widget.thread.id}',
                          ),
                          start: 1,
                          top: 6,
                          bottom: 6,
                          width: 2.5,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: railColor,
                              borderRadius: const BorderRadius.all(
                                Radius.circular(2),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Sidebar run-state mark pairing pixel-aligned `10 px` [BistreStatusMark]
/// with a bounded GPU-composited VSYNC state-change morph (zero idle tickers).
class _ThreadRunMark extends StatelessWidget {
  const _ThreadRunMark({required this.state});

  final ThreadRunState state;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final (shape, color, key) = switch (state) {
      ThreadRunState.running => (
        BistreStatusShape.ring,
        theme.accentBrass,
        L10nKey.sidebarRunRunning,
      ),
      ThreadRunState.awaitingApproval => (
        BistreStatusShape.triangle,
        theme.statusWarn,
        L10nKey.sidebarRunAwaiting,
      ),
      ThreadRunState.doneUnread => (
        BistreStatusShape.dot,
        theme.accentWax,
        L10nKey.sidebarRunDoneUnread,
      ),
      ThreadRunState.failed => (
        BistreStatusShape.cross,
        theme.statusErr,
        L10nKey.sidebarRunFailed,
      ),
      ThreadRunState.idle => (BistreStatusShape.dot, theme.inkMuted, null),
    };
    return BistreSpacing.sym(6).pad(
      BistreStatusMark(
        shape: shape,
        color: color,
        size: 10,
        semanticsLabel: key == null ? '' : l10n.t(key),
      ),
    );
  }
}
