part of 'folio_toast_banner.dart';

/// Positions a toast/stack at bottom-center clearing safe insets and chrome.
Widget padToastViewport(
  BuildContext context, {
  required bool clearHeader,
  double extraBottomInset = 0.0,
  required Widget child,
}) {
  final safe = bistreDirectionalSafePadding(context, top: false);
  final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;
  final bottomClearance = math.max(safe.bottom, keyboardBottom);
  final bottomInset = clearHeader
      ? (isPhoneWidth(context)
            ? (isCompactHeight(context) || keyboardBottom > 0 ? 104.0 : 144.0)
            : 132.0)
      : 20.0;
  return BistreSpacing.only(
    b: bottomClearance + bottomInset + extraBottomInset,
    s: safe.start + BistreSpacing.s16,
    e: safe.end + BistreSpacing.s16,
  ).pad(child).align(AlignmentDirectional.bottomCenter);
}

/// Hairline-framed toast surface with status mark, actions, and countdown.
class FolioToastSurface extends StatelessWidget {
  const FolioToastSurface({
    super.key,
    required this.banner,
    required this.reduced,
    this.countdown,
  });

  final FolioToastBanner banner;
  final bool reduced;
  final Animation<double>? countdown;

  Widget _buildStatusMark(
    BuildContext ctx,
    BistreThemeData t,
    Color raw,
    Color ink,
  ) {
    final Widget glyph = raw == t.statusOk
        ? BistreUiIcon.check.glyph(14, ink)
        : (raw == t.statusErr || raw == t.statusWarn)
        ? BistreUiIcon.info.glyph(14, ink)
        : bistreDot(ink, 6);
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: 14.0 * iconScaleOf(ctx),
        child: Center(child: glyph),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    BistreThemeData theme,
    Color rawAccent,
    Color ink,
  ) {
    final hasExtend = banner.extendLabel != null && banner.onExtend != null;
    final mark = _buildStatusMark(context, theme, rawAccent, ink);
    final text = InkText.compact(
      banner.message,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ).flexible;
    final action = banner.actionLabel != null && banner.onAction != null
        ? EngravedButton(
            label: banner.actionLabel!,
            compact: true,
            quiet: true,
            onPressed: banner.onAction,
          )
        : null;
    final extend = hasExtend
        ? EngravedButton(
            label: banner.extendLabel!,
            semanticsLabel: banner.extendSemanticsLabel,
            compact: true,
            quiet: true,
            onPressed: banner.onExtend,
          )
        : null;
    final dismiss = banner.onDismiss != null
        ? bistreCloseButton(
            banner.dismissLabel ?? banner.message,
            banner.onDismiss,
          )
        : null;
    final wrapActions =
        hasExtend ||
        (action != null &&
            isPhoneWidth(context) &&
            textScaleOf(context) >= 1.5);
    if (!wrapActions) {
      return bistreRow([
        mark,
        text,
        ?action,
        ?dismiss,
      ], spacing: BistreSpacing.s8);
    }
    return bistreWrap(
      [
        bistreRow([mark, text], spacing: BistreSpacing.s8),
        ?action,
        ?extend,
        ?dismiss,
      ],
      spacing: BistreSpacing.s4,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rawAccent = banner.dotColor ?? theme.accentBrass;
    final accent = BistreAccentOption.readableInk(rawAccent, <Color>[
      theme.bgElevated,
    ], theme.inkPrimary);
    final countdownAnim = countdown;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        boxShadow: folioFloatingShadows(theme),
      ),
      child: ClipRRect(
        borderRadius: BistreRadius.card,
        child: Stack(
          children: [
            FolioSurface(
              key: banner.surfaceKey,
              tone: FolioTone.elevated,
              boxShadow: folioFloatingShadows(theme),
              padding: BistreSpacing.steb(
                12,
                8,
                8,
                countdownAnim != null ? 9 : 8,
              ),
              child: _buildBody(context, theme, rawAccent, accent),
            ),
            if (countdownAnim != null)
              PositionedDirectional(
                start: 0,
                end: 0,
                bottom: 0,
                height: 1.5,
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: AnimatedBuilder(
                      animation: countdownAnim,
                      builder: (_, _) => Transform.scale(
                        scaleX: reduced
                            ? 1.0
                            : countdownAnim.value.clamp(0.0, 1.0),
                        alignment: AlignmentDirectional.centerStart,
                        child: ColoredBox(
                          key: const Key('folio_toast_countdown_rail'),
                          color: accent.withValues(
                            alpha: theme.isDark ? 0.65 : 0.50,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ).constrain(maxWidth: 560);
  }
}

/// Anchored bottom-center toast stack with critically damped deck-fan expansion.
class FolioToastStack extends StatefulWidget {
  const FolioToastStack({
    super.key,
    required this.children,
    this.clearHeader = true,
    this.extraBottomInset = 0.0,
    this.expandedOverride,
    this.reduceMotionOverride = false,
  });

  final List<Widget> children;
  final bool clearHeader, reduceMotionOverride;
  final double extraBottomInset;
  final bool? expandedOverride;

  @override
  State<FolioToastStack> createState() => _FolioToastStackState();
}

class _FolioToastStackState extends State<FolioToastStack>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  bool _focused = false;
  CriticallyDampedMotionDriver? _fan;

  bool get _expanded =>
      widget.expandedOverride ??
      (_hovered || _focused || widget.children.length <= 1);

  void _syncFan({required bool animate}) {
    if (widget.children.length <= 1 && _fan == null) return;
    final reduced =
        !animate ||
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        );
    final target = _expanded ? 1.0 : 0.0;
    if (reduced && _fan == null) return;
    (_fan ??= CriticallyDampedMotionDriver(
      vsync: this,
      initialValue: target,
      openSpring: CriticallyDampedMotionDriver.springForDuration(
        BistreMotion.travelling,
      ),
    )).animateTo(target, reduced: reduced);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncFan(animate: false);
  }

  @override
  void didUpdateWidget(covariant FolioToastStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFan(animate: true);
  }

  @override
  void dispose() {
    _fan?.dispose();
    super.dispose();
  }

  void _setExpandedFlag(bool value, {required bool isHover}) {
    if ((isHover ? _hovered : _focused) == value) return;
    isHover ? _hovered = value : _focused = value;
    _syncFan(animate: true);
    setState(() {});
  }

  Widget _buildMultiStack(List<Widget> children) {
    final anim = _fan?.animation ?? kAlwaysCompleteAnimation;
    return AnimatedBuilder(
      animation: anim,
      builder: (_, _) {
        final t = _fan?.value ?? (_expanded ? 1.0 : 0.0);
        if (t >= 0.999) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            spacing: BistreSpacing.s8,
            children: children,
          );
        }
        return RepaintBoundary(
          child: Stack(
            alignment: AlignmentDirectional.bottomCenter,
            clipBehavior: Clip.none,
            children: [
              for (var i = 0; i < children.length; i++)
                if (i == children.length - 1)
                  children[i]
                else
                  _stackedSlot(children[i], children.length - 1 - i, t),
            ],
          ),
        );
      },
    );
  }

  static Widget _stackedSlot(Widget child, int depth, double t) {
    final rest = (1.0 - depth * 0.04).clamp(0.88, 1.0);
    return IgnorePointer(
      ignoring: t < 0.5,
      child: Transform.translate(
        offset: Offset(0, -depth * (6.0 + 42.0 * t)),
        child: Transform.scale(
          scale: rest + (1.0 - rest) * t,
          alignment: Alignment.topCenter,
          child: child,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final children = widget.children;
    if (children.isEmpty) return const SizedBox.shrink();
    final stackBody = children.length <= 1
        ? children.first
        : _buildMultiStack(children);
    return padToastViewport(
      context,
      clearHeader: widget.clearHeader,
      extraBottomInset: widget.extraBottomInset,
      child: MouseRegion(
        opaque: false,
        onEnter: (_) => _setExpandedFlag(true, isHover: true),
        onExit: (_) => _setExpandedFlag(false, isHover: true),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (v) => _setExpandedFlag(v, isHover: false),
          child: stackBody,
        ),
      ),
    );
  }
}
