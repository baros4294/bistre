import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Shared top-aligned keyboard-navigable modal frame used by `CommandPalette` and
/// `GlobalSearchModal`.
class PaletteModalFrame extends StatelessWidget {
  const PaletteModalFrame({
    super.key,
    required this.onDismiss,
    required this.reduceMotionOverride,
    required this.onKeyEvent,
    required this.topPadding,
    required this.maxWidth,
    required this.maxHeight,
    required this.children,
  });

  final VoidCallback onDismiss;
  final bool reduceMotionOverride;
  final FocusOnKeyEventCallback onKeyEvent;
  final double topPadding;
  final double maxWidth;
  final double maxHeight;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioModalBackdrop(
      onDismiss: onDismiss,
      reduceMotionOverride: reduceMotionOverride,
      alignment: AlignmentDirectional.topCenter,
      child: Padding(
        padding: BistreSpacing.steb(
          BistreSpacing.s16,
          topPadding,
          BistreSpacing.s16,
          BistreSpacing.s16,
        ),
        child: Focus(
          onKeyEvent: onKeyEvent,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxWidth,
              maxHeight: maxHeight,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.surface,
                boxShadow: theme.floatingShadow,
              ),
              child: ClipRRect(
                borderRadius: BistreRadius.surface,
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  padding: EdgeInsetsDirectional.zero,
                  borderRadius: 14,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ...children,
                      if (!isTouchPlatform) const _PaletteKeycapFooter(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders a `+`-separated keyboard shortcut combo as compact keycap pills.
Widget buildPaletteKeycaps(BistreThemeData theme, String combo) {
  final keys = combo.split('+');
  return Directionality(
    textDirection: TextDirection.ltr,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < keys.length; i++) ...[
          if (i > 0) const SizedBox(width: 3),
          DecoratedBox(
            decoration: bistreBox(
              color: theme.bgSurface,
              borderColor: theme.borderHairline,
              radius: BistreRadius.chip,
            ),
            child: Padding(
              padding: BistreSpacing.xy(6, 2),
              child: Text(
                keys[i],
                style: BistreTypography.codeBlock(
                  theme.inkMuted,
                  config: theme.typography,
                ).copyWith(fontSize: 11, height: 14 / 11),
              ),
            ),
          ),
        ],
      ],
    ),
  );
}

/// Desktop keyboard shortcut footer shared by `CommandPalette` and `GlobalSearchModal`.
class _PaletteKeycapFooter extends StatelessWidget {
  const _PaletteKeycapFooter();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const FolioDivider(),
        ColoredBox(
          color: theme.bgSurface,
          child: Padding(
            padding: BistreSpacing.xy(14, 7),
            child: Row(
              children: [
                buildPaletteKeycaps(theme, '↑+↓'),
                const SizedBox(width: 10),
                buildPaletteKeycaps(theme, 'Enter'),
                const Spacer(),
                buildPaletteKeycaps(theme, 'Esc'),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Result card rendered inside `GlobalSearchModal` displaying the chat title,
/// speaker role, formatted timestamp, and matched snippet.
class GlobalSearchHitCard extends StatelessWidget {
  const GlobalSearchHitCard({
    super.key,
    required this.controller,
    required this.hit,
    required this.isSelected,
    required this.use24Hour,
    required this.onHoverEnter,
    required this.onTap,
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final bool isSelected;
  final bool use24Hour;
  final VoidCallback onHoverEnter;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final title = resolveGlobalSearchThreadTitle(controller, hit, l10n);
    final timestamp = formatGlobalSearchTimestamp(
      hit.createdAtMs,
      l10n,
      use24Hour: use24Hour,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: BistreInteractive(
        semanticsLabel: '$title, $roleLabel, $timestamp: ${hit.snippet}',
        selected: isSelected,
        onHoverChanged: (inside) {
          if (inside) onHoverEnter();
        },
        onTap: onTap,
        builder: (_, _, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: isSelected ? theme.bgSurface : null,
            borderRadius: BistreRadius.control,
            border: isSelected ? Border.all(color: theme.borderControl) : null,
          ),
          child: Padding(
            padding: BistreSpacing.xy(10, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildHeaderRow(theme, title, roleLabel, timestamp),
                const SizedBox(height: 4),
                InkText.compact(
                  hit.snippet,
                  color: theme.inkSecondary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderRow(
    BistreThemeData theme,
    String title,
    String roleLabel,
    String timestamp,
  ) => Row(
    children: [
      BistreIcon(
        BistreUiIcon.chat,
        size: 13,
        color: isSelected ? theme.accentBrass : theme.inkSecondary,
      ),
      const SizedBox(width: 6),
      Expanded(
        child: InkText(
          title,
          role: isSelected ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
          color: theme.inkPrimary,
          singleLine: true,
        ),
      ),
      const SizedBox(width: 8),
      InkText.caption(roleLabel, color: theme.accentBrass),
      if (timestamp.isNotEmpty) ...[
        const SizedBox(width: 8),
        InkText.caption(timestamp, color: theme.inkMuted),
      ],
    ],
  );
}

String resolveGlobalSearchThreadTitle(
  FolioController ctrl,
  EngineSearchHit hit,
  BistreLocalizationController l10n,
) {
  final fromHit = hit.threadTitle.trim();
  if (fromHit.isNotEmpty) return fromHit;
  for (final t in ctrl.threads) {
    if (t.id == hit.threadId && t.title.trim().isNotEmpty) return t.title;
  }
  return l10n.t(L10nKey.shellThreadDefaultTitle);
}

String formatGlobalSearchTimestamp(
  int createdAtMs,
  BistreLocalizationController l10n, {
  required bool use24Hour,
}) {
  if (createdAtMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
  final mm = dt.month.toString().padLeft(2, '0');
  final dd = dt.day.toString().padLeft(2, '0');
  final clock = l10n.formatClockTime(dt, use24Hour: use24Hour);
  return '${dt.year}-$mm-$dd · $clock';
}

/// Shared keyboard navigation handler for `CommandPalette` and `GlobalSearchModal`.
KeyEventResult handlePaletteKeyEvent({
  required KeyEvent event,
  required TextEditingValue editingValue,
  required int itemCount,
  required int selectedIndex,
  required ValueChanged<int> onSelect,
  required VoidCallback onActivate,
}) {
  if (event is! KeyDownEvent ||
      isImeComposing(editingValue) ||
      itemCount == 0) {
    return KeyEventResult.ignored;
  }
  final key = event.logicalKey;
  if (key == LogicalKeyboardKey.arrowDown) {
    onSelect((selectedIndex + 1) % itemCount);
    return KeyEventResult.handled;
  }
  if (key == LogicalKeyboardKey.arrowUp) {
    onSelect((selectedIndex - 1 + itemCount) % itemCount);
    return KeyEventResult.handled;
  }
  if (key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter) {
    onActivate();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}

/// Scrolls the selected item in a palette modal into view on the next frame.
void ensurePaletteItemVisible({
  required BuildContext Function() contextOf,
  required GlobalKey? itemKey,
  required bool reduceMotionOverride,
}) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = itemKey?.currentContext;
    if (ctx == null || !ctx.mounted) return;
    Scrollable.ensureVisible(
      ctx,
      duration: BistreMotion.leaveDuration(
        contextOf(),
        reduceMotionOverride: reduceMotionOverride,
      ),
      alignment: 0.5,
    );
  });
}
