import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Duration a search-revealed settings row stays highlighted before clearing.
const Duration kSettingsHighlightDuration = Duration(seconds: 2);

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
  ScrollController? Function()? _scrollProvider;

  String? _highlightedAnchorKey;
  int _highlightEpoch = 0;
  String? _liveAnnouncement;
  Timer? _clearTimer;
  int _lastHandledSeq = -1;

  String? get highlightedAnchorKey => _highlightedAnchorKey;
  int get highlightEpoch => _highlightEpoch;
  bool get reduceMotionOverride => widget.reduceMotionOverride;

  bool isHighlighted(String anchorKey) => _highlightedAnchorKey == anchorKey;

  void registerAnchor(String key, GlobalKey globalKey) {
    _anchors[key] = globalKey;
  }

  void unregisterAnchor(String key, GlobalKey globalKey) {
    if (identical(_anchors[key], globalKey)) {
      _anchors.remove(key);
    }
  }

  void registerScrollController(ScrollController? Function() provider) {
    _scrollProvider = provider;
  }

  void unregisterScrollController(ScrollController? Function() provider) {
    if (identical(_scrollProvider, provider)) {
      _scrollProvider = null;
    }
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
    _clearTimer = null;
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
    final announcement = widget.announcementForAnchor?.call(anchorKey);
    setState(() {
      _highlightedAnchorKey = anchorKey;
      _highlightEpoch++;
      _liveAnnouncement = announcement;
    });
    _clearTimer = Timer(kSettingsHighlightDuration, _clearHighlight);
  }

  void _clearHighlight() {
    _clearTimer?.cancel();
    _clearTimer = null;
    if (_highlightedAnchorKey == null && _liveAnnouncement == null) return;
    if (!mounted) return;
    setState(() {
      _highlightedAnchorKey = null;
      _liveAnnouncement = null;
    });
    widget.onHighlightCleared?.call();
  }

  @override
  Widget build(BuildContext context) {
    final announcement = _liveAnnouncement;
    return _SettingsAnchorInherited(
      state: this,
      highlightedAnchorKey: _highlightedAnchorKey,
      highlightEpoch: _highlightEpoch,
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
    required this.highlightedAnchorKey,
    required this.highlightEpoch,
    required this.reduceMotionOverride,
    required super.child,
  });

  final SettingsAnchorScopeState state;
  final String? highlightedAnchorKey;
  final int highlightEpoch;
  final bool reduceMotionOverride;

  @override
  bool updateShouldNotify(covariant _SettingsAnchorInherited oldWidget) =>
      oldWidget.highlightedAnchorKey != highlightedAnchorKey ||
      oldWidget.highlightEpoch != highlightEpoch ||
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

/// Shared anchor wrapper for `BistreSettingsSection` and `BistreSettingRow` that registers
/// a `GlobalKey` with the nearest [SettingsAnchorScope] and paints a transient warm brass
/// highlight pulse on arrival (or a static accent outline when reduced motion is enabled).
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
  late final AnimationController _pulseCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
  );
  SettingsAnchorScopeState? _scope;
  int _lastPulseEpoch = -1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextScope = SettingsAnchorScope.maybeOf(context);
    if (!identical(_scope, nextScope)) {
      _scope?.unregisterAnchor(widget.anchorKey, _targetKey);
      _scope = nextScope;
      _scope?.registerAnchor(widget.anchorKey, _targetKey);
    }
    _syncHighlightAnimation();
  }

  @override
  void didUpdateWidget(covariant BistreSettingAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.anchorKey != widget.anchorKey) {
      _scope?.unregisterAnchor(oldWidget.anchorKey, _targetKey);
      _scope?.registerAnchor(widget.anchorKey, _targetKey);
    }
    _syncHighlightAnimation();
  }

  void _syncHighlightAnimation() {
    final scope = _scope;
    final active = scope != null && scope.isHighlighted(widget.anchorKey);
    if (!active) {
      if (_pulseCtrl.isAnimating || _pulseCtrl.value != 0.0) {
        _pulseCtrl.stop();
        _pulseCtrl.value = 0.0;
      }
      return;
    }
    final reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: scope.reduceMotionOverride,
    );
    if (reduceMotion) {
      _pulseCtrl.stop();
      _pulseCtrl.value = 1.0;
      return;
    }
    if (scope.highlightEpoch != _lastPulseEpoch) {
      _lastPulseEpoch = scope.highlightEpoch;
      _pulseCtrl.value = 0.0;
      unawaited(_pulseCtrl.forward());
    }
  }

  @override
  void dispose() {
    _scope?.unregisterAnchor(widget.anchorKey, _targetKey);
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = SettingsAnchorScope.maybeOf(context);
    final active = scope != null && scope.isHighlighted(widget.anchorKey);
    final theme = BistreTheme.of(context);
    final reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: scope?.reduceMotionOverride ?? false,
    );

    if (!active) {
      return KeyedSubtree(key: _targetKey, child: widget.child);
    }

    if (reduceMotion) {
      return KeyedSubtree(
        key: _targetKey,
        child: DecoratedBox(
          key: ValueKey<String>('setting_highlight_static_${widget.anchorKey}'),
          decoration: BoxDecoration(
            color: theme.accentBrass.withValues(
              alpha: theme.isDark ? 0.16 : 0.11,
            ),
            borderRadius: widget.borderRadius,
            border: Border.all(color: theme.accentBrass, width: 1.5),
          ),
          child: widget.child,
        ),
      );
    }

    return KeyedSubtree(
      key: _targetKey,
      child: AnimatedBuilder(
        animation: _pulseCtrl,
        child: widget.child,
        builder: (context, child) {
          final t = _pulseCtrl.value;
          // Brief brass pulse peak then settle into a warm brass tint.
          final peak = math.sin(t * math.pi);
          final baseAlpha = theme.isDark ? 0.18 : 0.14;
          final alpha = (baseAlpha + peak * 0.12).clamp(0.0, 0.35);
          return DecoratedBox(
            key: ValueKey<String>(
              'setting_highlight_pulse_${widget.anchorKey}',
            ),
            decoration: BoxDecoration(
              color: theme.accentBrass.withValues(alpha: alpha),
              borderRadius: widget.borderRadius,
              border: BorderDirectional(
                start: BorderSide(color: theme.accentBrass, width: 2.5),
              ),
            ),
            child: child,
          );
        },
      ),
    );
  }
}
