import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Duration a search-revealed settings row stays highlighted before clearing.
const Duration kSettingsHighlightDuration = Duration(seconds: 2);

typedef _HighlightState = ({String? key, int epoch});

/// Inherited coordinator for settings search anchoring, lazy-sliver scrolling,
/// transient brass row highlighting, and screen-reader live-region announcements.
class SettingsAnchorScope extends StatefulWidget {
  const SettingsAnchorScope({
    super.key,
    required this.pendingAnchorKey,
    required this.navigationSeq,
    required this.reduceMotionOverride,
    required this.onAnchorConsumed,
    required this.child,
    this.onHighlightCleared,
    this.announcementForAnchor,
  });

  final String? pendingAnchorKey;
  final int navigationSeq;
  final bool reduceMotionOverride;
  final VoidCallback onAnchorConsumed;
  final VoidCallback? onHighlightCleared;
  final String? Function(String anchorKey)? announcementForAnchor;
  final Widget child;

  static SettingsAnchorScopeState? maybeOf(
    BuildContext context, {
    bool listen = true,
  }) => listen
      ? context
            .dependOnInheritedWidgetOfExactType<_SettingsAnchorInherited>()
            ?.state
      : context
            .getInheritedWidgetOfExactType<_SettingsAnchorInherited>()
            ?.state;

  @override
  State<SettingsAnchorScope> createState() => SettingsAnchorScopeState();
}

class SettingsAnchorScopeState extends State<SettingsAnchorScope> {
  final Map<String, GlobalKey> _anchors = <String, GlobalKey>{};
  final ValueNotifier<_HighlightState> _highlight =
      ValueNotifier<_HighlightState>((key: null, epoch: 0));
  ScrollController? Function()? _scrollProvider;
  String? _liveAnnouncement;
  Timer? _clearTimer;
  int _lastHandledSeq = -1;

  String? get highlightedAnchorKey => _highlight.value.key;
  int get highlightEpoch => _highlight.value.epoch;
  bool get reduceMotionOverride => widget.reduceMotionOverride;

  bool isHighlighted(String anchorKey) => _highlight.value.key == anchorKey;

  void registerAnchor(String key, GlobalKey globalKey) =>
      _anchors[key] = globalKey;

  void unregisterAnchor(String key, GlobalKey globalKey) {
    if (identical(_anchors[key], globalKey)) _anchors.remove(key);
  }

  void registerScrollController(ScrollController? Function() provider) =>
      _scrollProvider = provider;

  void unregisterScrollController(ScrollController? Function() provider) {
    if (identical(_scrollProvider, provider)) _scrollProvider = null;
  }

  @override
  void initState() {
    super.initState();
    _maybeScheduleReveal();
  }

  @override
  void didUpdateWidget(covariant SettingsAnchorScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeScheduleReveal();
  }

  @override
  void dispose() {
    _clearTimer?.cancel();
    _highlight.dispose();
    _anchors.clear();
    _scrollProvider = null;
    super.dispose();
  }

  void _maybeScheduleReveal() {
    final target = widget.pendingAnchorKey;
    if (target == null || target.isEmpty) return;
    if (widget.navigationSeq == _lastHandledSeq) return;
    _lastHandledSeq = widget.navigationSeq;
    _scrollToAnchor(
      target,
      seq: widget.navigationSeq,
      attempt: 0,
      wrappedFromTop: false,
    );
  }

