import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Open-tab overview modal / bottom sheet:
/// - Compact screens (`!isWide`): bottom sheet (`topStart/topEnd = 18`, full width, up to 84% height).
/// - Wide screens (`isWide`): centered modal (`maxWidth: 860`, 92% width, up to 80% height).
/// - 1 column on very narrow effective widths (`< 420 px` including 200% text), 2 columns otherwise.
/// - Shows a filter input when more than 3 tabs are open.
/// - Focus-trapped (`FocusScope`), closes on Escape, outside tap, or Android back.
class TabSwitcherModal extends StatefulWidget {
  const TabSwitcherModal({
    super.key,
    required this.controller,
    required this.isWide,
    required this.onClose,
  });

  final FolioController controller;
  final bool isWide;
  final VoidCallback onClose;

  @override
  State<TabSwitcherModal> createState() => _TabSwitcherModalState();
}

class _TabSwitcherModalState extends State<TabSwitcherModal> {
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  List<EngineThread> _filterTabs(
    List<EngineThread> tabs,
    FolioController ctrl,
  ) {
    final q = _filterCtrl.text.trim().toLowerCase();
    if (q.isEmpty) return tabs;
    return [
      for (final t in tabs)
        if (t.title.toLowerCase().contains(q) ||
            (ctrl.assistantNameFor(t.assistantId)?.toLowerCase().contains(q) ??
                false) ||
            (t.modelIdOverride?.toLowerCase().contains(q) ?? false))
          t,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller,
        tabs = ctrl.openTabs,
        filtered = _filterTabs(tabs, ctrl),
        activeId = ctrl.activeThread?.id;
    final activeStreaming = tabs
        .where((t) => ctrl.isThreadStreaming(t.id))
        .length;
    void openTab(EngineThread t) {
      widget.onClose();
      unawaited(ctrl.selectThread(t.id));
    }

    final media = MediaQuery.sizeOf(context),
        scale = textScaleOf(context),
        compact = !widget.isWide,
        modalMaxW = compact
            ? media.width
            : (media.width * 0.92).clamp(280.0, 860.0),
        modalMaxH = media.height * (compact ? 0.84 : 0.80),
        columns = (modalMaxW / scale) < 420 ? 1 : 2,
        inlineActions = !compact && scale < 1.3;
    final sheetRadius = compact
        ? const BorderRadiusDirectional.only(
            topStart: Radius.circular(18),
            topEnd: Radius.circular(18),
          )
        : BorderRadiusDirectional.circular(12);
    final rows = [
      for (var i = 0; i < filtered.length; i += columns)
        filtered.sublist(i, (i + columns).clamp(0, filtered.length)),
    ];
    final newTabButton = EngravedButton(
      label: l10n.t(L10nKey.shellTabsNewTab),
      primary: true,
      compact: true,
      icon: BistreUiIcon.plus,
      onPressed: () {
        widget.onClose();
        unawaited(ctrl.createNewFolio());
      },
    );
    final closeEmptyButton = ctrl.emptyOpenTabs.isEmpty
        ? null
        : EngravedButton(
            label: l10n.t(L10nKey.shellTabsCloseEmpty, {
              'count': ctrl.emptyOpenTabs.length,
            }),
            compact: true,
            onPressed: ctrl.closeEmptyTabs,
          );

    return FolioModalBackdrop(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      alignment: compact
          ? AlignmentDirectional.bottomCenter
          : AlignmentDirectional.center,
      child: GestureDetector(
        // Block taps on the sheet from dismissing the backdrop underneath.
        excludeFromSemantics: true,
        onTap: () {},
        child: FolioSurface(
          tone: FolioTone.elevated,
          customBorderRadius: sheetRadius,
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          boxShadow: theme.floatingShadow,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s12,
            children: [
              // Keep the close button pinned to the top-end corner at every width.
              Row(
                children: [
                  const BistreIcon.accent(BistreUiIcon.chat, size: 17),
                  const SizedBox(width: BistreSpacing.s8),
                  InkText(
                    l10n.joinMeta([
                      l10n.t(L10nKey.shellTabsOpenHeading, {
                        'count': tabs.length,
                      }),
                      if (activeStreaming > 0)
                        l10n.t(L10nKey.shellTabsActiveCount, {
                          'count': activeStreaming,
                        }),
                    ]),
                    role: InkTextRole.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    isHeader: true,
                  ).exp,
                  if (inlineActions) ...[
                    const SizedBox(width: BistreSpacing.s8),
                    if (closeEmptyButton != null) ...[
                      closeEmptyButton,
                      const SizedBox(width: BistreSpacing.s4),
                    ],
                    newTabButton,
                    const SizedBox(width: BistreSpacing.s4),
                  ],
                  bistreCloseButton(
                    l10n.t(L10nKey.shellTabsCloseOverview),
                    widget.onClose,
                    size: 15,
                    dimension: 34,
                  ),
                ],
              ),
              if (!inlineActions)
                Wrap(
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [newTabButton, ?closeEmptyButton],
                ),
              if (tabs.length > 3 || _filterCtrl.text.isNotEmpty)
                QuillInput(
                  controller: _filterCtrl,
                  focusNode: _filterFocus,
                  placeholder: l10n.t(L10nKey.shellTabsFilterPlaceholder),
                  semanticsLabel: l10n.t(L10nKey.shellTabsFilterPlaceholder),
                  maxLines: 1,
                  compact: true,
                  submitOnEnter: false,
                  onSubmitted: () {
                    if (filtered.isNotEmpty) openTab(filtered.first);
                  },
                  onChanged: (_) => setState(() {}),
                ),
              const FolioDivider(),
              if (filtered.isEmpty)
                BistreLiveStatus.text(
                  l10n.t(L10nKey.shellTabsNoMatches),
                  role: InkTextRole.bodyCompact,
                  color: theme.inkMuted,
                  textAlign: TextAlign.center,
                  padding: BistreSpacing.xy(0, BistreSpacing.s24),
                  debounce: BistreLiveStatus.defaultDebounce,
                )
              else
                ScrollEdgeFade.singleChild(
                  fadeColor: theme.bgElevated,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: BistreSpacing.s8,
                    children: [
                      for (final row in rows)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: BistreSpacing.s8,
                          children: [
                            for (final tab in row)
                              _tabCard(
                                theme,
                                l10n,
                                thread: tab,
                                assistantName:
                                    ctrl.assistantNameFor(tab.assistantId) ??
                                    l10n.t(L10nKey.shellRoleAssistant),
                                modelLabel: _modelLabelFor(tab, ctrl),
                                selected: tab.id == activeId,
                                streaming: ctrl.isThreadStreaming(tab.id),
                                reduceMotionOverride: ctrl.reduceMotionOverride,
                                onSelect: () => openTab(tab),
                                onClose: () => unawaited(ctrl.closeTab(tab.id)),
                              ).exp,
                            if (columns == 2 && row.length == 1)
                              const SizedBox.shrink().exp,
                          ],
                        ),
                    ],
                  ),
                ).flexible,
            ],
          ),
        ).constrain(maxWidth: modalMaxW, maxHeight: modalMaxH),
      ),
    );
  }

  String _modelLabelFor(EngineThread thread, FolioController ctrl) {
    final override = thread.modelIdOverride?.trim() ?? '';
    final raw = override.isNotEmpty ? override : ctrl.activeModelId;
    return raw.isEmpty ? '' : raw.split('/').last;
  }
}

