import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show CriticallyDampedMotionDriver;
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_phone_controls.dart' show buildComposerInteractivePill;
import 'composer_phone_controls.dart' show ComposerPopoverAnchorScope;
import 'context_breakdown_popover.dart';
import 'context_breakdown_skills_section.dart' show ContextSkillToggle;
import 'context_gauge_painter.dart';
import 'context_mcp_page.dart';

export 'context_gauge_painter.dart'
    show
        ContextFillLevel,
        ContextGaugeGeometry,
        ContextGaugePainter,
        computeContextGaugeGeometry,
        contextFillLevelFor,
        contextGaugeFraction,
        contextThresholdInk;

/// Compact radial conversation-limit gauge (`docs/UI_DESIGN.md`) that opens a hairline-framed
/// breakdown inspector of what fills the conversation context window.
class ContextGaugeRing extends StatefulWidget {
  const ContextGaugeRing({
    super.key,
    required this.usage,
    this.limitTokens,
    this.size = 18,
    this.sessionSpendMicros = 0,
    this.uploadedFilesCount = 0,
    this.loadWithDraft,
    this.onShorten,
    this.onOpenPrices,
    this.onToggleMcpTool,
    this.onToggleSkill,
    this.keepRecentTurns = 4,
    this.showLabel = true,
    this.overLimit = false,
    this.reduceMotionOverride = false,
    this.skillsState = const <EngineSkillStateEntry>[],
  });

  final bool overLimit, showLabel, reduceMotionOverride;
  final EngineContextBreakdown usage;
  final int? limitTokens;
  final double size;
  final int sessionSpendMicros, uploadedFilesCount, keepRecentTurns;
  final Future<EngineContextBreakdown> Function()? loadWithDraft;
  final FutureOr<void> Function()? onShorten;
  final VoidCallback? onOpenPrices;
  final List<EngineSkillStateEntry> skillsState;
  final ContextMcpToolToggle? onToggleMcpTool;
  final ContextSkillToggle? onToggleSkill;

  @override
  State<ContextGaugeRing> createState() => _ContextGaugeRingState();
}

