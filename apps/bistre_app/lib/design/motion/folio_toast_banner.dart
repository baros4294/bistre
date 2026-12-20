import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart';

/// Centered top floating notification pill (`• <plain sentence> [Action] [+20s] ×`)
/// with spring pop-in, hover/focus/accessible-navigation pause, `liveRegion` semantics,
/// and accessible dismiss/extend controls.
class FolioToastBanner extends StatefulWidget {
  const FolioToastBanner({
    super.key,
    required this.message,
    this.reduceMotionOverride = false,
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
  final bool reduceMotionOverride;
  final Color? dotColor;

  /// Optional trailing action (e.g. `Undo` after deleting a chat).
  final String? actionLabel;
  final VoidCallback? onAction;

  /// Optional time-extension control (e.g. `+20s` on an Undo toast).
  final String? extendLabel;
  final String? extendSemanticsLabel;
  final VoidCallback? onExtend;

  final String? dismissLabel;
  final VoidCallback? onDismiss;

  /// Invoked whenever pointer hover, keyboard focus, or accessible navigation pauses/resumes.
  final ValueChanged<bool>? onPauseChanged;
  final bool pauseForAccessibleNavigation;
  final bool expiryWarning;
  final String? expiryWarningLabel;

  @override
  State<FolioToastBanner> createState() => _FolioToastBannerState();
}

class _FolioToastBannerState extends State<FolioToastBanner> {
  bool _hovered = false;
  bool _focused = false;
  bool _accessibleNav = false;
  bool _lastPaused = false;

  bool get _effectivePaused =>
      _hovered ||
      _focused ||
      (widget.pauseForAccessibleNavigation && _accessibleNav);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _accessibleNav = MediaQuery.accessibleNavigationOf(context);
    _syncPaused();
  }

  @override
  void didUpdateWidget(covariant FolioToastBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pauseForAccessibleNavigation !=
        widget.pauseForAccessibleNavigation) {
      _syncPaused();
    }
  }

  void _setHovered(bool next) {
    if (_hovered == next) return;
    _hovered = next;
    _syncPaused();
  }

  void _setFocused(bool next) {
    if (_focused == next) return;
    _focused = next;
    _syncPaused();
  }

  void _syncPaused() {
    final next = _effectivePaused;
    if (next == _lastPaused) return;
    _lastPaused = next;
    widget.onPauseChanged?.call(next);
  }

  Widget _buildBody(
    BistreThemeData theme, {
    required bool hasAction,
    required bool hasExtend,
    required bool hasDismiss,
  }) {
    final dot = SizedBox.square(
      dimension: 7,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: widget.dotColor ?? theme.accentBrass,
          shape: BoxShape.circle,
        ),
      ),
    );
    final text = Flexible(
      child: InkText(
        widget.message,
        role: InkTextRole.bodyCompact,
        color: theme.inkPrimary,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
    final action = hasAction
        ? EngravedButton(
            label: widget.actionLabel!,
            compact: true,
            onPressed: widget.onAction,
          )
        : null;
    final dismiss = hasDismiss
        ? BistreIconButton(
            icon: BistreUiIcon.close,
            size: 13,
            dimension: 28,
            semanticsLabel: widget.dismissLabel ?? widget.message,
            onPressed: widget.onDismiss,
          )
        : null;
    if (!hasExtend) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          dot,
          const SizedBox(width: 9),
          text,
          if (action != null) ...[
            const SizedBox(width: BistreSpacing.s8),
            action,
          ],
          if (dismiss != null) ...[const SizedBox(width: 4), dismiss],
        ],
      );
    }
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [dot, const SizedBox(width: 9), text],
        ),
        if (action != null) action,
        EngravedButton(
          label: widget.extendLabel!,
          semanticsLabel: widget.extendSemanticsLabel,
          compact: true,
          onPressed: widget.onExtend,
        ),
        if (dismiss != null) dismiss,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasAction = widget.actionLabel != null && widget.onAction != null;
    final hasExtend = widget.extendLabel != null && widget.onExtend != null;
    final hasDismiss = widget.onDismiss != null;
    final safe = bistreDirectionalSafePadding(context, bottom: false);
    final phone = isPhoneWidth(context);
    final warningLabel =
        widget.expiryWarning && widget.expiryWarningLabel != null
        ? '${widget.message}. ${widget.expiryWarningLabel!}'
        : null;
    return Align(
      alignment: AlignmentDirectional.topCenter,
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          top: safe.top + (phone ? 56.0 : BistreSpacing.s12),
          start: safe.start + BistreSpacing.s16,
          end: safe.end + BistreSpacing.s16,
        ),
        child: FolioFadeSlide(
          beginOffset: const Offset(0, -0.45),
          beginScale: 0.9,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: Semantics(
            liveRegion: true,
            label: warningLabel,
            child: MouseRegion(
              onEnter: (_) => _setHovered(true),
              onExit: (_) => _setHovered(false),
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: _setFocused,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: FolioSurface(
                    tone: FolioTone.elevated,
                    padding: const EdgeInsetsDirectional.fromSTEB(14, 7, 8, 7),
                    borderRadius: hasExtend ? 24 : 999,
                    boxShadow: theme.floatingShadow,
                    child: _buildBody(
                      theme,
                      hasAction: hasAction,
                      hasExtend: hasExtend,
                      hasDismiss: hasDismiss,
                    ),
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
