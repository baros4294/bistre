import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart' show FolioPresence;
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// GPU-composited VSYNC reveal/dismiss host for [InlineFindBar] backed by [FolioPresence].
class InlineFindBarHost extends StatelessWidget {
  const InlineFindBarHost({
    super.key,
    required this.visible,
    required this.reduceMotionOverride,
    required this.controller,
    required this.textController,
    required this.focusNode,
    required this.onClose,
    required this.onOpenGlobalSearch,
    this.initialVisible,
    this.onDismissed,
  });

  final bool visible, reduceMotionOverride;
  final bool? initialVisible;
  final FolioController controller;
  final TextEditingController textController;
  final FocusNode focusNode;
  final VoidCallback onClose, onOpenGlobalSearch;
  final VoidCallback? onDismissed;

  @override
  Widget build(BuildContext context) => FolioPresence(
    visible: visible,
    animateEntrance: initialVisible == false,
    beginOffset: const Offset(0, -0.18),
    reduceMotionOverride: reduceMotionOverride,
    onExitComplete: onDismissed,
    child: visible
        ? BistreSpacing.only(t: 8).pad(
            LayoutBuilder(
              builder: (_, constraints) {
                final findBar = InlineFindBar(
                  controller: controller,
                  textController: textController,
                  focusNode: focusNode,
                  onClose: onClose,
                  onOpenGlobalSearch: onOpenGlobalSearch,
                );
                if (constraints.maxWidth < 480) return findBar;
                return Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: findBar,
                  ),
                );
              },
            ),
          )
        : null,
  );
}

