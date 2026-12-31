import 'package:flutter/widgets.dart';

import '../overlays/overlay_focus_trap.dart' show excludeInertSubtree;
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart' show CriticallyDampedMotionDriver;
import 'folio_presence.dart';

/// Zero-flash surface deck supporting full-surface overlay switches
/// (`FolioSurfaceDeck.overlay`) and lazy state-preserving tab decks
/// (`FolioSurfaceDeck.indexed`).
class FolioSurfaceDeck extends StatefulWidget {
  /// Keeps opaque [base] onstage at `opacity: 1.0` during incoming entrance
  /// (`t: 0 -> 1`), moving it `Offstage` + `TickerMode(false)` only when settled.
  /// On exit, [base] returns onstage immediately before the overlay leaves.
  const FolioSurfaceDeck.overlay({
    super.key,
    required Widget this.base,
    required this.overlayOpen,
    required WidgetBuilder this.overlayBuilder,
    this.excludeBaseSubtree = false,
    this.beginOffset = const Offset(0, 0.015),
    this.enterDuration = BistreMotion.open,
    this.exitDuration = BistreMotion.close,
    this.reduceMotionOverride = false,
    this.onOverlaySettled,
    this.onOverlayDismissed,
  }) : _isOverlay = true,
       index = 0,
       itemCount = 0,
       itemBuilder = null,
       slidePixels = 0.0,
       keepAlive = true,
       clipBehavior = true,
       invalidationKey = null;

  /// Lazy-mounts visited tab slots inside `Offstage` + `TickerMode` with solid
  /// `opacity: 1.0` (zero alpha-drop blink), per-slot offstage widget caching,
  /// and optional RTL-aware micro-slide.
  const FolioSurfaceDeck.indexed({
    super.key,
    required this.index,
    required this.itemCount,
    required IndexedWidgetBuilder this.itemBuilder,
    this.slidePixels = 7.0,
    Duration duration = BistreMotion.arriving,
    this.keepAlive = true,
    this.clipBehavior = true,
    this.reduceMotionOverride = false,
    this.invalidationKey,
  }) : assert(itemCount >= 0),
       _isOverlay = false,
       enterDuration = duration,
       exitDuration = duration,
       base = null,
       overlayOpen = false,
       overlayBuilder = null,
       excludeBaseSubtree = false,
       beginOffset = Offset.zero,
       onOverlaySettled = null,
       onOverlayDismissed = null;

  final bool _isOverlay,
      overlayOpen,
      excludeBaseSubtree,
      keepAlive,
      clipBehavior,
      reduceMotionOverride;
  final Widget? base;
  final WidgetBuilder? overlayBuilder;
  final Offset beginOffset;
  final Duration enterDuration, exitDuration;
  final VoidCallback? onOverlaySettled, onOverlayDismissed;
  final int index, itemCount;
  final IndexedWidgetBuilder? itemBuilder;
  final double slidePixels;
  final Object? invalidationKey;

  Duration get duration => enterDuration;

  @override
  State<FolioSurfaceDeck> createState() => _FolioSurfaceDeckState();
}

