import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/motion/scroll_edge_fade.dart';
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
import 'header_branch_switcher.dart';
import 'thread_export_sheet.dart';

/// Single source of truth for thread export formats, icons, and l10n keys.
enum ChatExportFormat {
  markdown(BistreUiIcon.exportIcon, L10nKey.chatInspectorExportMd),
  html(BistreUiIcon.document, L10nKey.chatInspectorExportHtml),
  json(BistreUiIcon.code, L10nKey.chatInspectorExportJson);

  const ChatExportFormat(this.icon, this.inspectorKey);

  final BistreUiIcon icon;
  final L10nKey inspectorKey;

  String get ext => exportFileExtension(name);
  L10nKey get filterKey => exportFileFilterKey(name);

  void run(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => unawaited(
    ctrl.threadTransferController.exportActiveThreadToFileOrClipboard(
      name,
      saveTitle: l10n.t(inspectorKey),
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
  bool,
);

/// Adaptive trailing action cluster for the chat header (wide buttons + overflow menu).
class ChatHeaderActions extends StatelessWidget {
  const ChatHeaderActions({
    super.key,
    required this.controller,
    required this.isWide,
    required this.sidebarOpen,
    required this.onToggleSearch,
  });

  final FolioController controller;
  final bool isWide, sidebarOpen;
  final VoidCallback onToggleSearch;

  Widget _btn(
    BistreLocalizationController l10n,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback onPressed, {
    double dimension = 34,
    bool? active,
    String? sc,
  }) {
    final label = l10n.t(key);
    return BistreIconButton(
      icon: icon,
      dimension: dimension,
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
    ledger: ctx.$4,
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
    final canRegen =
        !ctrl.isStreaming &&
        !ctrl.sessionOpsController.isGeneratingTitle(thread.id);
    final compact = isCompactViewport(hostContext);
    final divider = ctx.$4 ? const FolioDivider() : _menuDivider;
    return [
      if (compact && (thread.isPinned || hasMsg)) ...[
        divider,
        _menuRow(
          ctx,
          thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
          () => unawaited(ctrl.threadController.togglePinThread(thread.id)),
          active: thread.isPinned,
        ),
      ],
      if (compact && hasMsg) ...[
        if (ctx.$4) const FolioDivider(),
        _menuRow(
          ctx,
          BistreUiIcon.refresh,
          L10nKey.threadRegenerateTitle,
          canRegen
              ? () => unawaited(
                  ctrl.threadController.regenerateThreadTitle(thread.id),
                )
              : null,
        ),
      ],
      if (hasMsg) ...[
        divider,
        _menuRow(
          ctx,
          BistreUiIcon.exportIcon,
          L10nKey.chatInspectorExportSection,
          () => unawaited(
            pushBistreModal(
              hostContext,
              (c) => ThreadExportSheet(controller: ctrl, onClose: c),
              reduceMotionOverride: ctrl.reduceMotionOverride,
            ),
          ),
        ),
      ],
    ];
  }

  Widget _buildMenuList(
    BuildContext hostContext,
    BuildContext context,
    void Function({bool immediate}) close, {
    bool ledger = false,
  }) {
    final ctx = (
      BistreLocalizations.of(context),
      !isPhoneWidth(context) && textScaleOf(context) < kHeaderStackTextScale,
      close,
      ledger,
    );
    final deferredOta = deferredOtaBannerAction(
      hostContext,
      ctx.$1,
      controller,
    );
    final dag = controller.dagProjection;
    final latestFork = dag.latestActiveForkParentKey;
    final divider = ledger ? const FolioDivider() : _menuDivider;
    final list = SingleChildScrollView(
      child: bistreColumn([
        if (deferredOta != null) ...[
          ContextMenuRow(
            key: const ValueKey<String>('chat_header_ota_action'),
            icon: deferredOta.icon,
            label: deferredOta.label,
            active: true,
            autofocus: true,
            ledger: ledger,
            onSelected: deferredOta.onPressed == null
                ? null
                : () {
                    close();
                    deferredOta.onPressed!();
                  },
          ),
          divider,
        ],
        if (!isWide) ...[
          if (dag.hasMultipleBranches) ...[
            ContextMenuRow(
              key: const ValueKey<String>('chat_header_mobile_branches'),
              icon: BistreUiIcon.branchTree,
              label: ctx.$1.t(L10nKey.shellHeaderBranchSwitcher),
              trailing: InkText.caption(
                '${dag.activeBranchIndex + 1} / ${dag.totalBranches}',
                color: BistreTheme.of(context).inkMuted,
                tabularFigures: true,
                textDirection: TextDirection.ltr,
                singleLine: true,
              ),
              autofocus: deferredOta == null,
              ledger: ledger,
              onSelected: () {
                close(immediate: true);
                unawaited(
                  showMobileBranchSwitcherSheet(hostContext, controller),
                );
              },
            ),
            if (latestFork != null) ...[
              if (ledger) const FolioDivider(),
              _menuRow(
                ctx,
                BistreUiIcon.sliders,
                L10nKey.chatBranchCompare,
                () => controller.toggleBranchCompare(latestFork),
                active: controller.isComparingBranch(latestFork),
              ),
            ],
            divider,
          ],
          _menuRow(
            ctx,
            BistreUiIcon.search,
            L10nKey.shellHeaderSearchMessages,
            onToggleSearch,
            sc: 'find_in_chat',
            active: controller.searchPanelOpen,
            auto: deferredOta == null && !dag.hasMultipleBranches,
          ),
          if (ledger) const FolioDivider(),
          _menuRow(
            ctx,
            BistreUiIcon.server,
            L10nKey.studioTitle,
            controller.toggleWorkbench,
            active: controller.workbenchOpen,
          ),
          divider,
        ],
        _menuRow(
          ctx,
          BistreUiIcon.keyboard,
          L10nKey.shortcutPalette,
          controller.toggleCommandPalette,
          sc: 'palette',
          auto: deferredOta == null && isWide,
        ),
        ..._threadMenuRows(hostContext, ctx),
      ]),
    );
    return ledger
        ? ScrollEdgeFade(
            fadeColor: BistreTheme.of(context).bgElevated,
            child: list,
          )
        : list;
  }

  void _openMobileActionSheet(BuildContext hostContext) {
    final ctrl = controller;
    final l10n = BistreLocalizations.of(hostContext);
    unawaited(
      pushBistreModal(
        hostContext,
        (onClose) => BistreBottomSheet(
          key: const ValueKey<String>('chat_header_action_sheet'),
          debugLabel: 'chat_header_action_sheet',
          onDismiss: onClose,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          recessedHeader: true,
          showDivider: true,
          padding: EdgeInsetsDirectional.zero,
          header: BistrePanelHeader(
            title: l10n.t(L10nKey.shellHeaderChatActions),
            role: InkTextRole.titleMedium,
            singleLine: true,
            trailing: bistreCloseButton(
              l10n.t(L10nKey.shellDismiss),
              onClose,
              size: 13,
              dimension: 34,
            ),
            trailingGap: BistreSpacing.s8,
          ),
          child: ListenableBuilder(
            listenable: ctrl.stores.header,
            builder: (c, _) => _buildMenuList(
              hostContext,
              c,
              ({bool immediate = false}) => onClose(),
              ledger: true,
            ),
          ),
        ),
        reduceMotionOverride: ctrl.reduceMotionOverride,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context), ctrl = controller;
    final deferredOta = deferredOtaBannerAction(context, l10n, ctrl);
    final baseOverflowLabel = l10n.t(L10nKey.shellHeaderChatActions);
    final overflowLabel = deferredOta == null
        ? baseOverflowLabel
        : '$baseOverflowLabel, ${deferredOta.label}';
    final scale = iconScaleOf(context);
    final tightPhone =
        !isWide &&
        (ViewportLayoutScope.isTightPhoneOf(context) ||
            textScaleOf(context) >= 1.5);
    final btnDim = tightPhone ? 30.0 : 34.0;
    final overflowButton = isWide
        ? BistreOverflowMenuButton(
            key: const ValueKey<String>('chat_header_overflow'),
            semanticsLabel: overflowLabel,
            tooltip: overflowLabel,
            dimension: btnDim,
            preferredWidth: 268,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            menuBuilder: (_, close) => ListenableBuilder(
              listenable: ctrl.stores.header,
              builder: (c, _) => _buildMenuList(context, c, close),
            ),
          )
        : BistreIconButton(
            key: const ValueKey<String>('chat_header_overflow'),
            semanticsLabel: overflowLabel,
            tooltip: overflowLabel,
            dimension: btnDim,
            onPressed: () => _openMobileActionSheet(context),
            iconBuilder: (fg) =>
                BistreOverflowDotsGlyph(color: fg, scale: scale),
          );
    final items = <Widget>[
      if (!isWide || !sidebarOpen)
        _btn(
          l10n,
          BistreUiIcon.newChat,
          L10nKey.sidebarNewFolio,
          () => unawaited(ctrl.createNewFolio()),
          dimension: btnDim,
          sc: 'new_chat',
        ),
      if (isWide) ...[
        _btn(
          l10n,
          BistreUiIcon.search,
          L10nKey.shellHeaderSearchMessages,
          onToggleSearch,
          dimension: btnDim,
          active: controller.searchPanelOpen,
          sc: 'find_in_chat',
        ),
        _buildStudioButton(l10n),
      ],
      if (deferredOta != null)
        Stack(
          clipBehavior: Clip.none,
          children: [
            overflowButton,
            PositionedDirectional(
              top: 6.0,
              end: 6.0,
              child: IgnorePointer(
                key: const ValueKey<String>('chat_header_ota_dot'),
                child: SizedBox.square(
                  dimension: 8,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.accentBrass,
                      shape: BoxShape.circle,
                      border: Border.all(color: theme.bgCanvas, width: 1.5),
                    ),
                  ),
                ),
              ),
            ),
          ],
        )
      else
        overflowButton,
      if (isWide && !sidebarOpen)
        _btn(
          l10n,
          BistreUiIcon.settings,
          L10nKey.sidebarSettings,
          ctrl.openSettings,
          dimension: btnDim,
          sc: 'settings',
        ),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: tightPhone ? 0 : (isWide ? 4 : 2),
      children: items,
    );
  }

  Widget _buildStudioButton(BistreLocalizationController l10n) {
    final lbl = l10n.t(L10nKey.studioTitle);
    return BistreIconButton(
      key: const ValueKey('chat_header_studio_btn'),
      icon: BistreUiIcon.server,
      dimension: 34,
      active: controller.workbenchOpen,
      toggled: controller.workbenchOpen,
      semanticsLabel: lbl,
      tooltip: lbl,
      onPressed: controller.toggleWorkbench,
    );
  }
}
