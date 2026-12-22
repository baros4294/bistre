import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../subagents/subagent_overlay_coordinator.dart';
import '../controller/folio_controller.dart';
import '../screen/folio_shell_parts.dart';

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
  }) => unawaited(
    ctrl.exportActiveThreadToFileOrClipboard(
      name,
      saveTitle: l10n.t(palette ? paletteKey : inspectorKey),
      filterLabel: l10n.t(filterKey),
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
    BistreLocalizationController l10n,
    FolioController ctrl,
    void Function({bool immediate}) close,
  ) => [
    _menuDivider,
    BistreSpacing.steb(
      10,
      2,
      10,
      4,
    ).pad(InkText.caption(l10n.t(L10nKey.chatInspectorExportSection))),
    for (final fmt in ChatExportFormat.values)
      ContextMenuRow(
        icon: fmt.icon,
        label: l10n.t(fmt.inspectorKey),
        onSelected: () {
          close();
          fmt.run(l10n, ctrl);
        },
      ),
  ];

  ContextMenuRow _menuRow(
    BistreLocalizationController l10n,
    void Function({bool immediate}) close,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback? action, {
    String shortcut = '',
    Widget? trailing,
    bool active = false,
    bool autofocus = false,
  }) => ContextMenuRow(
    icon: icon,
    label: l10n.t(key),
    shortcut: shortcut,
    trailing: trailing,
    active: active,
    autofocus: autofocus,
    onSelected: action == null
        ? null
        : () {
            close();
            action();
          },
  );

  List<Widget> _buildThreadMenuRows(
    BistreLocalizationController l10n,
    void Function({bool immediate}) close,
  ) {
    final ctrl = controller;
    final thread = ctrl.activeThread;
    final hasMsg = ctrl.visibleBranchNodes.isNotEmpty;
    if (thread == null || (!thread.isPinned && !hasMsg)) return const [];
    final canRegen = !ctrl.isStreaming && !ctrl.isGeneratingTitle(thread.id);
    return <Widget>[
      _menuDivider,
      _menuRow(
        l10n,
        close,
        thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
        () => unawaited(ctrl.togglePinThread(thread.id)),
        active: thread.isPinned,
      ),
      if (hasMsg) ...[
        _menuRow(
          l10n,
          close,
          BistreUiIcon.refresh,
          L10nKey.threadRegenerateTitle,
          canRegen
              ? () => unawaited(ctrl.regenerateThreadTitle(thread.id))
              : null,
        ),
        ..._buildExportMenuRows(l10n, ctrl, close),
      ],
    ];
  }

  Widget _buildMenuList(
    BuildContext context,
    void Function({bool immediate}) close,
  ) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final showKeys =
        !isPhoneWidth(context) && textScaleOf(context) < kHeaderStackTextScale;
    final badge = subagentStudioBadgeSummary(ctrl);
    String sc(String id) => showKeys ? ctrl.shortcutFor(id) : '';
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _menuRow(
            l10n,
            close,
            BistreUiIcon.search,
            L10nKey.shellHeaderSearchMessages,
            onToggleSearch,
            shortcut: sc('search'),
            active: ctrl.searchPanelOpen,
            autofocus: true,
          ),
          _menuRow(
            l10n,
            close,
            BistreUiIcon.sliders,
            L10nKey.chatInspectorTitle,
            ctrl.toggleInspector,
            active: ctrl.inspectorOpen,
          ),
          if (!isWide)
            _menuRow(
              l10n,
              close,
              BistreUiIcon.server,
              L10nKey.studioTitle,
              ctrl.toggleStudioPane,
              active: ctrl.studioPaneOpen,
              trailing: badge.count > 0
                  ? _studioBadgePill(
                      BistreTheme.of(context),
                      badge.count,
                      badge.attention,
                    )
                  : null,
            ),
          _menuRow(
            l10n,
            close,
            BistreUiIcon.keyboard,
            L10nKey.shortcutPalette,
            ctrl.toggleCommandPalette,
            shortcut: sc('palette'),
          ),
          ..._buildThreadMenuRows(l10n, close),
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
          null,
          'new_chat',
        ),
      if (isWide) ...[
        _btn(
          l10n,
          BistreUiIcon.search,
          L10nKey.shellHeaderSearchMessages,
          onToggleSearch,
          ctrl.searchPanelOpen,
          'search',
        ),
        _btn(
          l10n,
          BistreUiIcon.sliders,
          L10nKey.chatInspectorTitle,
          ctrl.toggleInspector,
          ctrl.inspectorOpen,
        ),
        if (canDockInspector)
          _btn(
            l10n,
            BistreUiIcon.bookOpen,
            L10nKey.paletteSplitView,
            ctrl.toggleSplitView,
            ctrl.splitViewOpen,
          ),
        _buildStudioButton(context, l10n),
      ],
      _buildOverflowTrigger(l10n),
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

  Widget _studioBadgePill(BistreThemeData theme, int count, bool attention) =>
      bistrePanel(
        attention ? theme.statusWarn : theme.accentBrass,
        radius: BistreRadius.chip,
        child: BistreSpacing.xy(5, 1).pad(
          InkText.caption(
            count.toString(),
            color: theme.onAccentWax,
            singleLine: true,
          ),
        ),
      );

  Widget _buildStudioButton(
    BuildContext context,
    BistreLocalizationController l10n,
  ) {
    final badge = subagentStudioBadgeSummary(controller);
    final base = l10n.t(L10nKey.studioTitle);
    final label = badge.count > 0
        ? l10n.t(L10nKey.subagentStudioBadgeLabel, {
            'label': base,
            'count': badge.count,
          })
        : base;
    final button = BistreIconButton(
      key: const ValueKey<String>('chat_header_studio_btn'),
      icon: BistreUiIcon.server,
      active: controller.studioPaneOpen,
      toggled: controller.studioPaneOpen,
      semanticsLabel: label,
      tooltip: label,
      onPressed: controller.toggleStudioPane,
    );
    if (badge.count == 0) return button;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        button,
        PositionedDirectional(
          top: 1,
          end: 1,
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: _studioBadgePill(
                BistreTheme.of(context),
                badge.count,
                badge.attention,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
