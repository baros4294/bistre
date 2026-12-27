import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Centered bottom floating notification pill (`• <plain sentence> [Action] [+20s] ×`)
/// anchored cleanly above the composer dock with GPU-composited Slide + Fade entrance/exit,
/// hover/focus/accessible-navigation pause, `liveRegion` semantics, and accessible controls.
class FolioToastBanner extends StatefulWidget {
  const FolioToastBanner({
    super.key,
    required this.message,
    this.visible = true,
    this.onExitComplete,
    this.reduceMotionOverride = false,
    this.clearHeader = true,
    this.dotColor,
    this.actionLabel,
    this.onAction,
    this.extendLabel,
    this.extendSemanticsLabel,
    this.onExtend,
    this.dismissLabel,
    this.onDismiss,
    this.onPauseChanged,
    this.pauseForAccessibleNavigation = false,
    this.expiryWarning = false,
    this.expiryWarningLabel,
  });

  final String message;
  final bool visible,
      reduceMotionOverride,
      clearHeader,
      pauseForAccessibleNavigation,
      expiryWarning;
  final Color? dotColor;
  final String? actionLabel,
      extendLabel,
      extendSemanticsLabel,
      dismissLabel,
      expiryWarningLabel;
  final VoidCallback? onAction, onExtend, onDismiss, onExitComplete;
  final ValueChanged<bool>? onPauseChanged;

  @override
  State<FolioToastBanner> createState() => _FolioToastBannerState();
}

