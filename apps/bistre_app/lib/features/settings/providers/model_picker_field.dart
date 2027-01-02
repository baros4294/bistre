import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart'
    show disposeNotifiers, rebindListenable;
import 'providers_settings_rows.dart' show ModelPickerPopover;

List<String> _modelSearchFields(EngineProviderModel m) => <String>[
  m.displayName,
  m.id,
  ...capabilitySearchTokens(m.catalog),
];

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
    this.compact = false,
  });

  final FolioController controller;
  final String providerId, placeholder;
  final TextEditingController textController;
  final FocusNode focusNode;
  final ValueChanged<String> onSelectedModel;
  final String? semanticsLabel;
  final bool formField, compact;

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
  bool _dismissedByEscape = false;
  bool _suppressBlurCommit = false;
  List<EngineProviderModel>? _cachedModels;
  FuzzySearchIndex<EngineProviderModel>? _cachedIndex;

  bool get _hasFocusWithin =>
      widget.focusNode.hasFocus || _overlayScope.hasFocus;

  bool get _isOpen => _portal.openListenable.value;

  @override
  void initState() {
    super.initState();
    _openedWith = widget.textController.text;
    widget.focusNode.addListener(_onInputFocusChanged);
    _overlayScope.addListener(_onOverlayFocusChanged);
  }

  @override
  void didUpdateWidget(ModelPickerField oldWidget) {
    super.didUpdateWidget(oldWidget);
    rebindListenable(
      oldWidget.focusNode,
      widget.focusNode,
      _onInputFocusChanged,
    );
    if (oldWidget.textController != widget.textController) {
      _openedWith = widget.textController.text;
      _dismissedByEscape = false;
    } else if (!_hasFocusWithin &&
        !_isOpen &&
        !isImeComposing(widget.textController.value)) {
      _openedWith = widget.textController.text;
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.providerId != widget.providerId) {
      _cachedModels = null;
      _cachedIndex = null;
    }
  }

  @override
  void deactivate() {
    _commitDraftOnExit(fromDeactivate: true);
    super.deactivate();
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_dismissFromRegistry);
    widget.focusNode.removeListener(_onInputFocusChanged);
    _overlayScope.removeListener(_onOverlayFocusChanged);
    disposeNotifiers([_overlayScope, _listScroll]);
    super.dispose();
  }

  String _effectiveProviderId() {
    final pid = widget.providerId.trim();
    if (pid.isNotEmpty) return pid;
    return widget.controller.activeProvider?.id ??
        widget.controller.providers.firstOrNull?.id ??
        '';
  }

  void _scheduleCloseIfBlurred({bool skipCommit = false}) {
    if (_hasFocusWithin) return;
    if (skipCommit) _suppressBlurCommit = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_hasFocusWithin) {
        if (!_suppressBlurCommit) _commitDraftOnExit();
        _suppressBlurCommit = false;
        _close();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _onInputFocusChanged() {
    if (!widget.focusNode.hasFocus) {
      return _scheduleCloseIfBlurred(
        skipCommit: isImeComposing(widget.textController.value),
      );
    }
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
        onDismiss: () {
          _dismissedByEscape = true;
          _close(restoreFocus: true);
        },
      );

  void _dismissFromRegistry() {
    if (mounted) _close(restoreFocus: true);
  }

  void _open({bool preserveOpenedWith = false}) {
    if (_isOpen) return;
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    if (pid.isNotEmpty &&
        ctrl.modelsForProvider(pid).isEmpty &&
        ctrl.loadingModelsProviderId != pid) {
      unawaited(_hydrateOrFetch(ctrl, pid));
    }
    if (!preserveOpenedWith) {
      _openedWith = widget.textController.text;
    }
    _dismissedByEscape = false;
    _suppressBlurCommit = false;
    AnchoredPopoverRegistry.register(_dismissFromRegistry);
    setState(() => _highlight = 0);
    _portal.show();
  }

  Future<void> _hydrateOrFetch(FolioController ctrl, String pid) async {
    await ctrl.modelCatalogController.ensureCachedModelsLoaded(pid);
    if (mounted &&
        ctrl.modelsForProvider(pid).isEmpty &&
        ctrl.loadingModelsProviderId != pid) {
      await ctrl.providerCatalogController.fetchModelsForProvider(pid);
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
        fieldsOf: _modelSearchFields,
      );
    }
    final typed = widget.textController.text.trim().toLowerCase();
    final query = widget.textController.text == _openedWith ? '' : typed;
    return _cachedIndex!.search(query);
  }

  void _commitDraftOnExit({bool fromDeactivate = false}) {
    if (_dismissedByEscape || isImeComposing(widget.textController.value)) {
      return;
    }
    final raw = widget.textController.text;
    if (raw == _openedWith) return;
    final clean = raw.trim();
    if (clean.isEmpty || clean == _openedWith.trim()) return;
    if (!fromDeactivate && raw != clean) {
      widget.textController.setTextCollapsed(clean);
    }
    _openedWith = clean;
    if (fromDeactivate) {
      final cb = widget.onSelectedModel;
      scheduleMicrotask(() => cb(clean));
    } else {
      widget.onSelectedModel(clean);
    }
  }

  void _commit(String id) {
    final clean = id.trim();
    final previous = _openedWith.trim();
    _dismissedByEscape = false;
    _suppressBlurCommit = false;
    if (!isImeComposing(widget.textController.value) &&
        widget.textController.text != clean) {
      widget.textController.setTextCollapsed(clean);
    }
    _openedWith = clean;
    _close(restoreFocus: true);
    if (clean.isNotEmpty && clean != previous) widget.onSelectedModel(clean);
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
      _dismissedByEscape = true;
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
            if (isImeComposing(widget.textController.value)) {
              _suppressBlurCommit = true;
            } else {
              _commitDraftOnExit();
            }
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
              compact: widget.formField || widget.compact,
              inset: !widget.formField,
              textDirection: TextDirection.ltr,
              onSubmitted: _submit,
              trailing: BistreIconButton(
                icon: _isOpen
                    ? BistreUiIcon.chevronUp
                    : BistreUiIcon.chevronDown,
                size: 13,
                dimension: widget.formField || widget.compact ? 24 : 28,
                minTapSize:
                    (widget.formField || widget.compact) &&
                        !isTouchErgonomicsFor(context)
                    ? 24.0
                    : null,
                expanded: _isOpen,
                semanticsLabel: widget.semanticsLabel ?? widget.placeholder,
                onPressed: _toggleFromChevron,
              ),
              onChanged: (_) {
                _dismissedByEscape = false;
                _suppressBlurCommit = false;
                if (!_isOpen) _open(preserveOpenedWith: true);
                setState(() => _highlight = 0);
              },
            ).constrain(minHeight: widget.formField ? 40 : 0),
          ),
        ),
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final ctrl = widget.controller;
    final pid = _effectiveProviderId();
    // Subscribe to soft keyboard insets so upward placement updates immediately.
    MediaQuery.viewInsetsOf(context);
    final box = this.context.findRenderObject();
    final anchorW = box is RenderBox && box.hasSize ? box.size.width : 440.0;
    final preferredW = math.max(440.0, anchorW);
    final width = PopoverPlacement.popoverWidthFor(context, preferredW);
    final alignStart = anchorW >= width;
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: alignStart,
    );
    final v = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferBelow: true,
    );
    final dir = Directionality.of(context);
    final maxListH = (v.maxHeight - 72.0).clamp(80.0, 388.0);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        ctrl.stores.modelPicker,
        widget.textController,
      ]),
      builder: (context, _) {
        final current = widget.textController.text.trim();
        final isLocal =
            ctrl.providers.where((p) => p.id == pid).firstOrNull?.isLocal ??
            false;
        return PositionedDirectional(
          start: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            targetAnchor:
                (v.openBelow
                        ? (alignStart
                              ? AlignmentDirectional.bottomStart
                              : AlignmentDirectional.bottomEnd)
                        : (alignStart
                              ? AlignmentDirectional.topStart
                              : AlignmentDirectional.topEnd))
                    .resolve(dir),
            followerAnchor:
                (v.openBelow
                        ? (alignStart
                              ? AlignmentDirectional.topStart
                              : AlignmentDirectional.topEnd)
                        : (alignStart
                              ? AlignmentDirectional.bottomStart
                              : AlignmentDirectional.bottomEnd))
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
                    child: ModelPickerPopover(
                      controller: ctrl,
                      providerId: pid,
                      matches: _matches(),
                      totalCount: ctrl.modelsForProvider(pid).length,
                      loading: ctrl.loadingModelsProviderId == pid,
                      filtered:
                          widget.textController.text != _openedWith &&
                          current.isNotEmpty,
                      isLocal: isLocal,
                      currentModelId: current,
                      highlightIndex: _highlight,
                      listScroll: _listScroll,
                      width: width,
                      maxHeight: v.maxHeight,
                      maxListHeight: maxListH,
                      onSelect: _commit,
                      onClose: () => _close(restoreFocus: true),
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
