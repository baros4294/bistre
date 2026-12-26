import 'package:flutter/widgets.dart';

/// Inherited scope exposing the enclosing composer sheet's [GlobalKey] so popovers
/// triggered from any toolbar row inside `FolioComposer` can anchor vertically above
/// the composer's top edge without covering the draft input or model switcher.
class ComposerPopoverAnchorScope extends InheritedWidget {
  const ComposerPopoverAnchorScope({
    super.key,
    required this.sheetKey,
    required super.child,
  });

  /// Key attached to the outer composer sheet widget.
  final GlobalKey sheetKey;

  /// Returns the mounted [BuildContext] of the enclosing composer sheet, or `null`
  /// when outside a [ComposerPopoverAnchorScope] or before the sheet mounts.
  static BuildContext? maybeOf(BuildContext context) {
    final scope = context
        .getInheritedWidgetOfExactType<ComposerPopoverAnchorScope>();
    final ctx = scope?.sheetKey.currentContext;
    return ctx != null && ctx.mounted ? ctx : null;
  }

  @override
  bool updateShouldNotify(ComposerPopoverAnchorScope oldWidget) =>
      sheetKey != oldWidget.sheetKey;
}
