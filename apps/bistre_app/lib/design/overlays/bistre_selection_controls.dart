import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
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

  static const double _handleHitSize = 32;
  static const double _handleDotSize = 14;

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
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SizedBox(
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
          ),
        ),
      ),
    );
  }

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) {
    return const Offset(_handleHitSize / 2, 4);
  }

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

Widget _bistreContextMenu(
  BuildContext context,
  List<ContextMenuButtonItem> items,
  TextSelectionToolbarAnchors anchors,
) {
  final l10n = BistreLocalizations.of(context);
  if (items.isEmpty) return const SizedBox.shrink();

  String? labelFor(ContextMenuButtonType type) => switch (type) {
    ContextMenuButtonType.cut => l10n.t(L10nKey.shellSelectionCut),
    ContextMenuButtonType.copy => l10n.t(L10nKey.shellSelectionCopy),
    ContextMenuButtonType.paste => l10n.t(L10nKey.shellSelectionPaste),
    ContextMenuButtonType.selectAll => l10n.t(L10nKey.shellSelectionSelectAll),
    _ => null,
  };

  final visible = <(String, VoidCallback)>[];
  for (final item in items) {
    final label = labelFor(item.type);
    final onPressed = item.onPressed;
    if (label != null && onPressed != null) {
      visible.add((label, onPressed));
    }
  }
  if (visible.isEmpty) return const SizedBox.shrink();

  final mq = MediaQuery.of(context);
  final mediaPadding = mq.padding;
  final bottomInset = math.max(mediaPadding.bottom, mq.viewInsets.bottom);
  final maxW = math.max(120.0, mq.size.width - 16.0);
  final maxH = math.max(
    64.0,
    (mq.size.height - mediaPadding.top - bottomInset - 16.0) * 0.6,
  );

  return CustomSingleChildLayout(
    delegate: _ToolbarLayoutDelegate(
      primaryAnchor: anchors.primaryAnchor,
      secondaryAnchor: anchors.secondaryAnchor,
      topInset: mediaPadding.top,
      bottomInset: bottomInset,
    ),
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: 10,
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: BistreSpacing.s8,
          vertical: BistreSpacing.s4,
        ),
        child: ScrollEdgeFade(
          child: SingleChildScrollView(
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
        ),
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
  final double dy;
  final double anchorX;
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
  final double topInset;
  final double bottomInset;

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

  void wake({required bool focused}) {
    _timer?.cancel();
    if (!focused) {
      if (_visible) {
        _visible = false;
        onChanged();
      }
      return;
    }
    if (!_visible) {
      _visible = true;
      onChanged();
    }
    _timer = Timer(idleDelay, () {
      if (!_visible) return;
      _visible = false;
      onChanged();
    });
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}

class QuillSelectionGestureDetectorBuilder
    extends TextSelectionGestureDetectorBuilder {
  QuillSelectionGestureDetectorBuilder({
    required super.delegate,
    required FocusNode Function() focusNode,
  }) : _focusNode = focusNode;

  final FocusNode Function() _focusNode;

  @override
  void onSingleTapUp(TapDragUpDetails details) {
    super.onSingleTapUp(details);
    final node = _focusNode();
    if (!node.hasFocus) node.requestFocus();
  }
}
