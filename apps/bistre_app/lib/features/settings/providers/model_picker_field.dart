import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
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
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart';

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
  });

  final FolioController controller;
  final String providerId;
  final TextEditingController textController;
  final FocusNode focusNode;
  final String placeholder;
  final ValueChanged<String> onSelectedModel;
  final String? semanticsLabel;

  @override
  State<ModelPickerField> createState() => _ModelPickerFieldState();
}

class _ModelPickerFieldState extends State<ModelPickerField> {
  final OverlayPortalController _portal = OverlayPortalController();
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

  bool get _hasFocusWithin =>
      widget.focusNode.hasFocus || _overlayScope.hasFocus;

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
    if (widget.providerId.trim().isNotEmpty) return widget.providerId.trim();
    return widget.controller.activeProvider?.id ??
        (widget.controller.providers.isNotEmpty
            ? widget.controller.providers.first.id
            : '');
  }

  void _scheduleCloseIfBlurred() {
    if (_hasFocusWithin) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_hasFocusWithin) _close();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _onInputFocusChanged() {
    if (widget.focusNode.hasFocus) {
      if (_suppressNextFocusOpen) {
        _suppressNextFocusOpen = false;
        return;
      }
      _open();
    } else {
      _scheduleCloseIfBlurred();
    }
  }

  void _onOverlayFocusChanged() {
    if (!_overlayScope.hasFocus) {
      _scheduleCloseIfBlurred();
    }
  }

  KeyEventResult _onOverlayKey(FocusNode _, KeyEvent event) =>
      BistreOverlayFocusNav.handleOverlayKey(
        event,
        scope: _overlayScope,
        anchorFocus: widget.focusNode,
        onDismiss: () => _close(restoreFocus: true),
      );

  void _dismissFromRegistry() {
    if (!mounted) return;
    _close(restoreFocus: true);
  }

  void _open() {
    if (_portal.isShowing) return;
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
    await ctrl.ensureCachedModelsLoaded(pid);
    if (!mounted) return;
    if (ctrl.modelsForProvider(pid).isEmpty &&
        ctrl.loadingModelsProviderId != pid) {
      await ctrl.fetchModelsForProvider(pid);
    }
  }

  void _close({bool restoreFocus = false}) {
    AnchoredPopoverRegistry.unregister(_dismissFromRegistry);
    if (_portal.isShowing) {
      _portal.hide();
      if (mounted) setState(() {});
    }
    if (restoreFocus && mounted && widget.focusNode.canRequestFocus) {
      if (!widget.focusNode.hasFocus) _suppressNextFocusOpen = true;
      widget.focusNode.requestFocus();
    }
  }

  void _toggleFromChevron() {
    if (_portal.isShowing) {
      _close(restoreFocus: true);
    } else {
      widget.focusNode.requestFocus();
      _open();
    }
  }

  List<EngineProviderModel> _matches() {
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    final typed = widget.textController.text.trim().toLowerCase();
    final query = widget.textController.text == _openedWith ? '' : typed;
    return modelPickerMatches(
      ctrl.modelsForProvider(pid),
      const <String>{},
      query,
    );
  }

  void _commit(String id) {
    final clean = id.trim();
    if (!isImeComposing(widget.textController.value) &&
        widget.textController.text != clean) {
      widget.textController.value = TextEditingValue(
        text: clean,
        selection: TextSelection.collapsed(offset: clean.length),
      );
    }
    _openedWith = clean;
    _close(restoreFocus: true);
    if (clean.isNotEmpty) widget.onSelectedModel(clean);
  }

  void _submit() {
    final matches = _matches();
    if (_portal.isShowing &&
        matches.isNotEmpty &&
        widget.textController.text != _openedWith) {
      _commit(matches[_highlight.clamp(0, matches.length - 1)].id);
    } else {
      _commit(widget.textController.text);
    }
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (isImeComposing(widget.textController.value)) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.tab &&
        _portal.isShowing &&
        !HardwareKeyboard.instance.isShiftPressed &&
        BistreOverlayFocusNav.focusFirst(_overlayScope)) {
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (!_portal.isShowing) return KeyEventResult.ignored;
      _close(restoreFocus: true);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
        !_portal.isShowing) {
      _open();
      return KeyEventResult.handled;
    }
    if (!_portal.isShowing) return KeyEventResult.ignored;
    final count = _matches().length;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlight,
      itemCount: count,
      allowRepeat: true,
      composingValue: widget.textController.value,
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
              onSubmitted: _submit,
              trailing: BistreIconButton(
                icon: _portal.isShowing
                    ? BistreUiIcon.chevronUp
                    : BistreUiIcon.chevronDown,
                size: 13,
                dimension: 28,
                semanticsLabel: widget.semanticsLabel ?? widget.placeholder,
                onPressed: _toggleFromChevron,
              ),
              onChanged: (_) {
                if (!_portal.isShowing) _open();
                setState(() => _highlight = 0);
              },
            ),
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
    final startEdge = v.openBelow
        ? AlignmentDirectional.bottomStart
        : AlignmentDirectional.topStart;
    final followEdge = v.openBelow
        ? AlignmentDirectional.topStart
        : AlignmentDirectional.bottomStart;
    final maxListH = (v.maxHeight - 64.0).clamp(56.0, 220.0);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[ctrl, widget.textController]),
      builder: (context, _) {
        final matches = _matches();
        final loading = ctrl.loadingModelsProviderId == pid;
        final current = widget.textController.text.trim();
        final estRowH = 34.0 * textScaleOf(context);
        final listH = math.min(
          maxListH,
          math.max(estRowH, matches.length * estRowH),
        );
        return PositionedDirectional(
          start: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            targetAnchor: startEdge.resolve(dir),
            followerAnchor: followEdge.resolve(dir),
            offset: Offset(shift, v.openBelow ? 4 : -4),
            child: FolioFadeSlide(
              beginOffset: Offset(0, v.openBelow ? -0.05 : 0.05),
              fade: false,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              child: TapRegion(
                groupId: _tapGroup,
                child: FocusScope(
                  node: _overlayScope,
                  onKeyEvent: _onOverlayKey,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minWidth: width,
                      maxWidth: width,
                      maxHeight: v.maxHeight,
                    ),
                    child: FolioSurface(
                      key: const ValueKey<String>('model_picker_popover'),
                      tone: FolioTone.elevated,
                      borderRadius: BistreRadius.r12,
                      padding: const EdgeInsetsDirectional.all(
                        BistreSpacing.s8,
                      ),
                      boxShadow: theme.floatingShadow,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          BistreListboxLiveAnnouncement(
                            announcement: matches.isEmpty
                                ? ''
                                : matches[_highlight.clamp(
                                        0,
                                        matches.length - 1,
                                      )]
                                      .id,
                          ),
                          Row(
                            children: [
                              Expanded(
                                child: InkText(
                                  loading
                                      ? l10n.t(
                                          L10nKey.providerActionLoadingModels,
                                        )
                                      : l10n.t(L10nKey.providerFieldModel),
                                  role: InkTextRole.captionMeta,
                                  color: theme.inkMuted,
                                ),
                              ),
                              EngravedButton(
                                label: l10n.t(L10nKey.providerActionLoadModels),
                                compact: true,
                                onPressed: (loading || pid.isEmpty)
                                    ? null
                                    : () => unawaited(
                                        ctrl.fetchModelsForProvider(pid),
                                      ),
                              ),
                              const SizedBox(width: 4),
                              BistreIconButton(
                                icon: BistreUiIcon.close,
                                size: 12,
                                dimension: 28,
                                semanticsLabel: l10n.t(L10nKey.shellClose),
                                onPressed: () => _close(restoreFocus: true),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          if (matches.isEmpty)
                            BistreLiveStatus.text(
                              loading
                                  ? l10n.t(L10nKey.providerActionLoadingModels)
                                  : l10n.t(L10nKey.settingsModelNoLoaded),
                              color: theme.inkMuted,
                              padding: const EdgeInsetsDirectional.symmetric(
                                vertical: 6,
                                horizontal: 8,
                              ),
                              debounce: BistreLiveStatus.defaultDebounce,
                            )
                          else
                            Flexible(
                              child: SizedBox(
                                height: listH,
                                child: ExcludeFocus(
                                  child: ScrollEdgeFade(
                                    fadeColor: theme.bgElevated,
                                    child: ListView.builder(
                                      controller: _listScroll,
                                      itemCount: matches.length,
                                      itemBuilder: (_, i) => SettingsOptionTile(
                                        label: matches[i].id,
                                        selected: current == matches[i].id,
                                        highlighted: i == _highlight,
                                        compact: true,
                                        minHeight: 28,
                                        onTap: () => _commit(matches[i].id),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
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
}

/// The models the picker lists: every visible model, or those matching [query] by id
/// or name. No cap: the list is built lazily, so a provider with hundreds of models shows
/// them all.
List<EngineProviderModel> modelPickerMatches(
  List<EngineProviderModel> models,
  Set<String> hidden,
  String query,
) {
  final q = query.trim().toLowerCase();
  return <EngineProviderModel>[
    for (final m in models)
      if (!hidden.contains(m.id) &&
          (q.isEmpty ||
              m.id.toLowerCase().contains(q) ||
              m.displayName.toLowerCase().contains(q)))
        m,
  ];
}
