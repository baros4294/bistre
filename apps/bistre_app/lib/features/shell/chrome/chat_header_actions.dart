import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import '../screen/folio_shell_parts.dart';
import 'thread_export_sheet.dart';

/// Single source of truth for thread export formats, icons, and l10n keys.
enum ChatExportFormat {
  markdown(
    BistreUiIcon.exportIcon,
    L10nKey.chatInspectorExportMd,
    L10nKey.paletteExportMarkdown,
    L10nKey.settingsStorageExportCurrentMd,
  ),
  html(
    BistreUiIcon.document,
    L10nKey.chatInspectorExportHtml,
    L10nKey.paletteExportHtml,
    L10nKey.settingsStorageExportCurrentHtml,
  ),
  json(
    BistreUiIcon.code,
    L10nKey.chatInspectorExportJson,
    L10nKey.paletteExportJson,
    L10nKey.settingsStorageExportCurrentJson,
  );

  const ChatExportFormat(
    this.icon,
    this.inspectorKey,
    this.paletteKey,
    this.settingsKey,
  );

  final BistreUiIcon icon;
  final L10nKey inspectorKey, paletteKey, settingsKey;

  String get ext => exportFileExtension(name);
  L10nKey get filterKey => exportFileFilterKey(name);

  void run(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool palette = false,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => unawaited(
    ctrl.exportActiveThreadToFileOrClipboard(
      name,
      saveTitle: l10n.t(palette ? paletteKey : inspectorKey),
      filterLabel: l10n.t(filterKey),
      branchScope: branchScope,
      includeThinking: includeThinking,
      includeTools: includeTools,
    ),
  );
}

/// Formats a localized label with an optional keyboard shortcut hint.
String formatHeaderTooltip(
  BistreLocalizationController l10n,
  String label,
  String shortcut,
) => shortcut.trim().isEmpty
    ? label
    : l10n.t(L10nKey.shellTooltipWithShortcut, {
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
  final bool isWide, canDockInspector, sidebarOpen, stacked;
  final VoidCallback onToggleSearch;

  Widget _btn(
    BistreLocalizationController l10n,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback onPressed, [
    bool? active,
    String? sc,
  ]) {
    final label = l10n.t(key);
    return BistreIconButton(
      icon: icon,
      active: active ?? false,
      toggled: active,
      semanticsLabel: label,
      tooltip: sc == null
          ? null
          : formatHeaderTooltip(l10n, label, controller.shortcutFor(sc)),
      onPressed: onPressed,
    );
  }

  static final Widget _menuDivider = BistreSpacing.symV(4)
      .pad(const FolioDivider());

  List<Widget> _buildExportMenuRows(
    BuildContext hostContext,
    BistreLocalizationController l10n,
    FolioController ctrl,
    void Function({bool immediate}) close,
  ) => [
    _menuDivider,
    ContextMenuRow(
      icon: BistreUiIcon.exportIcon,
      label: l10n.t(L10nKey.chatInspectorExportSection),
      onSelected: () {
        close();
        unawaited(
          pushBistreModal(
            hostContext,
            (onClose) => ThreadExportSheet(controller: ctrl, onClose: onClose),
          ),
        );
      },
    ),
  ];

  ContextMenuRow _row(
    BistreLocalizationController l10n,
    bool showKeys,
    void Function({bool immediate}) close,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback? fn, {
    String? sc,
    bool active = false,
    bool auto = false,
  }) => ContextMenuRow(
    icon: icon,
    label: l10n.t(key),
    shortcut: showKeys && sc != null ? controller.shortcutFor(sc) : '',
    active: active,
    autofocus: auto,
    onSelected: fn == null
        ? null
        : () {
            close();
            fn();
          },
  );

  List<
    ({
      BistreUiIcon icon,
      L10nKey key,
      VoidCallback onPressed,
      bool active,
      String? sc,
    })
  >
  _headerTools() => [
    (
      icon: BistreUiIcon.search,
      key: L10nKey.shellHeaderSearchMessages,
      onPressed: onToggleSearch,
      active: controller.searchPanelOpen,
      sc: 'search',
    ),
    (
      icon: BistreUiIcon.sliders,
      key: L10nKey.chatInspectorTitle,
      onPressed: controller.toggleInspector,
      active: controller.inspectorOpen,
      sc: null,
    ),
    if (canDockInspector)
      (
        icon: BistreUiIcon.bookOpen,
        key: L10nKey.paletteSplitView,
        onPressed: controller.toggleSplitView,
        active: controller.splitViewOpen,
        sc: null,
      ),
    (
      icon: BistreUiIcon.server,
      key: L10nKey.studioTitle,
      onPressed: controller.toggleStudioPane,
      active: controller.studioPaneOpen,
      sc: null,
    ),
  ];

  List<Widget> _buildNarrowMenuRows(
    BistreLocalizationController l10n,
    bool showKeys,
    void Function({bool immediate}) close,
  ) {
    final tools = _headerTools();
    return [
      for (var i = 0; i < tools.length; i++)
        _row(
          l10n,
          showKeys,
          close,
          tools[i].icon,
          tools[i].key,
          tools[i].onPressed,
          sc: tools[i].sc,
          active: tools[i].active,
          auto: i == 0,
        ),
      _menuDivider,
    ];
  }

  Widget _buildMenuList(
    BuildContext hostContext,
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
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!isWide) ..._buildNarrowMenuRows(l10n, showKeys, close),
          _row(
            l10n,
            showKeys,
            close,
            BistreUiIcon.keyboard,
            L10nKey.shortcutPalette,
            ctrl.toggleCommandPalette,
            sc: 'palette',
            auto: isWide,
          ),
          if (thread != null && (thread.isPinned || hasMsg)) ...[
            _menuDivider,
            _row(
              l10n,
              showKeys,
              close,
              thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
              thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
              () => unawaited(ctrl.togglePinThread(thread.id)),
              active: thread.isPinned,
            ),
          ],
          if (thread != null && hasMsg) ...[
            _row(
              l10n,
              showKeys,
              close,
              BistreUiIcon.refresh,
              L10nKey.threadRegenerateTitle,
              canRegen
                  ? () => unawaited(ctrl.regenerateThreadTitle(thread.id))
                  : null,
            ),
            ..._buildExportMenuRows(hostContext, l10n, ctrl, close),
          ],
        ],
      ),
    );
  }

  Widget _buildOverflowTrigger(
    BuildContext hostContext,
    BistreLocalizationController l10n,
  ) {
    final label = l10n.t(L10nKey.shellHeaderChatActions);
    return BistreOverflowMenuButton(
      key: const ValueKey<String>('chat_header_overflow'),
      semanticsLabel: label,
      tooltip: label,
      dimension: 34,
      preferredWidth: 268,
      reduceMotionOverride: controller.reduceMotionOverride,
      menuBuilder: (_, close) => ListenableBuilder(
        listenable: controller,
        builder: (c, _) => _buildMenuList(hostContext, c, close),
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
          null,
          'new_chat',
        ),
      if (isWide)
        for (final t in _headerTools())
          _btn(l10n, t.icon, t.key, t.onPressed, t.active, t.sc),
      _buildOverflowTrigger(context, l10n),
      if (isWide && !sidebarOpen)
        _btn(
          l10n,
          BistreUiIcon.settings,
          L10nKey.sidebarSettings,
          ctrl.openSettings,
          null,
          'settings',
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