class _FolioToastBannerState extends State<FolioToastBanner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _motion =
      AnimationController(
        vsync: this,
        duration: BistreMotion.arriving,
        reverseDuration: BistreMotion.leaving,
      )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && !widget.visible) {
          widget.onExitComplete?.call();
        }
      });
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _motion,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.28),
    end: Offset.zero,
  ).animate(_opacity);
  late final Animation<double> _scale = Tween<double>(
    begin: 0.96,
    end: 1.0,
  ).animate(_opacity);

  bool _hovered = false,
      _focused = false,
      _accessibleNav = false,
      _lastPaused = false,
      _exitScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _accessibleNav = MediaQuery.accessibleNavigationOf(context);
    _syncPaused();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant FolioToastBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pauseForAccessibleNavigation !=
        widget.pauseForAccessibleNavigation) {
      _syncPaused();
    }
    if (oldWidget.visible != widget.visible ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncMotion();
    }
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  void _syncMotion() {
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (widget.visible) {
      _exitScheduled = false;
      if (reduced) {
        if (_motion.isAnimating) _motion.stop();
        _motion.value = 1.0;
      } else if (_motion.status != AnimationStatus.forward &&
          _motion.value < 1.0) {
        _motion.forward().ignore();
      }
      return;
    }
    if (reduced) {
      if (_motion.isAnimating) _motion.stop();
      _motion.value = 0.0;
      if (!_exitScheduled && widget.onExitComplete != null) {
        _exitScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !widget.visible) widget.onExitComplete?.call();
        });
      }
      return;
    }
    if (_motion.status != AnimationStatus.reverse && _motion.value > 0.0) {
      _motion.reverse().ignore();
    }
  }

  void _syncPaused() {
    final next =
        _hovered ||
        _focused ||
        (widget.pauseForAccessibleNavigation && _accessibleNav);
    if (next == _lastPaused) return;
    _lastPaused = next;
    widget.onPauseChanged?.call(next);
  }

  Widget _buildStatusGlyph(BistreThemeData theme, Color accent) {
    final Widget inner;
    if (accent == theme.statusOk) {
      inner = BistreUiIcon.check.glyph(10, accent);
    } else if (accent == theme.statusErr) {
      inner = BistreUiIcon.info.glyph(10, accent);
    } else {
      inner = bistreDot(accent, 6);
    }
    return ExcludeSemantics(
      child: bistrePanel(
        accent.withValues(alpha: theme.isDark ? 0.22 : 0.12),
        radius: BistreRadius.full,
        padding: const EdgeInsetsDirectional.all(4),
        child: SizedBox.square(dimension: 10, child: Center(child: inner)),
      ),
    );
  }

  Widget _buildBody(
    BistreThemeData theme,
    Color accent, {
    required bool hasExtend,
  }) {
    final badge = _buildStatusGlyph(theme, accent);
    final text = InkText.compact(
      widget.message,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ).flexible;
    final action = widget.actionLabel != null && widget.onAction != null
        ? EngravedButton(
            label: widget.actionLabel!,
            compact: true,
            onPressed: widget.onAction,
          )
        : null;
    final dismiss = widget.onDismiss != null
        ? bistreCloseButton(
            widget.dismissLabel ?? widget.message,
            widget.onDismiss,
          )
        : null;
    if (!hasExtend) {
      return bistreRow([
        badge,
        const SizedBox(width: 9),
        text,
        if (action != null) ...[
          const SizedBox(width: BistreSpacing.s8),
          action,
        ],
        if (dismiss != null) ...[const SizedBox(width: 4), dismiss],
      ]);
    }
    return bistreWrap(
      [
        bistreRow([badge, text], spacing: 9),
        if (action != null) action,
        EngravedButton(
          label: widget.extendLabel!,
          semanticsLabel: widget.extendSemanticsLabel,
          compact: true,
          onPressed: widget.onExtend,
        ),
        if (dismiss != null) dismiss,
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      center: true,
    );
  }

  void _setHover(bool value) {
    _hovered = value;
    _syncPaused();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = widget.dotColor ?? theme.accentBrass;
    final hasExtend = widget.extendLabel != null && widget.onExtend != null;
    final safe = bistreDirectionalSafePadding(context, top: false);
    final bottomInset = widget.clearHeader
        ? (isPhoneWidth(context)
              ? (isCompactHeight(context) ? 104.0 : 188.0)
              : 148.0)
        : 20.0;
    final warningLabel =
        widget.expiryWarning && widget.expiryWarningLabel != null
        ? '${widget.message}. ${widget.expiryWarningLabel!}'
        : null;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced && !widget.visible) return const SizedBox.shrink();
    final surfaceFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.11 : 0.05),
            theme.bgElevated,
          );
    final surfaceBorder = theme.reducedEffects
        ? theme.borderControl
        : accent.withValues(alpha: theme.isDark ? 0.38 : 0.28);
    final Widget surface = Semantics(
      liveRegion: true,
      label: warningLabel,
      child: MouseRegion(
        onEnter: (_) => _setHover(true),
        onExit: (_) => _setHover(false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (focused) {
            _focused = focused;
            _syncPaused();
          },
          child: FolioSurface(
            key: const Key('folio_toast_surface'),
            tone: FolioTone.elevated,
            backgroundColor: surfaceFill,
            borderColor: surfaceBorder,
            padding: BistreSpacing.steb(10, 7, 8, 7),
            borderRadius: hasExtend ? BistreRadius.r16 : BistreRadius.pill,
            boxShadow: theme.floatingShadow,
            child: _buildBody(theme, accent, hasExtend: hasExtend),
          ).constrain(maxWidth: 560),
        ),
      ),
    );
    final Widget content = reduced
        ? surface
        : FadeTransition(
            opacity: _opacity,
            alwaysIncludeSemantics: true,
            child: SlideTransition(
              position: _slide,
              child: ScaleTransition(scale: _scale, child: surface),
            ),
          );
    return BistreSpacing.only(
          b: safe.bottom + bottomInset,
          s: safe.start + BistreSpacing.s16,
          e: safe.end + BistreSpacing.s16,
        )
        .pad(IgnorePointer(ignoring: !widget.visible, child: content))
        .align(AlignmentDirectional.bottomCenter);
  }
}