class _ContextGaugeRingState extends State<ContextGaugeRing>
    with TickerProviderStateMixin {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  late final CriticallyDampedMotionDriver _arcDriver =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: _targetFraction,
        openSpring: BistreMotion.disclosureSpring,
        closeSpring: BistreMotion.disclosureSpring,
        tolerance: const Tolerance(distance: 1e-5, velocity: 1e-4),
      );
  late final CriticallyDampedMotionDriver _activeDriver =
      CriticallyDampedMotionDriver(vsync: this);
  late final Listenable _ringAnimation = Listenable.merge(<Listenable>[
    _arcDriver.animation,
    _activeDriver.animation,
  ]);
  EngineContextBreakdown? _withDraft;
  int _loadSeq = 0;
  bool _hovered = false;

  double get _targetFraction => contextGaugeFraction(
    widget.usage.totalSent,
    widget.usage.limitTokens ?? widget.limitTokens,
    overLimit: widget.overLimit,
  );

  double get _targetActive =>
      _popover.openListenable.value ? 1.0 : (_hovered ? 0.45 : 0.0);

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _syncActiveMorph() {
    if (!mounted) return;
    _activeDriver.animateTo(_targetActive, reduced: _reduced);
  }

  @override
  void initState() {
    super.initState();
    _popover.openListenable.addListener(_syncActiveMorph);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced) {
      if (_arcDriver.isAnimating) _arcDriver.snapTo(_targetFraction);
      if (_activeDriver.isAnimating) _activeDriver.snapTo(_targetActive);
    }
  }

  @override
  void didUpdateWidget(covariant ContextGaugeRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.usage != widget.usage) _withDraft = null;
    final next = _targetFraction;
    if ((next - _arcDriver.value).abs() < 1e-5 && !_arcDriver.isAnimating) {
      return;
    }
    _arcDriver.animateTo(next, reduced: _reduced);
  }

  @override
  void dispose() {
    _popover.openListenable.removeListener(_syncActiveMorph);
    _popover.dispose();
    _activeDriver.dispose();
    _arcDriver.dispose();
    super.dispose();
  }

  void _hidePopover() => _popover.hide();

  void _refreshWithDraft() {
    final load = widget.loadWithDraft;
    if (load == null) return;
    final seq = ++_loadSeq;
    unawaited(
      load().then(
        (usage) {
          if (!mounted || seq != _loadSeq) return;
          setState(() => _withDraft = usage);
        },
        onError: (Object e, StackTrace st) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: e,
              stack: st,
              library: 'context_gauge_ring',
            ),
          );
        },
      ),
    );
  }

  Future<void> _handleToggleMcpTool(String sid, String tool, bool on) async {
    if (widget.onToggleMcpTool case final toggle?) {
      await toggle(sid, tool, on);
      if (mounted) _refreshWithDraft();
    }
  }

  Future<void> _handleToggleSkill(String slug, bool on) async {
    if (widget.onToggleSkill case final toggle?) {
      await toggle(slug, on);
      if (mounted) _refreshWithDraft();
    }
  }

  void _toggle() {
    if (_popover.isShowing) {
      _hidePopover();
      return;
    }
    _withDraft = null;
    _popover.show();
    _refreshWithDraft();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final used = widget.usage.totalSent;
    final limit = widget.usage.limitTokens ?? widget.limitTokens;
    final level = contextFillLevelFor(
      _targetFraction,
      overLimit: widget.overLimit,
    );
    final (fallbackFill, activeAccent) = switch (level) {
      ContextFillLevel.critical => (theme.statusErr, theme.statusErr),
      ContextFillLevel.caution => (theme.statusWarn, theme.statusWarn),
      ContextFillLevel.calm => (theme.accentBrass, theme.accentBrass),
    };
    final usedStr = l10n.compactCount(used);
    final limitStr = limit == null ? null : l10n.compactCount(limit);
    final label = limitStr == null
        ? l10n.t(L10nKey.chatContextGaugeUsed, {'used': usedStr})
        : l10n.t(L10nKey.chatContextGaugeOfLimit, {
            'used': usedStr,
            'limit': limitStr,
          });
    final track = theme.reducedEffects
        ? theme.borderControl
        : theme.contextRingTrack;
    final segments = contextSentSegments(theme, widget.usage);
    final ring = RepaintBoundary(
      child: AnimatedBuilder(
        animation: _ringAnimation,
        builder: (_, _) => CustomPaint(
          size: Size.square(widget.size),
          painter: ContextGaugePainter(
            fraction: _arcDriver.value,
            track: track,
            fallbackFill: fallbackFill,
            overLimit: widget.overLimit,
            segments: segments,
            activeProgress: _activeDriver.value,
            level: level,
            activeAccent: activeAccent,
          ),
        ),
      ),
    );
    final shortLabel = formatContextGaugeShort(
      l10n,
      used: used,
      limit: limit,
      usedLabel: usedStr,
      limitLabel: limitStr,
    );
    final estCost = widget.usage.estimatedRequestCostMicros;
    final costLabel = estCost == null
        ? null
        : formatLocalizedUsd(l10n, estCost);
    final reducedMotion = _reduced;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      reduceMotionOverride: reducedMotion,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => AdaptiveTapTarget(
        compact: true,
        child: HoverHint(
          message: l10n.t(L10nKey.chatContextOpen),
          child: BistreInteractive(
            onTap: _toggle,
            onHoverChanged: (v) {
              if (_hovered != v) {
                _hovered = v;
                _syncActiveMorph();
              }
            },
            semanticsLabel: label,
            semanticsHint: l10n.t(L10nKey.chatContextOpen),
            expanded: isOpen,
            pressScale: 0.96,
            hoverScale: 1.012,
            builder: (_, hovered, _) {
              final textInk = contextThresholdInk(
                theme,
                level,
                emphasized: hovered || isOpen,
              );
              final fw = (hovered || isOpen)
                  ? FontWeight.w500
                  : FontWeight.w400;
              return Center(
                widthFactor: 1.0,
                heightFactor: 1.0,
                child: buildComposerInteractivePill(
                  theme,
                  open: isOpen,
                  hovered: hovered,
                  reducedMotion: reducedMotion,
                  accent: activeAccent,
                  child:
                      (widget.showLabel
                              ? BistreSpacing.xy(6, 4)
                              : BistreSpacing.xy(6, 6))
                          .pad(
                            bistreRow([
                              ring,
                              if (widget.showLabel && shortLabel != null)
                                InkText.caption(
                                  shortLabel,
                                  color: textInk,
                                  fontWeight: fw,
                                  tabularFigures: true,
                                  singleLine: true,
                                ).flexible,
                              if (widget.showLabel &&
                                  shortLabel != null &&
                                  costLabel != null)
                                SizedBox(
                                  width: 1,
                                  height: 10,
                                  child: ColoredBox(color: hairline),
                                ),
                              if (widget.showLabel && costLabel != null)
                                InkText.caption(
                                  costLabel,
                                  color: textInk,
                                  fontWeight: fw,
                                  tabularFigures: true,
                                  singleLine: true,
                                ).flexible,
                            ], spacing: 6),
                          ),
                ).constrain(minHeight: widget.showLabel ? 32 : 28),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final scale = textScaleOf(context);
    final phone = isPhoneWidth(context);
    final media = MediaQuery.sizeOf(context);
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    final safePad = MediaQuery.paddingOf(context).vertical;
    final availH = (media.height - insets - safePad - 88).clamp(240.0, 560.0);
    return BistreAnchoredPopover(
      surfaceKey: const Key('context_breakdown_popover_surface'),
      anchorContext: this.context,
      verticalAnchorContext: phone
          ? null
          : ComposerPopoverAnchorScope.maybeOf(this.context),
      link: _link,
      onDismiss: _hidePopover,
      reduceMotionOverride: widget.reduceMotionOverride,
      preferredWidth: 360,
      minWidth: 300,
      preferredMaxHeight: availH,
      minAboveBeforeFlip: 260,
      alignStart: false,
      padding: EdgeInsetsDirectional.fromSTEB(
        16,
        14,
        16,
        scale >= 1.5 ? 16 : (phone ? 16 : 14),
      ),
      child: ContextBreakdownPanel(
        breakdown: _withDraft ?? widget.usage,
        limitTokens: widget.limitTokens,
        sessionSpendMicros: widget.sessionSpendMicros,
        uploadedFilesCount: widget.uploadedFilesCount,
        overLimit: widget.overLimit,
        reduceMotionOverride: widget.reduceMotionOverride,
        onClose: _hidePopover,
        onShorten: widget.onShorten,
        keepRecentTurns: widget.keepRecentTurns,
        onOpenPrices: widget.onOpenPrices,
        skillsState: widget.skillsState,
        onToggleMcpTool: widget.onToggleMcpTool == null
            ? null
            : _handleToggleMcpTool,
        onToggleSkill: widget.onToggleSkill == null ? null : _handleToggleSkill,
      ),
    );
  }
}
