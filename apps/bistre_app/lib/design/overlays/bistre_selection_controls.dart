import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Pure `package:flutter/widgets.dart` selection handles (zero Material/Cupertino, ADR-0001).
/// Mixing in [TextSelectionHandleControls] makes Flutter use the `contextMenuBuilder` and its
/// live Cut/Copy/Paste rules: Paste only when the clipboard holds text, no Cut or Copy
/// in a masked field. Without it Flutter falls back to a fixed legacy toolbar.
class BistreSelectionControls extends TextSelectionControls
    with TextSelectionHandleControls {
  BistreSelectionControls();

  static const double _handleHitSize = 32, _handleDotSize = 14;

  @override
  Widget buildHandle(
    BuildContext context,
    TextSelectionHandleType type,
    double textLineHeight, [
    VoidCallback? onTap,
  ]) {
    final theme = BistreTheme.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox.square(
        dimension: _handleHitSize,
        child: const EdgeInsetsDirectional.only(top: 4)
            .pad(
              SizedBox.square(
                dimension: _handleDotSize,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.accentWax,
                    shape: BoxShape.circle,
                    border: Border.all(color: theme.bgElevated, width: 1.5),
                  ),
                ),
              ),
            )
            .align(Alignment.topCenter),
      ),
    );
  }

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) =>
      const Offset(_handleHitSize / 2, 4);

  @override
  Size getHandleSize(double textLineHeight) =>
      const Size(_handleHitSize, _handleHitSize);
}

/// Pure `package:flutter/widgets.dart` context menu for `EditableText` inside `QuillInput`
/// (Cut / Copy / Paste / Select all, zero Material/Cupertino dependency).
///
/// A field whose ancestors handle [PasteTextIntent] (the composer, which turns pasted files
/// and pictures into attachments) gets Paste through that handler, and always offers it:
/// Flutter shows Paste only for clipboard text, so a copied picture had no Paste on touch.
Widget buildBistreEditableContextMenu(
  BuildContext context,
  EditableTextState state,
) {
  final fieldContext = state.context;
  final raw = state.contextMenuButtonItems;
  if (Actions.maybeFind<PasteTextIntent>(fieldContext) == null) {
    return _bistreContextMenu(context, raw, state.contextMenuAnchors);
  }
  final items = [
    for (final i in raw)
      if (i.type != ContextMenuButtonType.paste) i,
  ];
  final idx = items.indexWhere(
    (i) => i.type == ContextMenuButtonType.selectAll,
  );
  items.insert(
    idx < 0 ? items.length : idx,
    ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      onPressed: () {
        state.hideToolbar();
        Actions.invoke(
          fieldContext,
          const PasteTextIntent(SelectionChangedCause.toolbar),
        );
      },
    ),
  );
  return _bistreContextMenu(context, items, state.contextMenuAnchors);
}

/// The same menu for selected message text (`SelectableRegion`): Copy and Select all.
Widget buildBistreSelectableContextMenu(
  BuildContext context,
  SelectableRegionState selectableRegionState,
) => _bistreContextMenu(
  context,
  selectableRegionState.contextMenuButtonItems,
  selectableRegionState.contextMenuAnchors,
);

/// Message selection menu with Copy, Select all, and a localized Quote action when
/// [selectedText] returns non-empty text.
SelectableRegionContextMenuBuilder buildBistreSelectableContextMenuWithQuote({
  required ValueGetter<String?> selectedText,
  required ValueChanged<String> onQuote,
}) => (context, state) {
  final text = selectedText()?.trim();
  return _bistreContextMenu(context, [
    ...state.contextMenuButtonItems,
    if (text != null && text.isNotEmpty)
      ContextMenuButtonItem(
        type: ContextMenuButtonType.custom,
        label: BistreLocalizations.of(context).t(L10nKey.shellSelectionQuote),
        onPressed: () {
          state.hideToolbar();
          state.clearSelection();
          onQuote(text);
        },
      ),
  ], state.contextMenuAnchors);
};

/// Wraps [child] in a [SelectableRegion] with [BistreSelectionControls] and optional
/// selection quoting when [onQuoteSelection] is provided.
class BistreSelectableRegion extends StatefulWidget {
  const BistreSelectableRegion({
    super.key,
    this.onQuoteSelection,
    required this.child,
  });

  final ValueChanged<String>? onQuoteSelection;
  final Widget child;

  @override
  State<BistreSelectableRegion> createState() => _BistreSelectableRegionState();
}

class _BistreSelectableRegionState extends State<BistreSelectableRegion> {
  final _controls = BistreSelectionControls();
  String? _selectedText;

  @override
  Widget build(BuildContext context) {
    final onQuote = widget.onQuoteSelection;
    return SelectableRegion(
      selectionControls: _controls,
      onSelectionChanged: onQuote == null
          ? null
          : (c) => _selectedText = c?.plainText,
      contextMenuBuilder: onQuote == null
          ? buildBistreSelectableContextMenu
          : buildBistreSelectableContextMenuWithQuote(
              selectedText: () => _selectedText,
              onQuote: onQuote,
            ),
      child: widget.child,
    );
  }
}

