import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';

/// The model field: one combobox. Focusing or clicking it opens the provider's models
/// anchored via [PopoverPlacement] (flipping upward above the keyboard or bottom edge)
/// and registered with [AnchoredPopoverRegistry]; typing filters them while keeping focus;
/// arrow keys move and scroll the highlight; Enter picks the highlighted model; Esc, Back,
/// or a click elsewhere closes.
class ModelPickerField extends StatefulWidget {
  const ModelPickerField({
    super.key,
    required this.controller,
    required this.providerId,
    required this.textController,
    required this.focusNode,
    required this.placeholder,
    required this.onSelectedModel,
    this.semanticsLabel,
    this.formField = false,
  });

  final FolioController controller;
  final String providerId, placeholder;
  final TextEditingController textController;
  final FocusNode focusNode;
  final ValueChanged<String> onSelectedModel;
  final String? semanticsLabel;
  final bool formField;

  @override
  State<ModelPickerField> createState() => _ModelPickerFieldState();
}

class _ModelPickerFieldState extends State<ModelPickerField> {
  final FolioOverlayController _portal = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final ScrollController _listScroll = ScrollController();
  final FocusScopeNode _overlayScope = FocusScopeNode(
    debugLabel: 'model_picker_overlay',
  );
  final Object _tapGroup = Object();
  int _highlight = 0;

  /// The text when the list opened: an unchanged field lists every model.
  String _openedWith = '';
  bool _suppressNextFocusOpen = false;
  List<EngineProviderModel>? _cachedModels;
  FuzzySearchIndex<EngineProviderModel>? _cachedIndex;

  bool get _hasFocusWithin =>
      widget.focusNode.hasFocus || _overlayScope.hasFocus;

