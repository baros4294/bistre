import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_haptics.dart';
import '../controls/press_feedback.dart';
import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// One row of a [ContextMenuRegion] menu.
class ContextMenuEntry {
  const ContextMenuEntry({
    required this.label,
    required this.icon,
    required this.onSelected,
    this.destructive = false,
  });

  final String label;
  final BistreUiIcon icon;
  final VoidCallback onSelected;
  final bool destructive;
}

/// Right-click menu for a region (touch keeps the visible action bar instead: a long-press is
/// text selection there).
/// `PlatformContextMenu`. It opens at the pointer, stays inside the window, fades out on
/// close, and dismisses on Escape, an outside tap, or a choice. The entries repeat actions
/// that also exist as visible or hover controls, so nothing is reachable only from here.
class ContextMenuRegion extends StatefulWidget {
  const ContextMenuRegion({
    super.key,
    required this.entries,
    required this.child,
  });

  final List<ContextMenuEntry> entries;
  final Widget child;

  @override
  State<ContextMenuRegion> createState() => _ContextMenuRegionState();
}

class _ContextMenuRegionState extends State<ContextMenuRegion> {
  static const double _menuMinWidth = 220;
  static const double _menuMaxWidth = 320;

  final FolioOverlayController _menu = FolioOverlayController();
  Offset _at = Offset.zero;
  FocusNode? _returnFocus;

  void _open(Offset global) {
    if (widget.entries.isEmpty) return;
    _returnFocus = FocusManager.instance.primaryFocus;
    setState(() => _at = global);
    _menu.show();
  }

  void _dismiss() {
    _menu.hide();
    final prev = _returnFocus;
    _returnFocus = null;
    if (prev != null && prev.canRequestFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (prev.canRequestFocus) prev.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return FolioOverlay(
      controller: _menu,
      overlayBuilder: _buildMenu,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (d) => _open(d.globalPosition),
        child: widget.child,
      ),
    );
  }

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _dismiss,
            onSecondaryTap: _dismiss,
            child: const SizedBox.expand(),
          ),
        ),
        // Window coordinates are physical by nature: the menu opens where the pointer is,
        // measured, so rows can grow with the text and it still stays inside the window.
        CustomSingleChildLayout(
          delegate: _MenuAt(_at),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: _menuMinWidth,
              maxWidth: _menuMaxWidth,
            ),
            child: IntrinsicWidth(
              child: FolioFadeSlide(
                beginOffset: const Offset(0, -0.02),
                fade: false,
                child: BlockSemantics(
                  child: Semantics(
                    scopesRoute: true,
                    explicitChildNodes: true,
                    child: FocusScope(
                      autofocus: true,
                      child: CallbackShortcuts(
                        bindings: <ShortcutActivator, VoidCallback>{
                          const SingleActivator(LogicalKeyboardKey.escape):
                              _dismiss,
                        },
                        child: FolioSurface(
                          tone: FolioTone.elevated,
                          padding: const EdgeInsetsDirectional.all(6),
                          borderRadius: 10,
                          boxShadow: theme.floatingShadow,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final (i, e) in widget.entries.indexed)
                                _MenuRow(
                                  entry: e,
                                  autofocus: i == 0,
                                  onChosen: () {
                                    if (e.destructive) {
                                      BistreHaptics.destructive();
                                    }
                                    _menu.hideNow();
                                    e.onSelected();
                                  },
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Opens the menu at [at], moved inside the window by its measured size.
class _MenuAt extends SingleChildLayoutDelegate {
  const _MenuAt(this.at);

  final Offset at;

  static const double _margin = 8;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(const EdgeInsets.all(_margin));

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    at.dx.clamp(
      _margin,
      math.max(_margin, size.width - childSize.width - _margin),
    ),
    at.dy.clamp(
      _margin,
      math.max(_margin, size.height - childSize.height - _margin),
    ),
  );

  @override
  bool shouldRelayout(_MenuAt oldDelegate) => oldDelegate.at != at;
}

class _MenuRow extends StatefulWidget {
  const _MenuRow({
    required this.entry,
    required this.onChosen,
    required this.autofocus,
  });

  final ContextMenuEntry entry;
  final VoidCallback onChosen;
  final bool autofocus;

  @override
  State<_MenuRow> createState() => _MenuRowState();
}

class _MenuRowState extends State<_MenuRow> {
  bool _lit = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final color = widget.entry.destructive ? theme.statusErr : theme.inkPrimary;
    return Semantics(
      button: true,
      label: widget.entry.label,
      excludeSemantics: true,
      child: FocusableActionDetector(
        autofocus: widget.autofocus,
        onShowHoverHighlight: (v) => setState(() => _lit = v),
        onShowFocusHighlight: (v) => setState(() => _lit = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.arrowDown): NextFocusIntent(),
          SingleActivator(LogicalKeyboardKey.arrowUp): PreviousFocusIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onChosen();
              return null;
            },
          ),
        },
        mouseCursor: SystemMouseCursors.click,
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onChosen,
            child: EaseDecoration(
              decoration: BoxDecoration(
                color: _lit
                    ? theme.hoverTint
                    : theme.hoverTint.withValues(alpha: 0),
                borderRadius: BorderRadius.circular(6),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: minTapTarget),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      BistreIcon(widget.entry.icon, size: 14, color: color),
                      const SizedBox(width: 10),
                      Expanded(
                        child: InkText(
                          widget.entry.label,
                          role: InkTextRole.bodyCompact,
                          color: color,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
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
  }
}
