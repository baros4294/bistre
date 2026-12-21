import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import '../screen/folio_shell_parts.dart';

/// Formats a localized label with an optional keyboard shortcut hint.
String formatHeaderTooltip(
  BistreLocalizationController l10n,
  String label,
  String shortcut,
) => shortcut.trim().isEmpty
    ? label
    : l10n.t(L10nKey.shellTooltipWithShortcut, <String, Object?>{
        'label': label,
        'shortcut': shortcut.trim(),
      });

/// Adaptive trailing action cluster for the chat header (wide buttons + overflow menu).
class ChatHeaderActions extends StatelessWidget {
  const ChatHeaderActions({
    super.key,
    required this.controller,
    required this.isWide,
    required this.canDockInspector,
    required this.sidebarOpen,
    required this.stacked,
    required this.onToggleSearch,
  });

  final FolioController controller;
  final bool isWide;
  final bool canDockInspector;
  final bool sidebarOpen;
  final bool stacked;
  final VoidCallback onToggleSearch;

  Widget _btn(
    BistreLocalizationController l10n,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback onPressed, {
    bool? active,
    String? shortcutId,
  }) {
    final label = l10n.t(key);
    return BistreIconButton(
      icon: icon,
      active: active ?? false,
      toggled: active,
      semanticsLabel: label,
      tooltip: shortcutId == null
          ? null
          : formatHeaderTooltip(
              l10n,
              label,
              controller.shortcutFor(shortcutId),
            ),
      onPressed: onPressed,
    );
  }

  Widget _buildMenuList(
    BuildContext context,
    void Function({bool immediate}) close,
  ) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final thread = ctrl.activeThread;
    final hasMsg = ctrl.visibleBranchNodes.isNotEmpty;
    final showKeys =
        !isPhoneWidth(context) && textScaleOf(context) < kHeaderStackTextScale;
    final canRegen =
        thread != null &&
        !ctrl.isStreaming &&
        !ctrl.isGeneratingTitle(thread.id);
    ContextMenuRow row(
      BistreUiIcon icon,
      L10nKey key,
      VoidCallback? action, {
      String? shortcutId,
      bool active = false,
      bool autofocus = false,
    }) => ContextMenuRow(
      icon: icon,
      label: l10n.t(key),
      shortcut: showKeys && shortcutId != null
          ? ctrl.shortcutFor(shortcutId)
          : '',
      active: active,
      autofocus: autofocus,
      onSelected: action == null
          ? null
          : () {
              close();
              action();
            },
    );
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row(
            BistreUiIcon.search,
            L10nKey.shellHeaderSearchMessages,
            onToggleSearch,
            shortcutId: 'search',
            active: ctrl.searchPanelOpen,
            autofocus: true,
          ),
          row(
            BistreUiIcon.sliders,
            L10nKey.chatInspectorTitle,
            ctrl.toggleInspector,
            active: ctrl.inspectorOpen,
          ),
          row(
            BistreUiIcon.keyboard,
            L10nKey.shortcutPalette,
            ctrl.toggleCommandPalette,
            shortcutId: 'palette',
          ),
          if (thread != null && (thread.isPinned || hasMsg)) ...[
            const Padding(
              padding: EdgeInsetsDirectional.symmetric(vertical: 4),
              child: FolioDivider(),
            ),
            row(
              thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
              thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
              () => unawaited(ctrl.togglePinThread(thread.id)),
              active: thread.isPinned,
            ),
          ],
          if (thread != null && hasMsg)
            row(
              BistreUiIcon.refresh,
              L10nKey.threadRegenerateTitle,
              canRegen
                  ? () => unawaited(ctrl.regenerateThreadTitle(thread.id))
                  : null,
            ),
        ],
      ),
    );
  }

  Widget _buildOverflowTrigger(BistreLocalizationController l10n) {
    final label = l10n.t(L10nKey.shellHeaderChatActions);
    return BistreOverflowMenuButton(
      key: const ValueKey<String>('chat_header_overflow'),
      semanticsLabel: label,
      tooltip: formatHeaderTooltip(
        l10n,
        label,
        controller.shortcutFor('palette'),
      ),
      dimension: 34,
      preferredWidth: 268,
      reduceMotionOverride: controller.reduceMotionOverride,
      menuBuilder: (_, close) => ListenableBuilder(
        listenable: controller,
        builder: (c, _) => _buildMenuList(c, close),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final tabs = ctrl.openTabs.length;
    final bg = ctrl.backgroundStreamingCount;
    final items = <Widget>[
      if (!isWide && (tabs > 1 || bg > 0)) ...[
        CompactTabBadge(
          count: tabs,
          backgroundStreaming: bg > 0,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          semanticsLabel: l10n.t(L10nKey.shellTabsCount, {'count': tabs}),
          onPressed: ctrl.openTabSwitcher,
        ),
        const SizedBox(width: 4),
      ],
      if (!isWide || !sidebarOpen)
        _btn(
          l10n,
          BistreUiIcon.newChat,
          L10nKey.sidebarNewFolio,
          () => unawaited(ctrl.createNewFolio()),
          shortcutId: 'new_chat',
        ),
      if (isWide) ...[
        _btn(
          l10n,
          BistreUiIcon.search,
          L10nKey.shellHeaderSearchMessages,
          onToggleSearch,
          active: ctrl.searchPanelOpen,
          shortcutId: 'search',
        ),
        _btn(
          l10n,
          BistreUiIcon.sliders,
          L10nKey.chatInspectorTitle,
          ctrl.toggleInspector,
          active: ctrl.inspectorOpen,
        ),
        if (canDockInspector)
          _btn(
            l10n,
            BistreUiIcon.bookOpen,
            L10nKey.paletteSplitView,
            ctrl.toggleSplitView,
            active: ctrl.splitViewOpen,
          ),
        _btn(
          l10n,
          BistreUiIcon.server,
          L10nKey.studioTitle,
          ctrl.toggleStudioPane,
          active: ctrl.studioPaneOpen,
        ),
      ],
      _buildOverflowTrigger(l10n),
      if (isWide && !sidebarOpen)
        _btn(
          l10n,
          BistreUiIcon.settings,
          L10nKey.sidebarSettings,
          ctrl.openSettings,
          shortcutId: 'settings',
        ),
    ];
    return stacked
        ? Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: BistreSpacing.s4,
            children: items,
          )
        : Row(mainAxisSize: MainAxisSize.min, children: items);
  }
}
