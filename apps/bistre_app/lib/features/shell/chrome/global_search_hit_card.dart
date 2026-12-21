import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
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
    required this.queryController,
    required this.queryFocus,
    required this.placeholder,
    required this.semanticsLabel,
    required this.onSubmitted,
    required this.onChanged,
    this.trailing,
    required this.children,
  });

  final VoidCallback onDismiss, onSubmitted;
  final bool reduceMotionOverride;
  final FocusOnKeyEventCallback onKeyEvent;
  final double topPadding, maxWidth, maxHeight;
  final TextEditingController queryController;
  final FocusNode queryFocus;
  final String placeholder, semanticsLabel;
  final ValueChanged<String> onChanged;
  final Widget? trailing;
  final List<Widget> children;

  Widget _buildSearchHeader() => Padding(
    padding: BistreSpacing.steb(16, 12, 10, 12),
    child: Row(
      children: [
        const BistreIcon.accent(BistreUiIcon.search),
        const SizedBox(width: BistreSpacing.s12),
        Expanded(
          child: QuillInput(
            controller: queryController,
            focusNode: queryFocus,
            placeholder: placeholder,
            semanticsLabel: semanticsLabel,
            maxLines: 1,
            submitOnEnter: false,
            frameless: true,
            onSubmitted: onSubmitted,
            onChanged: onChanged,
          ),
        ),
        ?trailing,
      ],
    ),
  );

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
                      _buildSearchHeader(),
                      const FolioDivider(),
                      ...children,
                      if (!isTouchPlatform) ...[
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

/// Shared selectable row/card tile used by `CommandPalette` and `GlobalSearchHitCard`.
Widget buildPaletteTile({
  required BistreThemeData theme,
  required String semanticsLabel,
  required bool isSelected,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
  required EdgeInsetsGeometry padding,
  required Widget child,
}) => BistreInteractive(
  semanticsLabel: semanticsLabel,
  selected: isSelected,
  onHoverChanged: (inside) {
    if (inside) onHoverEnter();
  },
  onTap: onTap,
  builder: (_, _, _) => DecoratedBox(
    decoration: bistreBox(
      color: isSelected ? theme.bgSurface : null,
      borderColor: isSelected ? theme.borderControl : null,
      radius: BistreRadius.control,
    ),
    child: Padding(padding: padding, child: child),
  ),
);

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
  final bool isSelected, use24Hour;
  final VoidCallback onHoverEnter, onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final title = hit.threadTitle.trim().isNotEmpty
        ? hit.threadTitle.trim()
        : controller.threads
                  .where(
                    (t) => t.id == hit.threadId && t.title.trim().isNotEmpty,
                  )
                  .firstOrNull
                  ?.title ??
              l10n.t(L10nKey.shellThreadDefaultTitle);
    String timestamp = '';
    if (hit.createdAtMs > 0) {
      final dt = DateTime.fromMillisecondsSinceEpoch(hit.createdAtMs);
      final m = dt.month.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      timestamp =
          '${dt.year}-$m-$d · ${l10n.formatClockTime(dt, use24Hour: use24Hour)}';
    }
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: buildPaletteTile(
        theme: theme,
        semanticsLabel: '$title, $roleLabel, $timestamp: ${hit.snippet}',
        isSelected: isSelected,
        onHoverEnter: onHoverEnter,
        onTap: onTap,
        padding: BistreSpacing.xy(10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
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
                    role: isSelected
                        ? InkTextRole.labelStrong
                        : InkTextRole.bodyCompact,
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
            ),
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
    );
  }
}

/// Shared controller, focus, scroll, and keyboard-selection lifecycle for
/// `CommandPalette` and `GlobalSearchModal`.
mixin PaletteModalStateMixin<T extends StatefulWidget> on State<T> {
  String get initialPaletteQuery => '';
  bool get paletteReduceMotion;

  late final TextEditingController queryController = TextEditingController(
    text: initialPaletteQuery,
  );
  final FocusNode queryFocus = FocusNode();
  final ScrollController scrollCtrl = ScrollController();
  final Map<int, GlobalKey> itemKeys = {};
  int selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) queryFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    queryController.dispose();
    queryFocus.dispose();
    scrollCtrl.dispose();
    super.dispose();
  }

  void selectAndReveal(int index) {
    setState(() => selectedIndex = index);
    BistreListboxScroll.revealKeyedItem(
      context,
      itemKeys[index],
      alignment: 0.5,
      alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
      reduceMotionOverride: paletteReduceMotion,
    );
  }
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
  if (event is! KeyDownEvent || isImeComposing(editingValue)) {
    return KeyEventResult.ignored;
  }
  final next = BistreListboxStep.nextIndex(
    event,
    currentIndex: selectedIndex,
    itemCount: itemCount,
    composingValue: editingValue,
  );
  if (next != null) {
    onSelect(next);
    return KeyEventResult.handled;
  }
  if ((event.logicalKey == LogicalKeyboardKey.enter ||
          event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
      itemCount > 0) {
    onActivate();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}
