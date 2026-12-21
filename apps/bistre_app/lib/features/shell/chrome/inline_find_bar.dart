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
///
/// Keeps the active conversation feed visible, highlights matching text spans inline,
/// displays the active match index / total count, and supports Previous/Next stepping
/// via buttons, `Enter`, and `Shift+Enter`.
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
  final VoidCallback onClose;
  final VoidCallback onOpenGlobalSearch;

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent || isImeComposing(textController.value)) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      final delta = HardwareKeyboard.instance.isShiftPressed ? -1 : 1;
      unawaited(controller.stepInlineFind(delta));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _matchStatusText(BistreLocalizationController l10n) {
    if (controller.searchQuery.isEmpty) return '';
    final total = controller.searchMatches.length;
    if (total == 0) return l10n.t(L10nKey.chatFindNoMatches);
    final activeIdx = controller.activeSearchMatchIndex;
    final current = activeIdx >= 0 ? activeIdx + 1 : 1;
    return l10n.t(L10nKey.chatFindMatchCount, <String, Object?>{
      'current': current,
      'total': total,
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final hint = l10n.t(L10nKey.chatFindPlaceholder);
    return ListenableBuilder(
      listenable: controller.search,
      builder: (context, _) {
        final hasMatches = controller.searchMatches.isNotEmpty;
        final statusText = _matchStatusText(l10n);
        return Focus(
          onKeyEvent: (_, event) => _handleKeyEvent(event),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: 180,
                  maxWidth: (MediaQuery.sizeOf(context).width - 64).clamp(
                    180.0,
                    360.0,
                  ),
                ),
                child: QuillInput(
                  controller: textController,
                  focusNode: focusNode,
                  placeholder: hint,
                  semanticsLabel: hint,
                  maxLines: 1,
                  submitOnEnter: false,
                  onSubmitted: () => unawaited(controller.stepInlineFind(1)),
                  onChanged: (q) => unawaited(controller.updateSearch(q)),
                ),
              ),
              if (statusText.isNotEmpty)
                BistreLiveStatus.text(
                  statusText,
                  color: hasMatches ? theme.inkSecondary : theme.inkMuted,
                  padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
                  debounce: BistreLiveStatus.defaultDebounce,
                ),
              BistreIconButton(
                icon: BistreUiIcon.chevronUp,
                size: 14,
                dimension: 30,
                semanticsLabel: l10n.t(L10nKey.chatFindPrev),
                onPressed: hasMatches
                    ? () => unawaited(controller.stepInlineFind(-1))
                    : null,
              ),
              BistreIconButton(
                icon: BistreUiIcon.chevronDown,
                size: 14,
                dimension: 30,
                semanticsLabel: l10n.t(L10nKey.chatFindNext),
                onPressed: hasMatches
                    ? () => unawaited(controller.stepInlineFind(1))
                    : null,
              ),
              InkChip(
                label: l10n.t(L10nKey.chatSearchAllScope),
                tooltip: l10n.t(L10nKey.chatSearchAllScopeHint),
                selected: false,
                onSelected: onOpenGlobalSearch,
              ),
              BistreIconButton(
                icon: BistreUiIcon.close,
                size: 14,
                dimension: 30,
                semanticsLabel: l10n.t(L10nKey.shellClose),
                onPressed: onClose,
              ),
            ],
          ),
        );
      },
    );
  }
}