Widget _tabCard(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineThread thread,
  required String assistantName,
  required String modelLabel,
  required bool selected,
  required bool streaming,
  required bool reduceMotionOverride,
  required VoidCallback onSelect,
  required VoidCallback onClose,
}) => BistreActionRow(
  selected: selected,
  builder: (_, hovered, hasFocusWithin) => bistrePanel(
    selected ? theme.bgSurface : (hovered ? theme.hoverTint : theme.bgCanvas),
    radius: BistreRadius.surface,
    border: hasFocusWithin || selected || hovered
        ? theme.accentBrass
        : theme.borderControl,
    borderWidth: hasFocusWithin ? 2 : (selected ? 1.8 : 1),
    child: Stack(
      children: [
        BistreInteractive(
          selected: selected,
          showDefaultFocusRing: false,
          semanticsLabel: joinSemanticsLabel(
            thread.title,
            assistantName,
            modelLabel,
            streaming ? l10n.t(L10nKey.shellTabsReplyingBackground) : null,
          ),
          onTap: onSelect,
          builder: (_, _, _) =>
              const EdgeInsetsDirectional.all(BistreSpacing.s12).pad(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    BistreSpacing.only(e: 30).pad(
                      InkText.label(
                        thread.title,
                        color: selected ? theme.accentBrass : theme.inkPrimary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(height: BistreSpacing.s4),
                    InkText.caption(
                      assistantName,
                      color: theme.accentBrass,
                      singleLine: true,
                    ),
                    if (modelLabel.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      InkText.caption(
                        modelLabel,
                        color: theme.inkMuted,
                        singleLine: true,
                      ),
                    ],
                    if (streaming) ...[
                      const SizedBox(height: BistreSpacing.s8),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6,
                        children: [
                          StreamingPulseDot(
                            color: theme.accentBrass,
                            reduceMotionOverride: reduceMotionOverride,
                          ),
                          InkText.caption(
                            l10n.t(L10nKey.shellTabsReplyingBackground),
                            color: theme.accentBrass,
                            singleLine: true,
                          ).flexible,
                        ],
                      ),
                    ],
                  ],
                ),
              ),
        ),
        PositionedDirectional(
          top: 8,
          end: 8,
          child: bistreCloseButton(
            l10n.t(L10nKey.shellCloseTabNamed, {'title': thread.title}),
            onClose,
            size: 12,
            dimension: 26,
          ),
        ),
      ],
    ),
  ),
);