/// Architectural floating folio in-thread find bar (`Ctrl+F`) with live
/// tabular match counter and quiet borderless navigation controls.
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
        size: 13,
        dimension: 28,
        semanticsLabel: label,
        onPressed: onPressed,
      );

  Widget _buildInputRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String hint,
  ) => ListenableBuilder(
    listenable: Listenable.merge([textController, focusNode]),
    builder: (_, _) {
      final hasText = textController.text.isNotEmpty;
      return bistreRow([
        BistreUiIcon.search.glyph(
          14,
          hasText || focusNode.hasFocus ? theme.accentBrass : theme.inkMuted,
        ),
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
          onChanged: (q) =>
              unawaited(controller.threadSearchController.updateSearch(q)),
        ).exp,
        if (hasText)
          bistreCloseButton(
            l10n.t(L10nKey.settingsClearSearch),
            () {
              textController.clear();
              unawaited(controller.threadSearchController.updateSearch(''));
              focusNode.requestFocus();
            },
            key: const ValueKey<String>('inline_find_clear_query'),
            size: 12,
            dimension: 28,
          ),
      ], max: true);
    },
  );

  Widget _buildScopeAction(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final label = l10n.t(L10nKey.chatSearchAllScope);
    final hint = l10n.t(L10nKey.chatSearchAllScopeHint);
    return HoverHint(
      message: hint,
      child: BistreInteractive(
        key: const ValueKey<String>('inline_find_all_chats'),
        semanticsLabel: label,
        focusBorderRadius: BistreRadius.r6,
        onTap: onOpenGlobalSearch,
        builder: (_, hovered, _) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 28),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: hovered ? theme.hoverTint : null,
              borderRadius: BorderRadius.circular(BistreRadius.r6),
            ),
            child: Center(
              widthFactor: 1,
              child: BistreSpacing.xy(7, 4).pad(
                InkText.caption(
                  label,
                  color: hovered ? theme.inkPrimary : theme.inkSecondary,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCounter(
    BistreThemeData theme,
    String announcement,
    String counterLabel,
    bool hasMatches,
  ) => BistreLiveStatus(
    announcement: announcement,
    debounce: BistreLiveStatus.defaultDebounce,
    child: BistreSpacing.xy(4, 0).pad(
      InkText.caption(
        counterLabel,
        key: const ValueKey<String>('inline_find_counter'),
        color: hasMatches
            ? theme.inkPrimary
            : BistreAccentOption.readableInk(theme.statusWarn, <Color>[
                theme.bgElevated,
              ], theme.inkSecondary),
        fontWeight: hasMatches ? FontWeight.w500 : FontWeight.w400,
        tabularFigures: true,
        textDirection: TextDirection.ltr,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final hint = l10n.t(L10nKey.chatFindPlaceholder);
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final rawScale = MediaQuery.textScalerOf(context).scale(1.0);
    final scale = rawScale > 0 ? rawScale : 1.0;
    return ListenableBuilder(
      listenable: controller.search,
      builder: (context, _) {
        final search = controller.threadSearchController;
        final total = search.searchMatches.length;
        final hasMatches = total > 0;
        final activeIdx = search.activeSearchMatchIndex;
        final hasQuery = search.searchQuery.isNotEmpty;
        final announcement = !hasQuery
            ? ''
            : total == 0
            ? l10n.t(L10nKey.chatFindNoMatches)
            : l10n.t(L10nKey.chatFindMatchCount, {
                'current': activeIdx >= 0 ? activeIdx + 1 : 1,
                'total': total,
              });
        final counterLabel = !hasQuery
            ? ''
            : total == 0
            ? '0 / 0'
            : '${activeIdx >= 0 ? activeIdx + 1 : 1} / $total';
        final prevBtn = _iconBtn(
          BistreUiIcon.chevronUp,
          l10n.t(L10nKey.chatFindPrev),
          hasMatches ? () => unawaited(search.stepInlineFind(-1)) : null,
        );
        final nextBtn = _iconBtn(
          BistreUiIcon.chevronDown,
          l10n.t(L10nKey.chatFindNext),
          hasMatches ? () => unawaited(search.stepInlineFind(1)) : null,
        );
        final scopeBtn = _buildScopeAction(theme, l10n);
        final closeBtn = _iconBtn(
          BistreUiIcon.close,
          l10n.t(L10nKey.shellClose),
          onClose,
        );
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) => _handleKeyEvent(event),
          child: ListenableBuilder(
            listenable: focusNode,
            builder: (_, child) => bistrePanel(
              theme.bgElevated,
              radius: BistreRadius.card,
              border: focusNode.hasFocus ? theme.accentBrass : ruleColor,
              boxShadow: folioFloatingShadows(theme),
              child: child,
            ),
            child: LayoutBuilder(
              builder: (_, constraints) {
                final singleRow = constraints.maxWidth >= 400 * scale;
                if (singleRow) {
                  return BistreSpacing.steb(12, 4, 6, 4).pad(
                    bistreRow(
                      [
                        _buildInputRow(theme, l10n, hint).exp,
                        if (counterLabel.isNotEmpty)
                          _buildCounter(
                            theme,
                            announcement,
                            counterLabel,
                            hasMatches,
                          ),
                        SizedBox(
                          width: 1,
                          height: 16,
                          child: ColoredBox(color: ruleColor),
                        ),
                        bistreRow([
                          prevBtn,
                          nextBtn,
                          scopeBtn,
                          closeBtn,
                        ], spacing: 2),
                      ],
                      spacing: 6,
                      max: true,
                    ),
                  );
                }
                return bistreColumn([
                  BistreSpacing.steb(12, 6, 10, 6).pad(
                    bistreRow(
                      [
                        _buildInputRow(theme, l10n, hint).exp,
                        if (counterLabel.isNotEmpty)
                          _buildCounter(
                            theme,
                            announcement,
                            counterLabel,
                            hasMatches,
                          ),
                      ],
                      spacing: 6,
                      max: true,
                    ),
                  ),
                  const FolioDivider(),
                  BistreSpacing.steb(6, 3, 6, 3).pad(
                    bistreRow(
                      [
                        prevBtn,
                        nextBtn,
                        Expanded(
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: scopeBtn,
                          ),
                        ),
                        closeBtn,
                      ],
                      spacing: 2,
                      max: true,
                    ),
                  ),
                ]);
              },
            ),
          ),
        );
      },
    );
  }
}