class _FolioSurfaceDeckState extends State<FolioSurfaceDeck>
    with SingleTickerProviderStateMixin {
  late bool _settled = widget.overlayOpen;
  CriticallyDampedMotionDriver? _driver;
  final Set<int> _mounted = <int>{};
  final Map<int, Widget> _cachedSlots = <int, Widget>{};
  double _stepSign = 0.0;

  int get _active =>
      widget.itemCount == 0 ? 0 : widget.index.clamp(0, widget.itemCount - 1);

  bool get _baseSnap =>
      BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ) ||
      !TickerMode.valuesOf(context).enabled;

  bool get _indexedSnap =>
      _baseSnap ||
      widget.slidePixels <= 0.0 ||
      widget.duration == Duration.zero;

  @override
  void initState() {
    super.initState();
    if (!widget._isOverlay && widget.itemCount > 0) _mounted.add(_active);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_driver?.isAnimating == true && _indexedSnap) _driver!.snapTo(1.0);
  }

  @override
  void didUpdateWidget(covariant FolioSurfaceDeck old) {
    super.didUpdateWidget(old);
    if (widget._isOverlay) {
      if (widget.overlayOpen != old.overlayOpen) {
        _settled = widget.overlayOpen && _baseSnap;
      }
      return;
    }
    _mounted.removeWhere((i) => i >= widget.itemCount);
    _cachedSlots.removeWhere((i, _) => i >= widget.itemCount);
    if (!widget.keepAlive) {
      _mounted.clear();
      _cachedSlots.clear();
    } else if (widget.invalidationKey != old.invalidationKey) {
      _cachedSlots.clear();
    }
    if (widget.itemCount == 0) return;
    final next = _active;
    _mounted.add(next);
    final prev = old.itemCount == 0
        ? next
        : old.index.clamp(0, old.itemCount - 1);
    if (next == prev) return;
    _stepSign = next > prev ? 1.0 : -1.0;
    if (_indexedSnap) {
      _driver?.snapTo(1.0);
      return;
    }
    final spring = CriticallyDampedMotionDriver.springForDuration(
      widget.duration,
    );
    (_driver ??= CriticallyDampedMotionDriver(
      vsync: this,
      initialValue: 1.0,
      openSpring: spring,
    )).animateTo(1.0, reduced: false, from: 0.0, velocity: 0.0, spring: spring);
  }

  @override
  void dispose() {
    _cachedSlots.clear();
    _mounted.clear();
    _driver?.dispose();
    super.dispose();
  }

  void _onEntered() {
    if (!mounted || !widget.overlayOpen) return;
    if (!_settled) setState(() => _settled = true);
    widget.onOverlaySettled?.call();
  }

  Widget _buildOverlay(BuildContext context) {
    final hideBase = widget.overlayOpen && (_settled || _baseSnap);
    return Stack(
      fit: StackFit.expand,
      children: [
        Offstage(
          offstage: hideBase,
          child: TickerMode(
            enabled: !hideBase,
            child: IgnorePointer(
              ignoring: widget.overlayOpen,
              child: excludeInertSubtree(
                excluding: widget.overlayOpen || widget.excludeBaseSubtree,
                child: widget.base!,
              ),
            ),
          ),
        ),
        FolioPresence(
          visible: widget.overlayOpen,
          animateEntrance: !_settled,
          enterDuration: widget.enterDuration,
          exitDuration: widget.exitDuration,
          beginOffset: widget.beginOffset,
          reduceMotionOverride: widget.reduceMotionOverride,
          onEntered: _onEntered,
          onExitComplete: widget.onOverlayDismissed,
          child: widget.overlayOpen ? widget.overlayBuilder!(context) : null,
        ),
      ],
    );
  }

  Widget _buildTabBody(
    BuildContext context,
    int i,
    bool active,
    double rtl,
    double slidePx,
  ) {
    final Widget child;
    if (active || !_cachedSlots.containsKey(i)) {
      child = widget.itemBuilder!(context, i);
      if (widget.keepAlive) _cachedSlots[i] = child;
    } else {
      child = _cachedSlots[i]!;
    }
    final drv = _driver;
    return AnimatedBuilder(
      animation: active && drv != null
          ? drv.animation
          : kAlwaysCompleteAnimation,
      child: child,
      builder: (_, c) {
        final dx = !active || drv == null || slidePx <= 0.0 || _stepSign == 0.0
            ? 0.0
            : _stepSign * rtl * slidePx * (1.0 - drv.value);
        return Transform.translate(offset: Offset(dx, 0), child: c);
      },
    );
  }

  Widget _buildIndexed(BuildContext context) {
    if (widget.itemCount == 0) return const SizedBox.shrink();
    final active = _active;
    final rtl = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    final slidePx = _indexedSnap ? 0.0 : widget.slidePixels;
    final slots = Stack(
      fit: StackFit.passthrough,
      children: [
        for (var i = 0; i < widget.itemCount; i++)
          if (_mounted.contains(i))
            KeyedSubtree(
              key: ValueKey<int>(i),
              child: Offstage(
                offstage: i != active,
                child: TickerMode(
                  enabled: i == active,
                  child: excludeInertSubtree(
                    excluding: i != active,
                    child: _buildTabBody(context, i, i == active, rtl, slidePx),
                  ),
                ),
              ),
            ),
      ],
    );
    return widget.clipBehavior ? ClipRect(child: slots) : slots;
  }

  @override
  Widget build(BuildContext context) =>
      widget._isOverlay ? _buildOverlay(context) : _buildIndexed(context);
}
