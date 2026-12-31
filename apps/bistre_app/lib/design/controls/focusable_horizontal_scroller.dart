import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/scroll_edge_fade.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'bistre_scrollbar.dart';

final class _HScrollIntent extends Intent {
  const _HScrollIntent(this.delta);
  final double delta;
}

/// Pure-Widgets keyboard-focusable horizontal scroll container.
/// Becomes a Tab stop only when content overflows horizontally, handles
/// Left/Right/Home/End scrolling with reduced-motion and RTL awareness, and
/// draws a keyboard-only 2 px `accentBrass` focus ring without layout shift.
class FocusableHorizontalScroller extends StatefulWidget {
  const FocusableHorizontalScroller({
    super.key,
    required this.child,
    this.controller,
    this.padding,
    this.borderRadius,
    this.semanticsLabel,
    this.fadeColor,
  });

  final Widget child;
  final ScrollController? controller;
  final EdgeInsetsGeometry? padding;
  final BorderRadius? borderRadius;
  final String? semanticsLabel;
  final Color? fadeColor;

  @override
  State<FocusableHorizontalScroller> createState() =>
      _FocusableHorizontalScrollerState();
}

class _FocusableHorizontalScrollerState
    extends State<FocusableHorizontalScroller> {
  static const Map<ShortcutActivator, Intent> _shortcuts = {
    SingleActivator(LogicalKeyboardKey.arrowLeft): _HScrollIntent(-1),
    SingleActivator(LogicalKeyboardKey.arrowRight): _HScrollIntent(1),
    SingleActivator(LogicalKeyboardKey.home): _HScrollIntent(
      double.negativeInfinity,
    ),
    SingleActivator(LogicalKeyboardKey.end): _HScrollIntent(double.infinity),
  };

  final GlobalKey _scrollViewKey = GlobalKey();
  ScrollController? _owned;
  FocusNode? _focusNode;
  Map<Type, Action<Intent>>? _actions;
  bool _canScroll = false,
      _everOverflowed = false,
      _focused = false,
      _hovered = false,
      _scheduled = false;

  ScrollController get _ctrl => widget.controller ?? _owned!;

  FocusNode _ensureFocusNode() => _focusNode ??= FocusNode(
    canRequestFocus: _canScroll,
    debugLabel: 'FocusableHorizontalScroller',
  );

  Map<Type, Action<Intent>> _ensureActions() => _actions ??= {
    _HScrollIntent: CallbackAction<_HScrollIntent>(
      onInvoke: (i) => _scroll(i.delta),
    ),
  };

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) _owned = ScrollController();
    _scheduleSync();
  }

  @override
  void didUpdateWidget(covariant FocusableHorizontalScroller oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (widget.controller == null) {
        _owned ??= ScrollController();
      } else {
        _owned?.dispose();
        _owned = null;
      }
      _scheduleSync();
    }
  }

  @override
  void dispose() {
    _focusNode?.dispose();
    _owned?.dispose();
    super.dispose();
  }

  void _scheduleSync() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted && _ctrl.hasClients) {
        _setCanScroll(_ctrl.position.maxScrollExtent > 0.5);
      }
    });
  }

  void _setCanScroll(bool next) {
    if (next == _canScroll) return;
    final node = _focusNode;
    if (node != null) {
      node.canRequestFocus = next;
      if (!next && node.hasFocus) node.unfocus();
    }
    setState(() {
      _canScroll = next;
      if (next) _everOverflowed = true;
      if (!next) _focused = false;
    });
  }

  bool _onMetrics(ScrollMetrics m) {
    if (m.axis == Axis.horizontal && (m.maxScrollExtent > 0.5) != _canScroll) {
      _scheduleSync();
    }
    return false;
  }

  Null _scroll(double delta) {
    if (!_ctrl.hasClients) return null;
    final pos = _ctrl.position;
    if (pos.maxScrollExtent <= 0.5) return null;
    final step = (pos.viewportDimension * 0.25).clamp(48.0, 160.0);
    final sign = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    final target = delta.isInfinite
        ? (delta.isNegative ? pos.minScrollExtent : pos.maxScrollExtent)
        : (pos.pixels + delta * sign * step).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
    if ((target - pos.pixels).abs() < 0.5) return null;
    if (BistreMotion.shouldReduceMotion(context)) {
      _ctrl.jumpTo(target);
    } else {
      unawaited(
        _ctrl.animateTo(
          target,
          duration: BistreMotion.travelling,
          curve: Curves.easeOutCubic,
        ),
      );
    }
    return null;
  }

  static const EdgeInsetsDirectional _kScrollbarClearance =
      EdgeInsetsDirectional.only(bottom: 8.0);

  @override
  Widget build(BuildContext context) {
    final hasFadeScrollbar = _everOverflowed && widget.fadeColor != null;
    final reserveBottom = _canScroll && hasFadeScrollbar;
    final effectivePadding = reserveBottom
        ? (widget.padding == null
              ? _kScrollbarClearance
              : widget.padding!.add(_kScrollbarClearance))
        : widget.padding;
    Widget scrollView = NotificationListener<ScrollMetricsNotification>(
      key: _scrollViewKey,
      onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
        child: SingleChildScrollView(
          controller: _ctrl,
          scrollDirection: Axis.horizontal,
          padding: effectivePadding,
          child: widget.child,
        ),
      ),
    );
    if (hasFadeScrollbar) {
      final highContrast = BistreTheme.of(context).reducedEffects;
      final faded = ScrollEdgeFade(
        axis: Axis.horizontal,
        fadeColor: widget.fadeColor,
        controller: _ctrl,
        child: BistreScrollbar(
          controller: _ctrl,
          thumbVisibility: highContrast ? _canScroll : (_hovered || _focused),
          hovered: _hovered,
          scrollbarOrientation: ScrollbarOrientation.bottom,
          child: scrollView,
        ),
      );
      scrollView = MouseRegion(
        opaque: false,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: widget.borderRadius != null
            ? ClipRRect(borderRadius: widget.borderRadius!, child: faded)
            : faded,
      );
    }
    if (!_everOverflowed) {
      return widget.semanticsLabel != null
          ? Semantics(label: widget.semanticsLabel, child: scrollView)
          : scrollView;
    }
    return Semantics(
      label: widget.semanticsLabel,
      focusable: _canScroll,
      child: FocusableActionDetector(
        enabled: _canScroll,
        focusNode: _ensureFocusNode(),
        onShowFocusHighlight: (v) {
          if (_focused != v) setState(() => _focused = v);
        },
        shortcuts: _shortcuts,
        actions: _ensureActions(),
        child: BistreFocusWithinRing(
          hasFocusWithin: _focused && _canScroll,
          borderRadius: widget.borderRadius ?? BistreRadius.chip,
          child: scrollView,
        ),
      ),
    );
  }
}
