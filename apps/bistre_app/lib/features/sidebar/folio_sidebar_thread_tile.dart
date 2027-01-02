import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_focus_ring.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/content_direction.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/ink_text_style.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import '../shell/screen/folio_shell_parts.dart' show resolveThreadDisplayTitle;
import 'folio_sidebar_bulk_bar.dart';
import 'folio_sidebar_rows.dart';

const Map<ShortcutActivator, Intent> _kThreadEnterShortcut = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
};

/// Thread history row with flat tonal active/hover hierarchy, subtle tabular
/// timestamp at rest, VSYNC live streaming indicator, and quiet hover/focus-reveal
/// row actions (`32 dp` desktop / `44 dp` mobile).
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
    this.suppressActiveChrome = false,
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
  final bool confirmBeforeDelete, reduceMotionOverride, suppressActiveChrome;
  final FocusNode? focusNode;

  @override
  State<ThreadListTile> createState() => _ThreadListTileState();
}

class _ThreadListTileState extends State<ThreadListTile> {
  FocusNode? _menuFocus;
  FolioOverlayController? _menuCtrl;
  bool _menuOpen = false;

  FocusNode get _ensureMenuFocus =>
      _menuFocus ??= FocusNode(debugLabel: 'thread_tile_actions');
  FolioOverlayController get _ensureMenuCtrl =>
      _menuCtrl ??= FolioOverlayController();

  @override
  void dispose() {
    _menuCtrl?.dispose();
    _menuFocus?.dispose();
    super.dispose();
  }

  void _openMenuFromRest() {
    _ensureMenuCtrl.show();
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

  Widget _buildTitleText(BistreThemeData theme, String title) {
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

  Widget _buildLeading(BistreThemeData theme, String title) => bistreColumn([
    OwnDirection(text: title, child: _buildTitleText(theme, title)),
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
        if (showPin) BistreUiIcon.pinFilled.glyph(10, theme.accentBrass),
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
  ) {
    final actionsLabel = l10n.t(L10nKey.shellHeaderChatActions);
    final overflowBtn = BistreOverflowMenuButton(
      controller: _ensureMenuCtrl,
      focusNode: _ensureMenuFocus,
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
    return bistreRow([
      BistreIconButton(
        icon: isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        morphIcon: true,
        size: 12,
        dimension: 24,
        color: isPinned ? theme.accentBrass : theme.inkSecondary,
        semanticsLabel: l10n.t(
          isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
        ),
        onPressed: widget.onTogglePin,
      ),
      overflowBtn,
    ], spacing: 2);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = resolveThreadDisplayTitle(widget.thread, l10n);
    final restingMeta = _buildRestingMeta(theme);

    final touchViewport =
        isTouchPlatform || ViewportLayoutScope.isTouchViewportOf(context);
    final rowMinHeight = touchViewport ? 34.0 : 22.0;

    final actionRow = BistreActionRow(
      selected: widget.isSelected,
      repaintBoundary: true,
      builder: (_, hovered, hasFocusWithin) {
        final showActions =
            !widget.selectionMode &&
            (hovered ||
                hasFocusWithin ||
                widget.isConfirmingDelete ||
                _menuOpen ||
                (isTouchPlatform && widget.isSelected));
        final activeFill = theme.bgElevated;
        final bulkFill = theme.reducedEffects
            ? theme.bgElevated
            : BistreHsv.blendOver(
                theme.accentWax.withValues(alpha: theme.isDark ? 0.22 : 0.12),
                theme.bgSurface,
              );
        final showSelectedChrome =
            widget.isSelected && !widget.suppressActiveChrome;
        final rowHighlighted = widget.isBulkSelected || widget.isSelected;
        final cardContent =
            BistreSpacing.steb(widget.isSelected ? 7 : 10, 6, 6, 6).pad(
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: rowMinHeight),
                child: bistreRow([
                  if (showSelectedChrome && !widget.selectionMode) ...[
                    folioBookmarkBar(theme),
                    const SizedBox(width: 8),
                  ] else if (widget.isSelected && !widget.selectionMode) ...[
                    const SizedBox(width: 10.5),
                  ],
                  if (widget.selectionMode)
                    SidebarBulkCheckbox(
                      visible: true,
                      checked: widget.isBulkSelected,
                      semanticsLabel: joinSemanticsLabel(
                        l10n.t(L10nKey.threadSelect),
                        title,
                      ),
                      reduceMotionOverride: widget.reduceMotionOverride,
                      onTap: widget.onToggleBulkSelect ?? widget.onTap,
                    ),
                  BistreInteractive(
                    focusNode: widget.focusNode,
                    selected: rowHighlighted,
                    showDefaultFocusRing: false,
                    semanticsLabel: joinSemanticsLabel(title, widget.subtitle),
                    shortcuts: _kThreadEnterShortcut,
                    onTap: widget.onTap,
                    builder: (_, _, _) => _buildLeading(theme, title),
                  ).exp,
                  if (widget.runState != ThreadRunState.idle)
                    _ThreadRunMark(state: widget.runState),
                  if (!widget.selectionMode)
                    RestAccessibleActions(
                      visible: showActions,
                      reduceMotionOverride: widget.reduceMotionOverride,
                      childBuilder: (_) => _buildActions(theme, l10n),
                    ),
                  if (!showActions && restingMeta != null) restingMeta,
                ], max: true),
              ),
            );
        final card = EaseDecoration(
          snap: widget.suppressActiveChrome,
          decoration: showSelectedChrome
              ? folioActiveCardDecoration(
                  theme,
                  fill: widget.isBulkSelected ? bulkFill : activeFill,
                )
              : BoxDecoration(
                  color: widget.isBulkSelected
                      ? bulkFill
                      : (!widget.isSelected && hovered
                            ? theme.hoverTint
                            : null),
                  borderRadius: BistreRadius.card,
                  border: widget.isBulkSelected
                      ? Border.all(color: folioBorderColor(theme))
                      : null,
                ),
          child: showSelectedChrome && !theme.reducedEffects
              ? ClipRRect(
                  borderRadius: BistreRadius.card,
                  child: Folio3DBevelOverlay(child: cardContent),
                )
              : cardContent,
        );
        return BistreFocusWithinRing(
          hasFocusWithin: hasFocusWithin,
          borderRadius: BistreRadius.control,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: card,
        );
      },
    );

    return BistreSpacing.only(b: 2).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n),
        child: isTouchPlatform
            ? GestureDetector(
                behavior: HitTestBehavior.translucent,
                onLongPress: _openMenuFromRest,
                child: actionRow,
              )
            : actionRow,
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