  void _scrollToAnchor(
    String anchorKey, {
    required int seq,
    required int attempt,
    required bool wrappedFromTop,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.navigationSeq != seq) return;
      final ctx = _anchors[anchorKey]?.currentContext;
      if (ctx != null) {
        if (_isInsideCollapsedSliver(ctx) && attempt < 24) {
          _scrollToAnchor(
            anchorKey,
            seq: seq,
            attempt: attempt + 1,
            wrappedFromTop: wrappedFromTop,
          );
          return;
        }
        final reduceMotion = BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        );
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            duration: reduceMotion ? Duration.zero : BistreMotion.travelling,
            alignment: 0.15,
          ),
        );
        widget.onAnchorConsumed();
        _activateHighlight(anchorKey);
        return;
      }
      if (attempt >= 24) {
        widget.onAnchorConsumed();
        return;
      }
      var nextWrapped = wrappedFromTop;
      final sc = _scrollProvider?.call();
      if (sc != null && sc.hasClients) {
        final pos = sc.position;
        final step = math.max(pos.viewportDimension * 0.85, 500.0);
        if (pos.pixels < pos.maxScrollExtent - 1.0) {
          sc.jumpTo(math.min(pos.pixels + step, pos.maxScrollExtent));
        } else if (!wrappedFromTop && pos.maxScrollExtent > 0) {
          sc.jumpTo(0.0);
          nextWrapped = true;
        }
      }
      _scrollToAnchor(
        anchorKey,
        seq: seq,
        attempt: attempt + 1,
        wrappedFromTop: nextWrapped,
      );
    });
  }

  static bool _isInsideCollapsedSliver(BuildContext ctx) {
    RenderObject? node = ctx.findRenderObject();
    while (node != null && node is! RenderViewportBase) {
      if (node is RenderSliver && (node.geometry?.scrollExtent ?? 0.0) <= 0.0) {
        return true;
      }
      node = node.parent;
    }
    return false;
  }

  void _activateHighlight(String anchorKey) {
    _clearTimer?.cancel();
    _highlight.value = (key: anchorKey, epoch: _highlight.value.epoch + 1);
    final announcement = widget.announcementForAnchor?.call(anchorKey);
    if (announcement != _liveAnnouncement && mounted) {
      setState(() => _liveAnnouncement = announcement);
    }
    _clearTimer = Timer(kSettingsHighlightDuration, _clearHighlight);
  }

  void _clearHighlight() {
    _clearTimer?.cancel();
    _clearTimer = null;
    if (_highlight.value.key == null && _liveAnnouncement == null) return;
    if (!mounted) return;
    _highlight.value = (key: null, epoch: _highlight.value.epoch);
    if (_liveAnnouncement != null) setState(() => _liveAnnouncement = null);
    widget.onHighlightCleared?.call();
  }

  @override
  Widget build(BuildContext context) {
    final announcement = _liveAnnouncement;
    return _SettingsAnchorInherited(
      state: this,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _clearHighlight(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (announcement != null && announcement.isNotEmpty)
              PositionedDirectional(
                start: 0,
                top: 0,
                width: 1,
                height: 1,
                child: IgnorePointer(
                  child: Semantics(
                    liveRegion: true,
                    label: announcement,
                    child: const SizedBox.shrink(),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SettingsAnchorInherited extends InheritedWidget {
  const _SettingsAnchorInherited({
    required this.state,
    required this.reduceMotionOverride,
    required super.child,
  });

  final SettingsAnchorScopeState state;
  final bool reduceMotionOverride;

  @override
  bool updateShouldNotify(covariant _SettingsAnchorInherited oldWidget) =>
      oldWidget.state != state ||
      oldWidget.reduceMotionOverride != reduceMotionOverride;
}

/// Registers [controller] with the nearest [SettingsAnchorScope] for lazy-sliver scrolling.
class SettingsScrollAnchorHost extends StatefulWidget {
  const SettingsScrollAnchorHost({
    super.key,
    required this.controller,
    required this.child,
  });

  final ScrollController controller;
  final Widget child;

  @override
  State<SettingsScrollAnchorHost> createState() =>
      _SettingsScrollAnchorHostState();
}

class _SettingsScrollAnchorHostState extends State<SettingsScrollAnchorHost> {
  SettingsAnchorScopeState? _scope;

  ScrollController? _provider() => widget.controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = SettingsAnchorScope.maybeOf(context, listen: false);
    if (!identical(_scope, next)) {
      _scope?.unregisterScrollController(_provider);
      _scope = next;
      _scope?.registerScrollController(_provider);
    }
  }

  @override
  void dispose() {
    _scope?.unregisterScrollController(_provider);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Anchor wrapper for `BistreSettingsSection` and `BistreSettingRow` with a narrow
/// highlight subscription (zero whole-tree rebuilds) and foreground highlight (zero shift).
class BistreSettingAnchor extends StatefulWidget {
  const BistreSettingAnchor({
    super.key,
    required this.anchorKey,
    required this.child,
    this.borderRadius,
  });

  final String anchorKey;
  final Widget child;
  final BorderRadius? borderRadius;

  @override
  State<BistreSettingAnchor> createState() => _BistreSettingAnchorState();
}

class _BistreSettingAnchorState extends State<BistreSettingAnchor>
    with SingleTickerProviderStateMixin {
  final GlobalKey _targetKey = GlobalKey();
  AnimationController? _pulseCtrl;
  SettingsAnchorScopeState? _scope;
  bool _active = false;
  int _lastPulseEpoch = -1;

  void _attachScope(SettingsAnchorScopeState? next) {
    if (identical(_scope, next)) return;
    _scope?._highlight.removeListener(_onHighlightChanged);
    _scope?.unregisterAnchor(widget.anchorKey, _targetKey);
    _scope = next;
    _scope?.registerAnchor(widget.anchorKey, _targetKey);
    _scope?._highlight.addListener(_onHighlightChanged);
  }

  void _onHighlightChanged() {
    if (!mounted) return;
    final scope = _scope;
    final nextActive = scope != null && scope.isHighlighted(widget.anchorKey);
    if (nextActive == _active &&
        (!nextActive || scope.highlightEpoch == _lastPulseEpoch)) {
      return;
    }
    setState(() => _active = nextActive);
    _syncHighlightAnimation();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attachScope(SettingsAnchorScope.maybeOf(context));
    _active = _scope?.isHighlighted(widget.anchorKey) ?? false;
    _syncHighlightAnimation();
  }

  @override
  void didUpdateWidget(covariant BistreSettingAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.anchorKey != widget.anchorKey) {
      _scope?.unregisterAnchor(oldWidget.anchorKey, _targetKey);
      _scope?.registerAnchor(widget.anchorKey, _targetKey);
    }
    _active = _scope?.isHighlighted(widget.anchorKey) ?? false;
    _syncHighlightAnimation();
  }

  void _syncHighlightAnimation() {
    final scope = _scope;
    final ctrl = _pulseCtrl;
    if (!_active || scope == null) {
      if (ctrl != null && (ctrl.isAnimating || ctrl.value != 0.0)) {
        ctrl
          ..stop()
          ..value = 0.0;
      }
      return;
    }
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: scope.reduceMotionOverride,
    )) {
      if (ctrl != null) {
        ctrl
          ..stop()
          ..value = 1.0;
      }
      return;
    }
    if (scope.highlightEpoch != _lastPulseEpoch) {
      _lastPulseEpoch = scope.highlightEpoch;
      final activeCtrl = _pulseCtrl ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 650),
      );
      activeCtrl.value = 0.0;
      unawaited(activeCtrl.forward());
    }
  }

  @override
  void dispose() {
    _scope?._highlight.removeListener(_onHighlightChanged);
    _scope?.unregisterAnchor(widget.anchorKey, _targetKey);
    _pulseCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return KeyedSubtree(key: _targetKey, child: widget.child);
    final theme = BistreTheme.of(context);
    final reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: _scope?.reduceMotionOverride ?? false,
    );
    Widget overlay(
      String kind,
      double fillAlpha,
      double borderAlpha,
      Widget? child,
    ) => DecoratedBox(
      key: ValueKey('setting_highlight_${kind}_${widget.anchorKey}'),
      position: DecorationPosition.foreground,
      decoration: bistreBox(
        color: theme.accentBrass.withValues(alpha: fillAlpha),
        radius: widget.borderRadius,
        borderColor: theme.accentBrass.withValues(alpha: borderAlpha),
        borderWidth: 1.5,
      ),
      child: child,
    );
    final pulse = _pulseCtrl;
    return KeyedSubtree(
      key: _targetKey,
      child: reduceMotion || pulse == null
          ? overlay('static', theme.isDark ? 0.16 : 0.11, 1.0, widget.child)
          : AnimatedBuilder(
              animation: pulse,
              child: widget.child,
              builder: (_, child) {
                final peak = math.sin(pulse.value * math.pi);
                final baseAlpha = theme.isDark ? 0.18 : 0.14;
                return overlay(
                  'pulse',
                  (baseAlpha + peak * 0.12).clamp(0.0, 0.35),
                  (0.45 + peak * 0.45).clamp(0.0, 1.0),
                  child,
                );
              },
            ),
    );
  }
}