Widget _bistreContextMenu(
  BuildContext context,
  List<ContextMenuButtonItem> items,
  TextSelectionToolbarAnchors anchors,
) {
  final l10n = BistreLocalizations.of(context);
  if (items.isEmpty) return const SizedBox.shrink();

  String? labelFor(ContextMenuButtonItem item) => switch (item.type) {
    ContextMenuButtonType.cut => l10n.t(L10nKey.shellSelectionCut),
    ContextMenuButtonType.copy => l10n.t(L10nKey.shellSelectionCopy),
    ContextMenuButtonType.paste => l10n.t(L10nKey.shellSelectionPaste),
    ContextMenuButtonType.selectAll => l10n.t(L10nKey.shellSelectionSelectAll),
    ContextMenuButtonType.custom => item.label,
    _ => null,
  };

  final visible = <(String, VoidCallback)>[
    for (final item in items)
      if (labelFor(item) case final label?
          when label.isNotEmpty && item.onPressed != null)
        (label, item.onPressed!),
  ];
  if (visible.isEmpty) return const SizedBox.shrink();

  final pad = MediaQuery.paddingOf(context), size = MediaQuery.sizeOf(context);
  final bottom = math.max(pad.bottom, MediaQuery.viewInsetsOf(context).bottom);
  return CustomSingleChildLayout(
    delegate: _ToolbarLayoutDelegate(anchors, pad.top, bottom),
    child:
        FolioSurface(
          tone: FolioTone.elevated,
          padding: BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s4),
          child: ScrollEdgeFade.singleChild(
            child: Wrap(
              spacing: BistreSpacing.s4,
              runSpacing: BistreSpacing.s4,
              children: [
                for (final (label, onPressed) in visible)
                  EngravedButton(
                    label: label,
                    compact: true,
                    onPressed: onPressed,
                  ),
              ],
            ),
          ),
        ).constrain(
          maxWidth: math.max(120.0, size.width - 16.0),
          maxHeight: math.max(
            64.0,
            (size.height - pad.top - bottom - 16.0) * 0.6,
          ),
        ),
  );
}

/// Computes a toolbar position that keeps both selection handles unobstructed: prefers above
/// [primaryAnchor], flips below [secondaryAnchor] with handle clearance when near the top edge,
/// and pins to the top safe area for viewport-spanning selections.
Offset computeBistreSelectionToolbarOffset({
  required Size viewportSize,
  required Size toolbarSize,
  required Offset primaryAnchor,
  Offset? secondaryAnchor,
  double topInset = 0,
  double bottomInset = 0,
}) {
  // 36 px below clears the 32 px handle hit box so touch drags are never intercepted.
  const edge = 8.0, aboveGap = 16.0, belowGap = 36.0;
  final maxDx = math.max(edge, viewportSize.width - toolbarSize.width - edge);
  final minDy = topInset + edge;
  final maxDy = math.max(
    minDy,
    viewportSize.height - bottomInset - toolbarSize.height - edge,
  );
  final aboveDy = primaryAnchor.dy - toolbarSize.height - aboveGap;
  final bottom = secondaryAnchor ?? primaryAnchor;
  final belowDy = bottom.dy + belowGap;
  final (dy, anchorX) = aboveDy >= minDy && aboveDy <= maxDy
      ? (aboveDy, primaryAnchor.dx)
      : belowDy <= maxDy
      ? (belowDy.clamp(minDy, maxDy), bottom.dx)
      : (minDy, primaryAnchor.dx);
  return Offset((anchorX - toolbarSize.width / 2).clamp(edge, maxDx), dy);
}

class _ToolbarLayoutDelegate extends SingleChildLayoutDelegate {
  const _ToolbarLayoutDelegate(this.anchors, this.topInset, this.bottomInset);

  final TextSelectionToolbarAnchors anchors;
  final double topInset, bottomInset;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(BistreSpacing.xy(8, 8).resolve(TextDirection.ltr));

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      computeBistreSelectionToolbarOffset(
        viewportSize: size,
        toolbarSize: childSize,
        primaryAnchor: anchors.primaryAnchor,
        secondaryAnchor: anchors.secondaryAnchor,
        topInset: topInset,
        bottomInset: bottomInset,
      );

  @override
  bool shouldRelayout(_ToolbarLayoutDelegate old) =>
      old.anchors != anchors ||
      old.topInset != topInset ||
      old.bottomInset != bottomInset;
}

/// Pauses `EditableText`'s 2 Hz cursor blink after [idleDelay] of inactivity so a
/// focused empty composer burns zero idle frames while preserving full keyboard focus.
final class IdleCursorController {
  IdleCursorController({
    required this.onChanged,
    this.idleDelay = const Duration(milliseconds: 900),
  });

  final VoidCallback onChanged;
  final Duration idleDelay;
  Timer? _timer;
  bool _visible = false;

  bool get visible => _visible;

  void _setVisible(bool next) {
    if (_visible == next) return;
    _visible = next;
    onChanged();
  }

  void wake({required bool focused}) {
    _timer?.cancel();
    _setVisible(focused);
    if (focused) _timer = Timer(idleDelay, () => _setVisible(false));
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
