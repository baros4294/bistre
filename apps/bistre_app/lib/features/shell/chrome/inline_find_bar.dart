import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Compact in-thread find bar docked beneath the chat header (`Ctrl+F`).
class InlineFindBar extends StatelessWidget {
  const InlineFindBar({
    super.key,
    required this.controller,
    required this.textController,
    required this.focusNode,
    required this.onClose,
    required this.onOpenGlobalSearch,
  });

  final FolioController controller;
  final TextEditingController textController;
  final FocusNode focusNode;
  final VoidCallback onClose, onOpenGlobalSearch;

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent &&
        !isImeComposing(textController.value) &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      unawaited(
        controller.threadSearchController.stepInlineFind(
          HardwareKeyboard.instance.isShiftPressed ? -1 : 1,
        ),
      );
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _iconBtn(BistreUiIcon icon, String label, VoidCallback? onPressed) =>
      BistreIconButton(
        icon: icon,
        size: 14,
        dimension: 30,
        semanticsLabel: label,
        onPressed: onPressed,
      );

  static const double _compactStackBreakpoint = 460;

  Widget _buildInputRow(BistreThemeData theme, String hint) => bistreRow([
    BistreUiIcon.search.glyph(13, theme.inkMuted),
    const SizedBox(width: 8),
    QuillInput(
      controller: textController,
      focusNode: focusNode,
      placeholder: hint,
      semanticsLabel: hint,
      maxLines: 1,
      submitOnEnter: false,
      frameless: true,
      showFocusBorder: false,
      onSubmitted: () =>
          unawaited(controller.threadSearchController.stepInlineFind(1)),
      onChanged: (q) => unawaited(controller.updateSearch(q)),
    ).exp,
  ], max: true);

  List<Widget> _buildNavControls(
    BistreLocalizationController l10n,
    BistreThemeData theme,
    String statusText,
    bool hasMatches,
  ) => [
    if (statusText.isNotEmpty)
      BistreLiveStatus(
        announcement: statusText,
        debounce: BistreLiveStatus.defaultDebounce,
        child: BistreSpacing.xy(6, 0).pad(
          InkText.caption(
            statusText,
            color: hasMatches ? theme.inkSecondary : theme.inkMuted,
            tabularFigures: true,
          ),
        ),
      ),
    for (final (icon, key, delta) in const [
      (BistreUiIcon.chevronUp, L10nKey.chatFindPrev, -1),
      (BistreUiIcon.chevronDown, L10nKey.chatFindNext, 1),
    ])
      _iconBtn(
        icon,
        l10n.t(key),
        hasMatches
            ? () => unawaited(
                controller.threadSearchController.stepInlineFind(delta),
              )
            : null,
      ),
    InkChip(
      label: l10n.t(L10nKey.chatSearchAllScope),
      tooltip: l10n.t(L10nKey.chatSearchAllScopeHint),
      selected: false,
      onSelected: onOpenGlobalSearch,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final hint = l10n.t(L10nKey.chatFindPlaceholder);
    return ListenableBuilder(
      listenable: controller.search,
      builder: (context, _) {
        final total = controller.threadSearchController.searchMatches.length;
        final hasMatches = total > 0;
        final activeIdx =
            controller.threadSearchController.activeSearchMatchIndex;
        final statusText = controller.threadSearchController.searchQuery.isEmpty
            ? ''
            : total == 0
            ? l10n.t(L10nKey.chatFindNoMatches)
            : l10n.t(L10nKey.chatFindMatchCount, {
                'current': activeIdx >= 0 ? activeIdx + 1 : 1,
                'total': total,
              });
        final inputRow = _buildInputRow(theme, hint);
        final navControls = _buildNavControls(
          l10n,
          theme,
          statusText,
          hasMatches,
        );
        final closeBtn = _iconBtn(
          BistreUiIcon.close,
          l10n.t(L10nKey.shellClose),
          onClose,
        );
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) => _handleKeyEvent(event),
          child: bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.card,
            border: theme.borderHairline,
            boxShadow: theme.cardShadow,
            padding: BistreSpacing.steb(10, 4, 6, 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                if (!constraints.maxWidth.isFinite) {
                  return bistreRow([
                    SizedBox(width: 240, child: inputRow),
                    ...navControls,
                    closeBtn,
                  ], spacing: 4);
                }
                final textScale = MediaQuery.textScalerOf(context).scale(1.0);
                final stacked =
                    constraints.maxWidth / textScale < _compactStackBreakpoint;
                if (stacked) {
                  return bistreColumn([
                    bistreRow([inputRow.exp, closeBtn], spacing: 4, max: true),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: bistreWrap(
                        navControls,
                        spacing: 4,
                        alignment: WrapAlignment.end,
                        center: true,
                      ),
                    ),
                  ], spacing: 4);
                }
                return bistreRow(
                  [inputRow.exp, ...navControls, closeBtn],
                  spacing: 4,
                  max: true,
                );
              },
            ),
          ),
        );
      },
    );
  }
}
