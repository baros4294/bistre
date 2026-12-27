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
      'find_in_chat',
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
    final canRegen =
        !ctrl.isStreaming &&
        !ctrl.sessionOpsController.isGeneratingTitle(thread.id);
    final compact = isCompactViewport(hostContext);
    return [
      if (compact && (thread.isPinned || hasMsg)) ...[
        _menuDivider,
        _menuRow(
          ctx,
          thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          thread.isPinned ? L10nKey.threadUnpin : L10nKey.threadPin,
          () => unawaited(ctrl.threadController.togglePinThread(thread.id)),
          active: thread.isPinned,
        ),
      ],
      if (compact && hasMsg)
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
      if (hasMsg) ...[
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
    final deferredOta = deferredOtaBannerAction(
      hostContext,
      ctx.$1,
      controller,
    );
    return SingleChildScrollView(
      child: bistreColumn([
        if (deferredOta != null) ...[
          ContextMenuRow(
            key: const ValueKey<String>('chat_header_ota_action'),
            icon: deferredOta.icon,
            label: deferredOta.label,
            active: true,
            autofocus: true,
            onSelected: deferredOta.onPressed == null
                ? null
                : () {
                    close();
                    deferredOta.onPressed!();
                  },
          ),
          _menuDivider,
        ],
        if (!isWide) ...[
          for (final (i, t) in _headerTools().indexed)
            _menuRow(
              ctx,
              t.$1,
              t.$2,
              t.$3,
              sc: t.$5,
              active: t.$4,
              auto: deferredOta == null && i == 0,
            ),
          _menuRow(
            ctx,
            BistreUiIcon.server,
            L10nKey.studioTitle,
            controller.toggleWorkbench,
            active: controller.workbenchOpen,
          ),
          _menuDivider,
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
  }

  void _openMobileActionSheet(BuildContext hostContext) {
    final ctrl = controller;
    unawaited(
      pushBistreModal(
        hostContext,
        (onClose) => BistreBottomSheet(
          key: const ValueKey<String>('chat_header_action_sheet'),
          debugLabel: 'chat_header_action_sheet',
          onDismiss: onClose,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 12, 12),
          child: ListenableBuilder(
            listenable: ctrl,
            builder: (c, _) => _buildMenuList(
              hostContext,
              c,
              ({bool immediate = false}) => onClose(),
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
    final overflowButton = isWide
        ? BistreOverflowMenuButton(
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
          )
        : BistreIconButton(
            key: const ValueKey<String>('chat_header_overflow'),
            semanticsLabel: overflowLabel,
            tooltip: overflowLabel,
            dimension: 34,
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
          null,
          'new_chat',
        ),
      if (isWide) ...[
        for (final t in _headerTools())
          _btn(l10n, t.$1, t.$2, t.$3, t.$4, t.$5),
        _buildStudioButton(l10n),
      ],
      if (deferredOta != null)
        Stack(
          clipBehavior: Clip.none,
          children: [
            overflowButton,
            PositionedDirectional(
              top: (6.0 * scale).roundToDouble(),
              end: (6.0 * scale).roundToDouble(),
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
          null,
          'settings',
        ),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: tightPhone ? 0 : 2,
      children: items,
    );
  }

  Widget _buildStudioButton(BistreLocalizationController l10n) {
    final lbl = l10n.t(L10nKey.studioTitle);
    return BistreIconButton(
      key: const ValueKey('chat_header_studio_btn'),
      icon: BistreUiIcon.server,
      active: controller.workbenchOpen,
      toggled: controller.workbenchOpen,
      semanticsLabel: lbl,
      tooltip: lbl,
      onPressed: controller.toggleWorkbench,
    );
  }
}
