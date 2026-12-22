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
      child: SizedBox(
        width: _handleHitSize,
        height: _handleHitSize,
        child: (const EdgeInsets.only(top: 4))
            .pad(
              SizedBox(
                width: _handleDotSize,
                height: _handleDotSize,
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
  EditableTextState editableTextState,
) {
  final fieldContext = editableTextState.context;
  final pasteHandler = Actions.maybeFind<PasteTextIntent>(fieldContext);
  if (pasteHandler == null) {
    return _bistreContextMenu(
      context,
      editableTextState.contextMenuButtonItems,
      editableTextState.contextMenuAnchors,
    );
  }
  void paste() {
    editableTextState.hideToolbar();
    Actions.invoke(
      fieldContext,
      const PasteTextIntent(SelectionChangedCause.toolbar),
    );
  }

  final items = <ContextMenuButtonItem>[
    for (final item in editableTextState.contextMenuButtonItems)
      if (item.type != ContextMenuButtonType.paste) item,
  ];
  final selectAll = items.indexWhere(
    (i) => i.type == ContextMenuButtonType.selectAll,
  );
  items.insert(
    selectAll < 0 ? items.length : selectAll,
    ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: paste),
  );
  return _bistreContextMenu(
    context,
    items,
    editableTextState.contextMenuAnchors,
  );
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

  final mediaPadding = MediaQuery.paddingOf(context);
  final size = MediaQuery.sizeOf(context);
  final insetBottom = MediaQuery.viewInsetsOf(context).bottom;
  final bottomInset = math.max(mediaPadding.bottom, insetBottom);
  final maxW = math.max(120.0, size.width - 16.0);
  final maxH = math.max(
    64.0,
    (size.height - mediaPadding.top - bottomInset - 16.0) * 0.6,
  );

  return CustomSingleChildLayout(
    delegate: _ToolbarLayoutDelegate(
      primaryAnchor: anchors.primaryAnchor,
      secondaryAnchor: anchors.secondaryAnchor,
      topInset: mediaPadding.top,
      bottomInset: bottomInset,
    ),
    child: FolioSurface(
      tone: FolioTone.elevated,
      borderRadius: 10,
      padding: BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s4),
      child: ScrollEdgeFade.singleChild(
        child: Wrap(
          spacing: BistreSpacing.s4,
          runSpacing: BistreSpacing.s4,
          children: [
            for (final (label, onPressed) in visible)
              EngravedButton(label: label, compact: true, onPressed: onPressed),
          ],
        ),
      ),
    ).constrain(maxWidth: maxW, maxHeight: maxH),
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
  const edgeMargin = 8.0;
  const aboveGap = 16.0;
  // Clears the 32 px handle hit box so touch drags are never intercepted by the menu.
  const belowHandleClearance = 36.0;

  final maxDx = (viewportSize.width - toolbarSize.width - edgeMargin).clamp(
    edgeMargin,
    double.infinity,
  );
  final minDy = topInset + edgeMargin;
  final maxDy =
      (viewportSize.height - bottomInset - toolbarSize.height - edgeMargin)
          .clamp(minDy, double.infinity);

  final aboveDy = primaryAnchor.dy - toolbarSize.height - aboveGap;
  final double dy, anchorX;
  if (aboveDy >= minDy && aboveDy <= maxDy) {
    dy = aboveDy;
    anchorX = primaryAnchor.dx;
  } else {
    final bottomAnchor = secondaryAnchor ?? primaryAnchor;
    final belowDy = bottomAnchor.dy + belowHandleClearance;
    if (belowDy <= maxDy) {
      dy = belowDy.clamp(minDy, maxDy);
      anchorX = bottomAnchor.dx;
    } else {
      dy = minDy;
      anchorX = primaryAnchor.dx;
    }
  }
  final dx = (anchorX - toolbarSize.width / 2).clamp(edgeMargin, maxDx);
  return Offset(dx, dy);
}

class _ToolbarLayoutDelegate extends SingleChildLayoutDelegate {
  const _ToolbarLayoutDelegate({
    required this.primaryAnchor,
    required this.secondaryAnchor,
    required this.topInset,
    required this.bottomInset,
  });

  final Offset primaryAnchor;
  final Offset? secondaryAnchor;
  final double topInset, bottomInset;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(const EdgeInsets.all(8));

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      computeBistreSelectionToolbarOffset(
        viewportSize: size,
        toolbarSize: childSize,
        primaryAnchor: primaryAnchor,
        secondaryAnchor: secondaryAnchor,
        topInset: topInset,
        bottomInset: bottomInset,
      );

  @override
  bool shouldRelayout(_ToolbarLayoutDelegate oldDelegate) =>
      oldDelegate.primaryAnchor != primaryAnchor ||
      oldDelegate.secondaryAnchor != secondaryAnchor ||
      oldDelegate.topInset != topInset ||
      oldDelegate.bottomInset != bottomInset;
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
    if (!focused) return;
    _timer = Timer(idleDelay, () => _setVisible(false));
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
