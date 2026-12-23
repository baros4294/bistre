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
import '../../subagents/subagent_overlay_coordinator.dart';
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

typedef _MenuRowCtx = (
  BistreLocalizationController,
  bool,
  void Function({bool immediate}),
);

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
      active: active,
      semanticsLabel: label,
      tooltip: sc == null
          ? null
          : formatHeaderTooltip(l10n, label, controller.shortcutFor(sc)),
      onPressed: onPressed,
    );
  }

  static final Widget _menuDivider = BistreSpacing.symV(4)
      .pad(const FolioDivider());

  List<(BistreUiIcon, L10nKey, VoidCallback, bool, String?)> _headerTools() => [
    (
      BistreUiIcon.search,
      L10nKey.shellHeaderSearchMessages,
      onToggleSearch,
      controller.searchPanelOpen,
      'search',
    ),
    (
      BistreUiIcon.sliders,
      L10nKey.chatInspectorTitle,
      controller.toggleInspector,
      controller.inspectorOpen,
      null,
    ),
    if (canDockInspector)
      (
        BistreUiIcon.bookOpen,
        L10nKey.paletteSplitView,
        controller.toggleSplitView,
        controller.splitViewOpen,
        null,
      ),
  ];

  ContextMenuRow _menuRow(
    _MenuRowCtx ctx,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback? fn, {
    String? sc,
    Widget? trailing,
    bool active = false,
    bool auto = false,
  }) => ContextMenuRow(
    icon: icon,
    label: ctx.$1.t(key),
    shortcut: ctx.$2 && sc != null ? controller.shortcutFor(sc) : '',
    trailing: trailing,
    active: active,
    autofocus: auto,
    onSelected: fn == null
        ? null
        : () {
            ctx.$3();
            fn();
          },
  );

  List<Widget> _threadMenuRows(BuildContext hostContext, _MenuRowCtx ctx) {
    final ctrl = controller, thread = ctrl.activeThread;
    if (thread == null) return const [];
    final hasMsg = ctrl.visibleBranchNodes.isNotEmpty;
    final canRegen = !ctrl.isStreaming && !ctrl.isGeneratingTitle(thread.id);
    return [
      if (thread.isPinned || hasMsg) ...[
        _menuDivider,
        _menuRow(
          ctx,
          thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
          () => unawaited(ctrl.togglePinThread(thread.id)),
          active: thread.isPinned,
        ),
      ],
      if (hasMsg) ...[
        _menuRow(
          ctx,
          BistreUiIcon.refresh,
          L10nKey.threadRegenerateTitle,
          canRegen
              ? () => unawaited(ctrl.regenerateThreadTitle(thread.id))
              : null,
        ),
        _menuDivider,
        _menuRow(
          ctx,
          BistreUiIcon.exportIcon,
          L10nKey.chatInspectorExportSection,
          () => unawaited(
            pushBistreModal(
              hostContext,
              (c) => ThreadExportSheet(controller: ctrl, onClose: c),
            ),
          ),
        ),
      ],
    ];
  }

  Widget _buildMenuList(
    BuildContext hostContext,
    BuildContext context,
    void Function({bool immediate}) close,
  ) {
    final ctx = (
      BistreLocalizations.of(context),
      !isPhoneWidth(context) && textScaleOf(context) < kHeaderStackTextScale,
      close,
    );
    final badge = subagentStudioBadgeSummary(controller);
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!isWide) ...[
            for (final (i, t) in _headerTools().indexed)
              _menuRow(
                ctx,
                t.$1,
                t.$2,
                t.$3,
                sc: t.$5,
                active: t.$4,
                auto: i == 0,
              ),
            _menuRow(
              ctx,
              BistreUiIcon.server,
              L10nKey.studioTitle,
              controller.toggleStudioPane,
              active: controller.studioPaneOpen,
              trailing: badge.count > 0
                  ? _studioBadgePill(
                      BistreTheme.of(context),
                      badge.count,
                      badge.attention,
                    )
                  : null,
            ),
            _menuDivider,
          ],
          _menuRow(
            ctx,
            BistreUiIcon.keyboard,
            L10nKey.shortcutPalette,
            controller.toggleCommandPalette,
            sc: 'palette',
            auto: isWide,
          ),
          ..._threadMenuRows(hostContext, ctx),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context), ctrl = controller;
    final tabs = ctrl.openTabs.length, bg = ctrl.backgroundStreamingCount;
    final overflowLabel = l10n.t(L10nKey.shellHeaderChatActions);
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
        for (final t in _headerTools())
          _btn(l10n, t.$1, t.$2, t.$3, t.$4, t.$5),
        _buildStudioButton(context, l10n),
      ],
      BistreOverflowMenuButton(
        key: const ValueKey<String>('chat_header_overflow'),
        semanticsLabel: overflowLabel,
        tooltip: overflowLabel,
        dimension: 34,
        preferredWidth: 268,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        menuBuilder: (_, close) => ListenableBuilder(
          listenable: ctrl,
          builder: (c, _) => _buildMenuList(context, c, close),
        ),
      ),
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
          InkText.caption('$count', color: theme.onAccentWax, singleLine: true),
        ),
      );

  Widget _buildStudioButton(
    BuildContext context,
    BistreLocalizationController l10n,
  ) {
    final b = subagentStudioBadgeSummary(controller);
    final base = l10n.t(L10nKey.studioTitle);
    final lbl = b.count > 0
        ? l10n.t(L10nKey.subagentStudioBadgeLabel, {
            'label': base,
            'count': b.count,
          })
        : base;
    final btn = BistreIconButton(
      key: const ValueKey('chat_header_studio_btn'),
      icon: BistreUiIcon.server,
      active: controller.studioPaneOpen,
      toggled: controller.studioPaneOpen,
      semanticsLabel: lbl,
      tooltip: lbl,
      onPressed: controller.toggleStudioPane,
    );
    return b.count == 0
        ? btn
        : Stack(
            clipBehavior: Clip.none,
            children: [
              btn,
              PositionedDirectional(
                top: 1,
                end: 1,
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: _studioBadgePill(
                      BistreTheme.of(context),
                      b.count,
                      b.attention,
                    ),
                  ),
                ),
              ),
            ],
          );
  }
}
