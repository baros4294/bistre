import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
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
  final L10nKey inspectorKey;
  final L10nKey paletteKey;
  final L10nKey settingsKey;

  String get format => name;
  String get ext => exportFileExtension(name);
  L10nKey get filterKey => exportFileFilterKey(name);

  void run(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool palette = false,
  }) => unawaited(
    ctrl.exportActiveThreadToFileOrClipboard(
      format,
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
    : l10n.t(L10nKey.shellTooltipWithShortcut, <String, Object?>{
        'label': label,
        'shortcut': shortcut.trim(),
      });

/// Adaptive trailing action cluster for the chat header (wide buttons + overflow menu).
class ChatHeaderActions extends StatefulWidget {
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

  @override
  State<ChatHeaderActions> createState() => _ChatHeaderActionsState();
}

class _ChatHeaderActionsState extends State<ChatHeaderActions> {
  final FolioOverlayController _menuCtrl = FolioOverlayController();
  final LayerLink _menuLink = LayerLink();
  final GlobalKey _menuKey = GlobalKey();
  bool _menuOpen = false;

  void _setMenuOpen(bool open) {
    if (_menuOpen != open && mounted) setState(() => _menuOpen = open);
    open ? _menuCtrl.show() : _menuCtrl.hide();
  }

  void _runMenuAction(VoidCallback action) {
    _setMenuOpen(false);
    action();
  }

  Widget _btn(
    BistreLocalizationController l10n,
    FolioController ctrl,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback onPressed, {
    bool active = false,
    String? shortcutId,
  }) {
    final label = l10n.t(key);
    return BistreIconButton(
      icon: icon,
      active: active,
      semanticsLabel: label,
      tooltip: shortcutId == null
          ? null
          : formatHeaderTooltip(l10n, label, ctrl.shortcutFor(shortcutId)),
      onPressed: onPressed,
    );
  }

  List<Widget> _buildExportMenuRows(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => <Widget>[
    const Padding(
      padding: EdgeInsetsDirectional.symmetric(vertical: 4),
      child: FolioDivider(),
    ),
    Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(10, 2, 10, 4),
      child: InkText(
        l10n.t(L10nKey.chatInspectorExportSection),
        role: InkTextRole.captionMeta,
      ),
    ),
    for (final fmt in ChatExportFormat.values)
      ContextMenuRow(
        icon: fmt.icon,
        label: l10n.t(fmt.inspectorKey),
        onSelected: () => _runMenuAction(() => fmt.run(l10n, ctrl)),
      ),
  ];

  Widget _buildMenuList(BuildContext context, FolioController ctrl) {
    final l10n = BistreLocalizations.of(context);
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
      onSelected: action == null ? null : () => _runMenuAction(action),
    );
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row(
            BistreUiIcon.search,
            L10nKey.shellHeaderSearchMessages,
            widget.onToggleSearch,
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
          if (thread != null && hasMsg) ...[
            row(
              BistreUiIcon.refresh,
              L10nKey.threadRegenerateTitle,
              canRegen
                  ? () => unawaited(ctrl.regenerateThreadTitle(thread.id))
                  : null,
            ),
            ..._buildExportMenuRows(l10n, ctrl),
          ],
        ],
      ),
    );
  }

  Widget _buildOverflowTrigger(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final theme = BistreTheme.of(context);
    final scale = iconScaleOf(context);
    final label = l10n.t(L10nKey.shellHeaderChatActions);
    final tooltip = formatHeaderTooltip(
      l10n,
      label,
      ctrl.shortcutFor('palette'),
    );
    return FolioOverlay(
      controller: _menuCtrl,
      overlayBuilder: (ctx) => BistreAnchoredPopover(
        anchorContext: _menuKey.currentContext ?? ctx,
        link: _menuLink,
        onDismiss: () => _setMenuOpen(false),
        preferredWidth: textScaledWidth(ctx, 268),
        alignStart: false,
        preferBelow: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        padding: const EdgeInsetsDirectional.all(6),
        child: ListenableBuilder(
          listenable: ctrl,
          builder: (c, _) => _buildMenuList(c, ctrl),
        ),
      ),
      child: CompositedTransformTarget(
        key: _menuKey,
        link: _menuLink,
        child: TapTargetExpander(
          minSize: minTapTarget,
          child: SizedBox.square(
            dimension: 34 * scale,
            child: HoverHint(
              message: tooltip,
              child: PressFeedback(
                child: BistreInteractive(
                  semanticsLabel: label,
                  excludeSemantics: true,
                  onTap: () => _setMenuOpen(!_menuCtrl.isShowing),
                  builder: (_, hovered, focused) {
                    final fg = _menuOpen
                        ? theme.accentBrass
                        : (hovered ? theme.inkPrimary : theme.inkSecondary);
                    final dot = DecoratedBox(
                      decoration: BoxDecoration(
                        color: fg,
                        shape: BoxShape.circle,
                      ),
                      child: SizedBox.square(dimension: 2.4 * scale),
                    );
                    return EaseDecoration(
                      decoration: BoxDecoration(
                        color: _menuOpen || hovered ? theme.hoverTint : null,
                        borderRadius: BistreRadius.control,
                        border: focused
                            ? Border.all(color: theme.accentBrass, width: 1.6)
                            : null,
                      ),
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 2.6 * scale,
                          children: [dot, dot, dot],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final tabs = ctrl.openTabs.length;
    final bg = ctrl.backgroundStreamingCount;
    final items = <Widget>[
      if (!widget.isWide && (tabs > 1 || bg > 0)) ...[
        CompactTabBadge(
          count: tabs,
          backgroundStreaming: bg > 0,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          semanticsLabel: l10n.t(L10nKey.shellTabsCount, {'count': tabs}),
          onPressed: ctrl.openTabSwitcher,
        ),
        const SizedBox(width: 4),
      ],
      if (!widget.isWide || !widget.sidebarOpen)
        _btn(
          l10n,
          ctrl,
          BistreUiIcon.newChat,
          L10nKey.sidebarNewFolio,
          () => unawaited(ctrl.createNewFolio()),
          shortcutId: 'new_chat',
        ),
      if (widget.isWide) ...[
        _btn(
          l10n,
          ctrl,
          BistreUiIcon.search,
          L10nKey.shellHeaderSearchMessages,
          widget.onToggleSearch,
          active: ctrl.searchPanelOpen,
          shortcutId: 'search',
        ),
        _btn(
          l10n,
          ctrl,
          BistreUiIcon.sliders,
          L10nKey.chatInspectorTitle,
          ctrl.toggleInspector,
          active: ctrl.inspectorOpen,
        ),
        if (widget.canDockInspector)
          _btn(
            l10n,
            ctrl,
            BistreUiIcon.bookOpen,
            L10nKey.paletteSplitView,
            ctrl.toggleSplitView,
            active: ctrl.splitViewOpen,
          ),
        _btn(
          l10n,
          ctrl,
          BistreUiIcon.server,
          L10nKey.studioTitle,
          ctrl.toggleStudioPane,
          active: ctrl.studioPaneOpen,
        ),
      ],
      _buildOverflowTrigger(context, l10n, ctrl),
      if (widget.isWide && !widget.sidebarOpen)
        _btn(
          l10n,
          ctrl,
          BistreUiIcon.settings,
          L10nKey.sidebarSettings,
          ctrl.openSettings,
          shortcutId: 'settings',
        ),
    ];
    return widget.stacked
        ? Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: BistreSpacing.s4,
            children: items,
          )
        : Row(mainAxisSize: MainAxisSize.min, children: items);
  }
}