  bool get _isOpen => _portal.openListenable.value;

  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_onInputFocusChanged);
    _overlayScope.addListener(_onOverlayFocusChanged);
  }

  @override
  void didUpdateWidget(ModelPickerField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onInputFocusChanged);
      widget.focusNode.addListener(_onInputFocusChanged);
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.providerId != widget.providerId) {
      _cachedModels = null;
      _cachedIndex = null;
    }
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_dismissFromRegistry);
    widget.focusNode.removeListener(_onInputFocusChanged);
    _overlayScope.removeListener(_onOverlayFocusChanged);
    _overlayScope.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  String _effectiveProviderId() {
    final pid = widget.providerId.trim();
    if (pid.isNotEmpty) return pid;
    return widget.controller.activeProvider?.id ??
        widget.controller.providers.firstOrNull?.id ??
        '';
  }

  void _scheduleCloseIfBlurred() {
    if (_hasFocusWithin) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_hasFocusWithin) _close();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _onInputFocusChanged() {
    if (!widget.focusNode.hasFocus) return _scheduleCloseIfBlurred();
    if (_suppressNextFocusOpen) {
      _suppressNextFocusOpen = false;
      return;
    }
    _open();
  }

  void _onOverlayFocusChanged() {
    if (!_overlayScope.hasFocus) _scheduleCloseIfBlurred();
  }

  KeyEventResult _onOverlayKey(FocusNode _, KeyEvent event) =>
      BistreOverlayFocusNav.handleOverlayKey(
        event,
        scope: _overlayScope,
        anchorFocus: widget.focusNode,
        onDismiss: () => _close(restoreFocus: true),
      );

  void _dismissFromRegistry() {
    if (mounted) _close(restoreFocus: true);
  }

  void _open() {
    if (_isOpen) return;
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    if (pid.isNotEmpty &&
        ctrl.modelsForProvider(pid).isEmpty &&
        ctrl.loadingModelsProviderId != pid) {
      unawaited(_hydrateOrFetch(ctrl, pid));
    }
    _openedWith = widget.textController.text;
    AnchoredPopoverRegistry.register(_dismissFromRegistry);
    setState(() => _highlight = 0);
    _portal.show();
  }

  Future<void> _hydrateOrFetch(FolioController ctrl, String pid) async {
    await ctrl.modelCatalogController.ensureCachedModelsLoaded(pid);
    if (mounted &&
        ctrl.modelsForProvider(pid).isEmpty &&
        ctrl.loadingModelsProviderId != pid) {
      await ctrl.fetchModelsForProvider(pid);
    }
  }

  void _close({bool restoreFocus = false}) {
    AnchoredPopoverRegistry.unregister(_dismissFromRegistry);
    if (_isOpen || _portal.isShowing) {
      _portal.hide();
      if (mounted) setState(() {});
    }
    if (restoreFocus && mounted && widget.focusNode.canRequestFocus) {
      if (!widget.focusNode.hasFocus) _suppressNextFocusOpen = true;
      widget.focusNode.requestFocus();
    }
  }

  void _toggleFromChevron() {
    if (_isOpen) {
      _close(restoreFocus: true);
    } else {
      widget.focusNode.requestFocus();
      _open();
    }
  }

  List<EngineProviderModel> _matches() {
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    final models = ctrl.modelsForProvider(pid);
    if (_cachedIndex == null || !identical(_cachedModels, models)) {
      _cachedModels = models;
      _cachedIndex = FuzzySearchIndex<EngineProviderModel>(
        models,
        fieldsOf: (m) => <String>[
          m.displayName,
          m.id,
          ...capabilitySearchTokens(m.catalog),
        ],
      );
    }
    final typed = widget.textController.text.trim().toLowerCase();
    final query = widget.textController.text == _openedWith ? '' : typed;
    return _cachedIndex!.search(query);
  }

  void _commit(String id) {
    final clean = id.trim();
    if (!isImeComposing(widget.textController.value) &&
        widget.textController.text != clean) {
      widget.textController.setTextCollapsed(clean);
    }
    _openedWith = clean;
    _close(restoreFocus: true);
    if (clean.isNotEmpty) widget.onSelectedModel(clean);
  }

  void _submit() {
    final matches = _matches();
    if (_isOpen &&
        matches.isNotEmpty &&
        widget.textController.text != _openedWith) {
      _commit(matches[_highlight.clamp(0, matches.length - 1)].id);
    } else {
      _commit(widget.textController.text);
    }
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        isImeComposing(widget.textController.value)) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (event is KeyDownEvent &&
        key == LogicalKeyboardKey.tab &&
        _isOpen &&
        !HardwareKeyboard.instance.isShiftPressed &&
        BistreOverlayFocusNav.focusFirst(_overlayScope)) {
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (!_isOpen) return KeyEventResult.ignored;
      _close(restoreFocus: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown && !_isOpen) {
      _open();
      return KeyEventResult.handled;
    }
    if (!_isOpen) return KeyEventResult.ignored;
    final count = _matches().length;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlight,
      itemCount: count,
      allowRepeat: true,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() => _highlight = next);
    BistreListboxScroll.revealScrollIndex(
      context,
      _listScroll,
      index: next,
      itemCount: count,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: _buildList,
      child: CompositedTransformTarget(
        link: _link,
        child: TapRegion(
          groupId: _tapGroup,
          onTapOutside: (_) {
            _close();
            widget.focusNode.unfocus();
            _overlayScope.unfocus();
          },
          child: Focus(
            onKeyEvent: _onKey,
            child: QuillInput(
              controller: widget.textController,
              focusNode: widget.focusNode,
              placeholder: widget.placeholder,
              semanticsLabel: widget.semanticsLabel ?? widget.placeholder,
              tapRegionGroupId: _tapGroup,
              maxLines: 1,
              compact: widget.formField,
              inset: !widget.formField,
              textDirection: TextDirection.ltr,
              onSubmitted: _submit,
              trailing: AdaptiveTapTarget(
                child: BistreIconButton(
                  icon: _isOpen
                      ? BistreUiIcon.chevronUp
                      : BistreUiIcon.chevronDown,
                  size: 13,
                  dimension: widget.formField ? 24 : 28,
                  expanded: _isOpen,
                  semanticsLabel: widget.semanticsLabel ?? widget.placeholder,
                  onPressed: _toggleFromChevron,
                ),
              ),
              onChanged: (_) {
                if (!_isOpen) _open();
                setState(() => _highlight = 0);
              },
            ).constrain(minHeight: widget.formField ? 40 : 0),
          ),
        ),
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    // Subscribe to soft keyboard insets so upward placement updates immediately.
    MediaQuery.viewInsetsOf(context);
    final box = this.context.findRenderObject();
    final preferredW = math.max(
      220.0,
      box is RenderBox && box.hasSize ? box.size.width : 320.0,
    );
    final width = PopoverPlacement.popoverWidthFor(context, preferredW);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: true,
    );
    final v = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: 280.0,
      preferBelow: true,
    );
    final dir = Directionality.of(context);
    final maxListH = (v.maxHeight - 64.0).clamp(56.0, 220.0);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        ctrl.stores.modelPicker,
        widget.textController,
      ]),
      builder: (context, _) {
        final totalCount = ctrl.modelsForProvider(pid).length;
        final matches = _matches();
        final loading = ctrl.loadingModelsProviderId == pid;
        final current = widget.textController.text.trim();
        final filtered =
            widget.textController.text != _openedWith && current.isNotEmpty;
        final isLocal =
            ctrl.providers.where((p) => p.id == pid).firstOrNull?.isLocal ??
            false;
        final touchList = isTouchPlatform || isTouchViewport(context);
        final estRowH = (touchList ? 50.0 : 42.0) * textScaleOf(context);
        final listH = math.min(
          maxListH,
          math.max(estRowH, matches.length * estRowH),
        );
        final activeId = matches.isEmpty
            ? ''
            : matches[_highlight.clamp(0, matches.length - 1)].id;
        return PositionedDirectional(
          start: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            targetAnchor:
                (v.openBelow
                        ? AlignmentDirectional.bottomStart
                        : AlignmentDirectional.topStart)
                    .resolve(dir),
            followerAnchor:
                (v.openBelow
                        ? AlignmentDirectional.topStart
                        : AlignmentDirectional.bottomStart)
                    .resolve(dir),
            offset: Offset(shift, v.openBelow ? 4 : -4),
            child: FolioOverlayFade(
              controller: _portal,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              scaleChild: false,
              child: FolioFadeSlide(
                beginOffset: Offset(0, v.openBelow ? -0.05 : 0.05),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: TapRegion(
                  groupId: _tapGroup,
                  child: FocusScope(
                    node: _overlayScope,
                    onKeyEvent: _onOverlayKey,
                    child:
                        bistrePanel(
                          theme.bgElevated,
                          key: const ValueKey<String>('model_picker_popover'),
                          radius: BistreRadius.circular(BistreRadius.r12),
                          border: theme.reducedEffects
                              ? theme.borderControl
                              : theme.borderHairline,
                          padding: BistreSpacing.xy(8, 8),
                          boxShadow: theme.floatingShadow,
                          child: bistreColumn([
                            BistreListboxLiveAnnouncement(
                              announcement: activeId,
                            ),
                            bistreRow(
                              [
                                InkText.caption(
                                  l10n.t(
                                    loading
                                        ? L10nKey.providerActionLoadingModels
                                        : L10nKey.providerFieldModel,
                                  ),
                                  color: theme.inkMuted,
                                ).exp,
                                if (totalCount > 0)
                                  buildMatchCountReadout(
                                    theme,
                                    matched: matches.length,
                                    total: totalCount,
                                    filtered: filtered,
                                  ),
                                EngravedButton(
                                  label: l10n.t(
                                    L10nKey.providerActionLoadModels,
                                  ),
                                  compact: true,
                                  onPressed: (loading || pid.isEmpty)
                                      ? null
                                      : () => unawaited(
                                          ctrl.fetchModelsForProvider(pid),
                                        ),
                                ),
                                bistreCloseButton(
                                  l10n.t(L10nKey.shellClose),
                                  () => _close(restoreFocus: true),
                                  size: 12,
                                ),
                              ],
                              spacing: 6,
                              max: true,
                            ),
                            const SizedBox(height: 6),
                            const FolioDivider(),
                            if (matches.isEmpty)
                              BistreLiveStatus.text(
                                l10n.t(
                                  loading
                                      ? L10nKey.providerActionLoadingModels
                                      : L10nKey.settingsModelNoLoaded,
                                ),
                                color: theme.inkMuted,
                                padding: BistreSpacing.xy(8, 6),
                                debounce: BistreLiveStatus.defaultDebounce,
                              )
                            else
                              SizedBox(
                                height: listH,
                                child: ExcludeFocus(
                                  child: ScrollEdgeFade(
                                    fadeColor: theme.bgElevated,
                                    child: ListView.separated(
                                      controller: _listScroll,
                                      padding: EdgeInsetsDirectional.zero,
                                      itemCount: matches.length,
                                      separatorBuilder: (_, _) =>
                                          const FolioDivider(),
                                      itemBuilder: (ctx, i) => _buildModelRow(
                                        theme,
                                        l10n,
                                        matches[i],
                                        selected: current == matches[i].id,
                                        highlighted: i == _highlight,
                                        isLocal: isLocal,
                                      ),
                                    ),
                                  ),
                                ),
                              ).flexible,
                          ]),
                        ).constrain(
                          minWidth: width,
                          maxWidth: width,
                          maxHeight: v.maxHeight,
                        ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildModelRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineProviderModel model, {
    required bool selected,
    required bool highlighted,
    required bool isLocal,
  }) {
    final indicators = buildModelCapabilityIndicators(
      theme,
      l10n,
      model.catalog,
    );
    final ledger = buildModelLedgerColumns(
      theme,
      catalog: model.catalog,
      isLocal: isLocal,
      compact: true,
    );
    return BistreInteractive(
      semanticsLabel: model.id,
      selected: selected,
      onTap: () => _commit(model.id),
      builder: (context, hovered, focused) {
        final compactLedger = textScaleOf(context) >= 1.5;
        final touchRow = isTouchPlatform || isTouchViewport(context);
        final subItems = <Widget>[
          ...indicators,
          if (compactLedger && ledger != null) ledger,
        ];
        return EaseDecoration(
          decoration: activeRailDecoration(
            theme,
            selected: selected,
            hovered: hovered,
            highlighted: highlighted || focused,
          ),
          child: Padding(
            padding: BistreSpacing.only(
              s: 10,
              e: 8,
              t: touchRow ? 10 : 6,
              b: touchRow ? 10 : 6,
            ),
            child: bistreRow(
              [
                bistreColumn([
                  InkText.compact(
                    model.id,
                    color: selected ? theme.accentBrass : theme.inkPrimary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    singleLine: true,
                  ),
                  if (subItems.isNotEmpty)
                    Padding(
                      padding: BistreSpacing.only(t: 2),
                      child: bistreWrap(subItems, spacing: 6, runSpacing: 2),
                    ),
                ]).exp,
                if (!compactLedger && ledger != null) ledger,
                if (selected)
                  const BistreIcon.accent(BistreUiIcon.check, size: 13),
              ],
              spacing: 8,
              max: true,
            ),
          ).constrain(minHeight: touchRow ? 48.0 : 0.0),
        );
      },
    );
  }
}

/// The models the picker lists: every visible model, or those matching [query] by id,
/// name, or capability tokens. No cap: the list is built lazily, so a provider with
/// hundreds of models shows them all.
List<EngineProviderModel> modelPickerMatches(
  List<EngineProviderModel> models,
  Set<String> hidden,
  String query,
) {
  final visible = <EngineProviderModel>[
    for (final m in models)
      if (!hidden.contains(m.id)) m,
  ];
  return fuzzyFilter<EngineProviderModel>(
    visible,
    query,
    (m) => <String>[m.displayName, m.id, ...capabilitySearchTokens(m.catalog)],
  );
}
