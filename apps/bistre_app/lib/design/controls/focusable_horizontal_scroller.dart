import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/scroll_edge_fade.dart';
import '../theme/bistre_theme.dart';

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
  static const Map<ShortcutActivator, Intent> _shortcuts =
      <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.arrowLeft): _HScrollIntent(-1),
        SingleActivator(LogicalKeyboardKey.arrowRight): _HScrollIntent(1),
        SingleActivator(LogicalKeyboardKey.home): _HScrollIntent(
          double.negativeInfinity,
        ),
        SingleActivator(LogicalKeyboardKey.end): _HScrollIntent(
          double.infinity,
        ),
      };

  ScrollController? _owned;
  late final FocusNode _focusNode = FocusNode(
    canRequestFocus: false,
    debugLabel: 'FocusableHorizontalScroller',
  );
  bool _canScroll = false;
  bool _focused = false;
  bool _scheduled = false;

  ScrollController get _ctrl => widget.controller ?? _owned!;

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
    }
    _scheduleSync();
  }

  @override
  void dispose() {
    _focusNode.dispose();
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
    _focusNode.canRequestFocus = next;
    if (!next && _focusNode.hasFocus) _focusNode.unfocus();
    setState(() {
      _canScroll = next;
      if (!next) _focused = false;
    });
  }

  bool _onMetrics(ScrollMetrics m) {
    if (m.axis == Axis.horizontal && (m.maxScrollExtent > 0.5) != _canScroll) {
      _scheduleSync();
    }
    return false;
  }

  void _scroll(double delta) {
    if (!_ctrl.hasClients) return;
    final pos = _ctrl.position;
    if (pos.maxScrollExtent <= 0.5) return;
    final step = (pos.viewportDimension * 0.25).clamp(48.0, 160.0);
    final sign = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    final target = delta.isInfinite
        ? (delta.isNegative ? pos.minScrollExtent : pos.maxScrollExtent)
        : (pos.pixels + delta * sign * step).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
    if ((target - pos.pixels).abs() < 0.5) return;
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
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    Widget scrollView = NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
        child: SingleChildScrollView(
          controller: _ctrl,
          scrollDirection: Axis.horizontal,
          padding: widget.padding,
          child: widget.child,
        ),
      ),
    );
    if (widget.fadeColor != null) {
      scrollView = ScrollEdgeFade(
        axis: Axis.horizontal,
        fadeColor: widget.fadeColor,
        child: RawScrollbar(
          controller: _ctrl,
          thumbColor: theme.inkMuted.withValues(alpha: 0.28),
          radius: const Radius.circular(999),
          thickness: 4,
          scrollbarOrientation: ScrollbarOrientation.bottom,
          child: scrollView,
        ),
      );
    }
    return Semantics(
      label: widget.semanticsLabel,
      focusable: _canScroll,
      child: FocusableActionDetector(
        enabled: _canScroll,
        focusNode: _focusNode,
        onShowFocusHighlight: (v) {
          if (_focused != v) setState(() => _focused = v);
        },
        shortcuts: _shortcuts,
        actions: <Type, Action<Intent>>{
          _HScrollIntent: CallbackAction<_HScrollIntent>(
            onInvoke: (i) {
              _scroll(i.delta);
              return null;
            },
          ),
        },
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: _focused && _canScroll
              ? BoxDecoration(
                  borderRadius: widget.borderRadius,
                  border: Border.all(color: theme.accentBrass, width: 2),
                )
              : const BoxDecoration(),
          child: scrollView,
        ),
      ),
    );
  }
}
