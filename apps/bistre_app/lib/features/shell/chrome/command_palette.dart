import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'command_palette_entries.dart';
import 'palette_modal_frame.dart';
import 'shortcuts_overlay_parts.dart';

/// Retains [CommandPalette] through its GPU-composited VSYNC exit animation.
class CommandPaletteHost extends StatelessWidget {
  const CommandPaletteHost({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.onTriggerExport,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat, onTriggerSearch, onToggleSidebar;
  final VoidCallback? onTriggerExport;

  @override
  Widget build(BuildContext context) => PaletteOverlayHost(
    listenable: controller.stores.panes,
    isOpen: () => controller.commandPaletteOpen,
    reduceMotionOverride: () => controller.reduceMotionOverride,
    builder: (visible, onExitComplete) => CommandPalette(
      controller: controller,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
      onTriggerExport: onTriggerExport,
      visible: visible,
      onExitComplete: onExitComplete,
    ),
  );
}

/// Keyboard-driven command menu across actions, chats, assistants, and models.
class CommandPalette extends StatefulWidget {
  const CommandPalette({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.onTriggerExport,
    this.visible = true,
    this.onExitComplete,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat, onTriggerSearch, onToggleSidebar;
  final VoidCallback? onTriggerExport;
  final bool visible;
  final VoidCallback? onExitComplete;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette>
    with PaletteModalStateMixin<CommandPalette> {
  static const double _kListTopPad = 4;
  static const double _kListBottomPad = 8;

  final _PaletteRowMetrics _rowMetrics = _PaletteRowMetrics();
  String _query = '';

  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  void _clearQuery() {
    queryController.clear();
    setState(() {
      _query = '';
      selectedIndex = 0;
    });
    queryFocus.requestFocus();
  }

  void _runEntry(CommandPaletteEntry entry) {
    widget.controller.closeCommandPalette();
    entry.onRun();
  }

  Widget? _buildTrailing(
    BistreThemeData theme,
    CommandPaletteEntry entry, {
    required bool isSelected,
    required bool showKeycaps,
    required bool stackTrailing,
  }) {
    if (entry.shortcut.isEmpty) return null;
    if (entry.isKeyCombo && !showKeycaps) return null;
    if (entry.isKeyCombo) {
      return buildPaletteKeycaps(
        theme,
        entry.shortcut,
        highlighted: isSelected,
        query: _query,
      );
    }
    final caption = InkText.caption(
      entry.shortcut,
      singleLine: !stackTrailing,
      textAlign: TextAlign.end,
    );
    return stackTrailing
        ? caption
        : caption.align(AlignmentDirectional.centerEnd).flexible;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final entries = buildCommandPaletteEntries(
      l10n: l10n,
      ctrl: ctrl,
      query: _query,
      onTriggerFindInChat: widget.onTriggerFindInChat,
      onTriggerSearch: widget.onTriggerSearch,
      onToggleSidebar: widget.onToggleSidebar,
      onTriggerExport: widget.onTriggerExport,
    );
    final counts = <String, int>{};
    for (final e in entries) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);
    final showKeycaps = !(isTouchPlatform && isPhoneWidth(context));
    final stackTrailing =
        MediaQuery.textScalerOf(context).scale(1.0) >= 1.5 ||
        isPhoneWidth(context);
    final placeholder = l10n.t(L10nKey.palettePlaceholder);

    return PaletteModalFrame(
      onDismiss: ctrl.closeCommandPalette,
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      topPadding: 68,
      maxWidth: 580,
      maxHeight: 454,
      flushHeader: true,
      matchCounter: entries.isEmpty
          ? '0 / 0'
          : '${clampedIndex + 1} / ${entries.length}',
      queryController: queryController,
      queryFocus: queryFocus,
      placeholder: placeholder,
      semanticsLabel: placeholder,
      onSubmitted: () {
        if (entries.isNotEmpty) _runEntry(entries[clampedIndex]);
      },
      onChanged: (q) => setState(() {
        _query = q;
        selectedIndex = 0;
      }),
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: queryController.value,
        itemCount: entries.length,
        selectedIndex: clampedIndex,
        onSelect: selectAndReveal,
        onClearQuery: _clearQuery,
        onActivate: () => _runEntry(entries[clampedIndex]),
      ),
      children: [
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty ? '' : entries[clampedIndex].label,
        ),
        (entries.isEmpty
                ? FolioEmptyState(
                    icon: BistreUiIcon.search,
                    title: l10n.t(L10nKey.paletteEmpty),
                    actionLabel: _query.trim().isEmpty
                        ? null
                        : l10n.t(L10nKey.settingsClearSearch),
                    actionKey: _query.trim().isEmpty
                        ? null
                        : const ValueKey<String>('palette_empty_clear_search'),
                    onAction: _query.trim().isEmpty ? null : _clearQuery,
                    announce: true,
                    padding: BistreSpacing.xy(20, BistreSpacing.s24),
                  )
                : _CommandPaletteRowSnapViewport(
                    metrics: _rowMetrics,
                    listTopPad: _kListTopPad,
                    child: RepaintBoundary(
                      child: ScrollEdgeFade.singleChild(
                        fadeColor: theme.bgElevated,
                        controller: scrollCtrl,
                        padding: BistreSpacing.steb(
                          0,
                          _kListTopPad,
                          0,
                          _kListBottomPad,
                        ),
                        child: PaletteSelectionGlide(
                          activeKey: tileKeys.putIfAbsent(
                            clampedIndex,
                            GlobalKey.new,
                          ),
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          flush: true,
                          child: _MeasuredRowColumn(
                            metrics: _rowMetrics,
                            children: [
                              for (var i = 0; i < entries.length; i++)
                                PaletteActionRow(
                                  key: itemKeys.putIfAbsent(i, GlobalKey.new),
                                  tileKey: tileKeys.putIfAbsent(
                                    i,
                                    GlobalKey.new,
                                  ),
                                  icon: entries[i].icon,
                                  iconColor: i == clampedIndex
                                      ? BistreAccentOption.readableInk(
                                          theme.accentWax,
                                          <Color>[theme.bgElevated],
                                          theme.inkPrimary,
                                          minRatio: theme.reducedEffects
                                              ? 7.0
                                              : 4.5,
                                        )
                                      : theme.inkSecondary,
                                  label: entries[i].label,
                                  semanticsLabel: joinSemanticsLabel(
                                    entries[i].label,
                                    entries[i].shortcut,
                                  ),
                                  query: _query,
                                  isSelected: i == clampedIndex,
                                  stackTrailing: stackTrailing,
                                  header:
                                      i == 0 ||
                                          entries[i - 1].section !=
                                              entries[i].section
                                      ? buildEditorialSectionHeader(
                                          theme: theme,
                                          label: entries[i].section,
                                          count:
                                              counts[entries[i].section] ?? 0,
                                          showTopDivider: i > 0,
                                        )
                                      : null,
                                  trailing: _buildTrailing(
                                    theme,
                                    entries[i],
                                    isSelected: i == clampedIndex,
                                    showKeycaps: showKeycaps,
                                    stackTrailing: stackTrailing,
                                  ),
                                  onHoverEnter: () {
                                    if (selectedIndex != i) {
                                      setState(() => selectedIndex = i);
                                    }
                                  },
                                  onTap: () => _runEntry(entries[i]),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ))
            .flexible,
      ],
    );
  }
}

class _PaletteRowMetrics {
  List<double> rowBottoms = const <double>[];
}

class _MeasuredRowColumn extends Column {
  const _MeasuredRowColumn({required this.metrics, required super.children})
    : super(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
      );

  final _PaletteRowMetrics metrics;

  @override
  RenderFlex createRenderObject(BuildContext context) =>
      _RenderMeasuredRowColumn(
        metrics: metrics,
        direction: direction,
        mainAxisAlignment: mainAxisAlignment,
        mainAxisSize: mainAxisSize,
        crossAxisAlignment: crossAxisAlignment,
        textDirection: getEffectiveTextDirection(context),
        verticalDirection: verticalDirection,
        textBaseline: textBaseline,
        clipBehavior: clipBehavior,
        spacing: spacing,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderMeasuredRowColumn renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    renderObject.metrics = metrics;
  }
}

class _RenderMeasuredRowColumn extends RenderFlex {
  _RenderMeasuredRowColumn({
    required this.metrics,
    required super.direction,
    required super.mainAxisAlignment,
    required super.mainAxisSize,
    required super.crossAxisAlignment,
    required super.textDirection,
    required super.verticalDirection,
    required super.textBaseline,
    required super.clipBehavior,
    required super.spacing,
  });

  _PaletteRowMetrics metrics;

  @override
  void performLayout() {
    super.performLayout();
    final bottoms = <double>[];
    var row = firstChild;
    while (row != null) {
      final pd = row.parentData! as FlexParentData;
      bottoms.add(pd.offset.dy + row.size.height);
      row = pd.nextSibling;
    }
    metrics.rowBottoms = bottoms;
  }
}

/// Measures laid-out [PaletteActionRow] children and snaps the scroll viewport
/// height to the last complete row so rows never clip mid-line at rest,
/// regardless of section header padding, locale, or 200% text scale.
class _CommandPaletteRowSnapViewport extends SingleChildRenderObjectWidget {
  const _CommandPaletteRowSnapViewport({
    required this.metrics,
    required this.listTopPad,
    required super.child,
  });

  final _PaletteRowMetrics metrics;
  final double listTopPad;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCommandPaletteRowSnapViewport(
        metrics: metrics,
        listTopPad: listTopPad,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCommandPaletteRowSnapViewport renderObject,
  ) {
    renderObject
      ..metrics = metrics
      ..listTopPad = listTopPad;
  }
}

class _RenderCommandPaletteRowSnapViewport extends RenderProxyBox {
  _RenderCommandPaletteRowSnapViewport({
    required _PaletteRowMetrics metrics,
    required double listTopPad,
  }) : _metrics = metrics,
       _listTopPad = listTopPad;

  _PaletteRowMetrics _metrics;
  set metrics(_PaletteRowMetrics value) {
    if (identical(_metrics, value)) return;
    _metrics = value;
    markNeedsLayout();
  }

  double _listTopPad;
  set listTopPad(double value) {
    if (_listTopPad == value) return;
    _listTopPad = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final c = child;
    if (c == null) {
      size = constraints.smallest;
      return;
    }
    c.layout(constraints, parentUsesSize: true);
    var targetHeight = c.size.height;
    final bottoms = _metrics.rowBottoms;
    if (bottoms.isNotEmpty && constraints.hasBoundedHeight) {
      final maxH = constraints.maxHeight;
      var snapped = 0.0;
      var allFit = true;
      for (final b in bottoms) {
        final bottom = _listTopPad + b;
        if (bottom <= maxH + 0.5) {
          snapped = bottom;
        } else {
          allFit = false;
          break;
        }
      }
      if (!allFit && snapped > 0 && snapped < targetHeight - 0.5) {
        final clamped = snapped.clamp(constraints.minHeight, maxH);
        c.layout(
          constraints.copyWith(minHeight: clamped, maxHeight: clamped),
          parentUsesSize: true,
        );
        targetHeight = c.size.height;
      }
    }
    size = Size(c.size.width, targetHeight);
  }
}
