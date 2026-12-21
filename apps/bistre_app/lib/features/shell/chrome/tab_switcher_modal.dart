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
    return <EngineThread>[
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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final tabs = ctrl.openTabs;
    final filtered = _filterTabs(tabs, ctrl);
    final activeId = ctrl.activeThread?.id;
    final activeStreamingCount = tabs
        .where((t) => ctrl.isThreadStreaming(t.id))
        .length;
    final media = MediaQuery.sizeOf(context);
    final scale = textScaleOf(context);
    final compact = !widget.isWide;
    final sheetRadius = compact
        ? const BorderRadiusDirectional.only(
            topStart: Radius.circular(18),
            topEnd: Radius.circular(18),
          )
        : BorderRadiusDirectional.circular(12);

    final modalMaxW = compact
        ? media.width
        : (media.width * 0.92).clamp(280.0, 860.0);
    final modalMaxH = media.height * (compact ? 0.84 : 0.80);
    final columns = (modalMaxW / scale) < 420 ? 1 : 2;
    final rows = <List<EngineThread>>[];
    for (var i = 0; i < filtered.length; i += columns) {
      rows.add(
        filtered.sublist(
          i,
          i + columns > filtered.length ? filtered.length : i + columns,
        ),
      );
    }

    final headingParts = <String>[
      l10n.t(L10nKey.shellTabsOpenHeading, <String, Object?>{
        'count': tabs.length,
      }),
      if (activeStreamingCount > 0)
        l10n.t(L10nKey.shellTabsActiveCount, <String, Object?>{
          'count': activeStreamingCount,
        }),
    ];
    final newTabButton = EngravedButton(
      label: l10n.t(L10nKey.shellTabsNewTab),
      primary: true,
      compact: true,
      leading: BistreIcon(
        BistreUiIcon.plus,
        size: 13,
        color: theme.onAccentWax,
      ),
      onPressed: () {
        widget.onClose();
        unawaited(ctrl.createNewFolio());
      },
    );
    final closeEmptyButton = ctrl.emptyOpenTabs.isEmpty
        ? null
        : EngravedButton(
            label: l10n.t(L10nKey.shellTabsCloseEmpty, <String, Object?>{
              'count': ctrl.emptyOpenTabs.length,
            }),
            compact: true,
            onPressed: ctrl.closeEmptyTabs,
          );
    final inlineActions = !compact && scale < 1.3;

    return FolioModalBackdrop(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      alignment: compact
          ? AlignmentDirectional.bottomCenter
          : AlignmentDirectional.center,
      child: GestureDetector(
        // Block taps on the sheet from dismissing the backdrop underneath.
        onTap: () {},
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: modalMaxW,
            maxHeight: modalMaxH,
          ),
          child: FolioSurface(
            tone: FolioTone.elevated,
            customBorderRadius: sheetRadius,
            padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
            boxShadow: theme.floatingShadow,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Keep the close button pinned to the top-end corner at every width.
                Row(
                  children: [
                    BistreIcon(
                      BistreUiIcon.chat,
                      size: 17,
                      color: theme.accentBrass,
                    ),
                    const SizedBox(width: BistreSpacing.s8),
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: InkText(
                          l10n.joinMeta(headingParts),
                          role: InkTextRole.titleMedium,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (inlineActions) ...[
                      const SizedBox(width: BistreSpacing.s8),
                      if (closeEmptyButton != null) ...[
                        closeEmptyButton,
                        const SizedBox(width: BistreSpacing.s4),
                      ],
                      newTabButton,
                      const SizedBox(width: BistreSpacing.s4),
                    ],
                    BistreIconButton(
                      icon: BistreUiIcon.close,
                      size: 15,
                      semanticsLabel: l10n.t(L10nKey.shellTabsCloseOverview),
                      onPressed: widget.onClose,
                    ),
                  ],
                ),
                if (!inlineActions) ...[
                  const SizedBox(height: BistreSpacing.s8),
                  Wrap(
                    spacing: BistreSpacing.s8,
                    runSpacing: BistreSpacing.s8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [newTabButton, ?closeEmptyButton],
                  ),
                ],
                if (tabs.length > 3 || _filterCtrl.text.isNotEmpty) ...[
                  const SizedBox(height: BistreSpacing.s12),
                  QuillInput(
                    controller: _filterCtrl,
                    focusNode: _filterFocus,
                    placeholder: l10n.t(L10nKey.shellTabsFilterPlaceholder),
                    semanticsLabel: l10n.t(L10nKey.shellTabsFilterPlaceholder),
                    maxLines: 1,
                    compact: true,
                    submitOnEnter: false,
                    onSubmitted: () {
                      if (filtered.isNotEmpty) {
                        final first = filtered.first;
                        widget.onClose();
                        unawaited(ctrl.selectThread(first.id));
                      }
                    },
                    onChanged: (_) => setState(() {}),
                  ),
                ],
                const SizedBox(height: BistreSpacing.s12),
                const FolioDivider(),
                const SizedBox(height: BistreSpacing.s12),
                if (filtered.isEmpty)
                  BistreLiveStatus.text(
                    l10n.t(L10nKey.shellTabsNoMatches),
                    role: InkTextRole.bodyCompact,
                    color: theme.inkMuted,
                    textAlign: TextAlign.center,
                    padding: const EdgeInsetsDirectional.symmetric(
                      vertical: BistreSpacing.s24,
                    ),
                    debounce: BistreLiveStatus.defaultDebounce,
                  )
                else
                  Flexible(
                    child: ScrollEdgeFade.singleChild(
                      fadeColor: theme.bgElevated,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (
                            var rowIndex = 0;
                            rowIndex < rows.length;
                            rowIndex++
                          ) ...[
                            if (rowIndex > 0)
                              const SizedBox(height: BistreSpacing.s8),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (
                                  var c = 0;
                                  c < rows[rowIndex].length;
                                  c++
                                ) ...[
                                  if (c > 0)
                                    const SizedBox(width: BistreSpacing.s8),
                                  Expanded(
                                    child: _TabCard(
                                      thread: rows[rowIndex][c],
                                      assistantName:
                                          ctrl.assistantNameFor(
                                            rows[rowIndex][c].assistantId,
                                          ) ??
                                          l10n.t(L10nKey.shellRoleAssistant),
                                      modelLabel: _modelLabelFor(
                                        rows[rowIndex][c],
                                        ctrl,
                                      ),
                                      selected:
                                          rows[rowIndex][c].id == activeId,
                                      streaming: ctrl.isThreadStreaming(
                                        rows[rowIndex][c].id,
                                      ),
                                      reduceMotionOverride:
                                          ctrl.reduceMotionOverride,
                                      onSelect: () {
                                        widget.onClose();
                                        unawaited(
                                          ctrl.selectThread(
                                            rows[rowIndex][c].id,
                                          ),
                                        );
                                      },
                                      onClose: () => unawaited(
                                        ctrl.closeTab(rows[rowIndex][c].id),
                                      ),
                                    ),
                                  ),
                                ],
                                if (columns == 2 &&
                                    rows[rowIndex].length == 1) ...[
                                  const SizedBox(width: BistreSpacing.s8),
                                  const Expanded(child: SizedBox.shrink()),
                                ],
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _modelLabelFor(EngineThread thread, FolioController ctrl) {
    final override = thread.modelIdOverride?.trim() ?? '';
    if (override.isNotEmpty) {
      return override.contains('/') ? override.split('/').last : override;
    }
    final activeModel = ctrl.activeModelId;
    if (activeModel.isEmpty) return '';
    return activeModel.contains('/')
        ? activeModel.split('/').last
        : activeModel;
  }
}

class _TabCard extends StatelessWidget {
  const _TabCard({
    required this.thread,
    required this.assistantName,
    required this.modelLabel,
    required this.selected,
    required this.streaming,
    required this.reduceMotionOverride,
    required this.onSelect,
    required this.onClose,
  });

  final EngineThread thread;
  final String assistantName;
  final String modelLabel;
  final bool selected;
  final bool streaming;
  final bool reduceMotionOverride;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreActionRow(
      selected: selected,
      builder: (_, hovered, hasFocusWithin) {
        final borderColor = hasFocusWithin || selected || hovered
            ? theme.accentBrass
            : theme.borderControl;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.bgSurface
                : (hovered ? theme.hoverTint : theme.bgCanvas),
            borderRadius: BistreRadius.surface,
            border: Border.all(
              color: borderColor,
              width: hasFocusWithin ? 2 : (selected ? 1.8 : 1),
            ),
          ),
          child: Stack(
            children: [
              BistreInteractive(
                selected: selected,
                showDefaultFocusRing: false,
                semanticsLabel: thread.title,
                onTap: onSelect,
                builder: (_, _, _) => Padding(
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 30),
                        child: InkText(
                          thread.title,
                          role: InkTextRole.labelStrong,
                          color: selected
                              ? theme.accentBrass
                              : theme.inkPrimary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: BistreSpacing.s4),
                      InkText(
                        assistantName,
                        role: InkTextRole.captionMeta,
                        color: theme.accentBrass,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (modelLabel.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        InkText(
                          modelLabel,
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                      if (streaming) ...[
                        const SizedBox(height: BistreSpacing.s8),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            StreamingPulseDot(
                              color: theme.accentBrass,
                              reduceMotionOverride: reduceMotionOverride,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: InkText(
                                l10n.t(L10nKey.shellTabsReplyingBackground),
                                role: InkTextRole.captionMeta,
                                color: theme.accentBrass,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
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
                child: BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 12,
                  dimension: 26,
                  semanticsLabel: l10n.t(L10nKey.shellCloseTabNamed, {
                    'title': thread.title,
                  }),
                  onPressed: onClose,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
