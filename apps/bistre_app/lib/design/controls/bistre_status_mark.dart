import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/label_control_layout.dart';
import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_action_row.dart';

/// Shared calm architectural diagnostic banner frame used by `ComposerNotice` and `SettingsErrorBanner`.
Widget buildDiagnosticBannerSurface(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  Key? key,
  required Color dotColor,
  required String message,
  VoidCallback? onDismiss,
  required bool reduceMotionOverride,
  String? reason,
  String? diagnosticCode,
  DateTime? occurredAt,
  List<Widget> actions = const <Widget>[],
  VoidCallback? onCopyDetails,
  bool useCopyIconButton = false,
  Offset beginOffset = const Offset(0, 0.12),
  Key? copyKey,
  Key? dismissKey,
  BistreUiIcon? icon,
  bool stackActions = false,
  bool animate = true,
  bool fade = false,
}) => _DiagnosticBannerSurface(
  key: key,
  theme: theme,
  l10n: l10n,
  dotColor: dotColor,
  message: message,
  onDismiss: onDismiss,
  reduceMotionOverride: reduceMotionOverride,
  reason: reason,
  diagnosticCode: diagnosticCode,
  occurredAt: occurredAt,
  actions: actions,
  onCopyDetails: onCopyDetails,
  useCopyIconButton: useCopyIconButton,
  beginOffset: beginOffset,
  copyKey: copyKey,
  dismissKey: dismissKey,
  icon: icon,
  stackActions: stackActions,
  animate: animate,
  fade: fade,
);

class _DiagnosticBannerSurface extends StatefulWidget {
  const _DiagnosticBannerSurface({
    super.key,
    required this.theme,
    required this.l10n,
    required this.dotColor,
    required this.message,
    required this.reduceMotionOverride,
    this.onDismiss,
    this.reason,
    this.diagnosticCode,
    this.occurredAt,
    this.actions = const <Widget>[],
    this.onCopyDetails,
    this.useCopyIconButton = false,
    this.beginOffset = const Offset(0, 0.12),
    this.copyKey,
    this.dismissKey,
    this.icon,
    this.stackActions = false,
    this.animate = true,
    this.fade = false,
  });

  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final Color dotColor;
  final String message;
  final VoidCallback? onDismiss, onCopyDetails;
  final bool reduceMotionOverride,
      useCopyIconButton,
      stackActions,
      animate,
      fade;
  final String? reason, diagnosticCode;
  final DateTime? occurredAt;
  final List<Widget> actions;
  final Offset beginOffset;
  final Key? copyKey, dismissKey;
  final BistreUiIcon? icon;

  @override
  State<_DiagnosticBannerSurface> createState() =>
      _DiagnosticBannerSurfaceState();
}

class _DiagnosticBannerSurfaceState extends State<_DiagnosticBannerSurface> {
  bool _hovered = false, _focusedWithin = false;

  Widget _buildCopyControl(
    BistreThemeData theme,
    bool alwaysShow,
    bool reduced, {
    required bool leadingGap,
  }) {
    final onCopy = widget.onCopyDetails!;
    if (!widget.useCopyIconButton) {
      return EngravedButton(
        key: widget.copyKey,
        label: widget.l10n.t(L10nKey.chatFixCopyDetails),
        semanticsLabel: widget.l10n.t(L10nKey.chatFixCopyDetailsA11y),
        compact: true,
        quiet: true,
        icon: BistreUiIcon.copy,
        onPressed: onCopy,
      );
    }
    final btn = BistreCopyIconButton(
      key: widget.copyKey,
      semanticsLabel: widget.l10n.t(L10nKey.chatFixCopyDetailsA11y),
      copiedSemanticsLabel: widget.l10n.t(L10nKey.bootCopied),
      color: theme.inkSecondary,
      onCopy: onCopy,
    );
    if (alwaysShow) return btn;
    final padded = leadingGap ? BistreSpacing.only(s: 6).pad(btn) : btn;
    return RestAccessibleActions(
      visible: _hovered || _focusedWithin,
      reduceMotionOverride: reduced,
      onFocusWithinChanged: (v) {
        if (_focusedWithin != v) setState(() => _focusedWithin = v);
      },
      child: padded,
    );
  }

  Widget _buildMetaStrip(
    BuildContext context,
    BistreThemeData theme,
    Color readableAccent,
  ) {
    final code = widget.diagnosticCode?.trim();
    final reason = widget.reason?.trim();
    return bistreWrap(
      [
        if (code != null && code.isNotEmpty)
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              code,
              key: const Key('diagnostic_banner_code'),
              role: InkTextRole.sectionEyebrow,
              color: readableAccent,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
        if (reason != null && reason.isNotEmpty)
          InkText.caption(reason, color: theme.inkSecondary),
        if (widget.occurredAt case final at?)
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              formatFolioTimestamp(context, at),
              key: const Key('diagnostic_banner_timestamp'),
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: 2,
      center: true,
    );
  }

  Widget _buildActionsCluster(
    BistreThemeData theme, {
    required bool alwaysShowCopy,
    required bool reduced,
  }) {
    final hasCopy = widget.onCopyDetails != null;
    final collapsedCopy =
        hasCopy && widget.useCopyIconButton && !alwaysShowCopy;
    final wrapItems = <Widget>[
      ...widget.actions,
      if (hasCopy && !collapsedCopy)
        _buildCopyControl(theme, alwaysShowCopy, reduced, leadingGap: false),
    ];
    if (wrapItems.isEmpty && !collapsedCopy) return const SizedBox.shrink();
    final wrapped = wrapItems.isEmpty
        ? null
        : bistreWrap(
            wrapItems,
            spacing: widget.stackActions ? 8 : 6,
            runSpacing: widget.stackActions ? 6 : 4,
            center: true,
          );
    if (!collapsedCopy) return wrapped!;
    final copyControl = _buildCopyControl(
      theme,
      false,
      reduced,
      leadingGap: wrapped != null,
    );
    return wrapped == null
        ? copyControl
        : bistreRow([wrapped.flexible, copyControl]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final alwaysShowCopy = isTouchPlatform || isPhoneWidth(context);
    final bg = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            widget.dotColor.withValues(alpha: theme.isDark ? 0.075 : 0.042),
            theme.bgCanvas,
          );
    final minRatio = theme.reducedEffects ? 7.0 : 4.5;
    final readableAccent = BistreAccentOption.readableInk(
      widget.dotColor,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: minRatio,
    );
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : readableAccent;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final hasActions =
        widget.actions.isNotEmpty || widget.onCopyDetails != null;
    final actionsCluster = _buildActionsCluster(
      theme,
      alwaysShowCopy: alwaysShowCopy,
      reduced: reduced,
    );
    final leading = widget.icon != null
        ? buildBannerIconBadge(theme, icon: widget.icon!, color: readableAccent)
        : BistreSpacing.only(
            t:
                (((theme.typography.baseFontSizePx - 1.0).clamp(12.0, 24.0) *
                        1.44 *
                        textScaleOf(context)) -
                    6) /
                2,
          ).pad(bistreDot(readableAccent, 6));
    final hasMeta =
        (widget.diagnosticCode?.trim().isNotEmpty ?? false) ||
        (widget.reason?.trim().isNotEmpty ?? false) ||
        widget.occurredAt != null;
    final messageBlock = Semantics(
      liveRegion: true,
      child: bistreColumn([
        InkText.compact(widget.message, fontWeight: FontWeight.w500),
        if (hasMeta) _buildMetaStrip(context, theme, readableAccent),
      ], start: true),
    );
    final dismissButton = widget.onDismiss == null
        ? null
        : bistreCloseButton(
            widget.l10n.t(L10nKey.shellDismiss),
            widget.onDismiss,
            key: widget.dismissKey,
            dimension: 26,
          );
    final headerRow = bistreRow(
      [
        leading,
        messageBlock.exp,
        if (widget.stackActions && dismissButton != null) dismissButton,
      ],
      spacing: BistreSpacing.s8,
      max: widget.stackActions,
      crossAxisAlignment: widget.icon != null
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
    );
    final Widget content = widget.stackActions
        ? bistreColumn([
            headerRow,
            if (hasActions) actionsCluster,
          ], spacing: BistreSpacing.s8)
        : bistreRow(
            [
              LabelControlLayout(
                gap: BistreSpacing.s8,
                stackGap: 6,
                label: headerRow,
                control: actionsCluster,
              ).exp,
              ?dismissButton,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          );
    final panel = MouseRegion(
      onEnter: (_) => _hovered ? null : setState(() => _hovered = true),
      onExit: (_) => !_hovered ? null : setState(() => _hovered = false),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: bg,
          border: BorderDirectional(
            top: BorderSide(color: hairline),
            bottom: BorderSide(color: hairline),
            end: BorderSide(color: hairline),
          ),
        ),
        child: Stack(
          children: [
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              width: 2,
              child: ColoredBox(
                key: const Key('diagnostic_banner_accent_bar'),
                color: railColor,
              ),
            ),
            (widget.icon != null
                    ? BistreSpacing.steb(14, 8, 8, 8)
                    : BistreSpacing.steb(14, 7, 8, 7))
                .pad(content),
          ],
        ),
      ),
    );
    if (!widget.animate) return panel;
    return FolioFadeSlide(
      beginOffset: widget.beginOffset,
      beginScale: 0.985,
      fade: widget.fade,
      reduceMotionOverride: reduced,
      child: panel,
    );
  }
}

/// Direct borderless semantic glyph used by architectural recovery notices.
Widget buildBannerIconBadge(
  BistreThemeData theme, {
  required BistreUiIcon icon,
  required Color color,
}) => Builder(
  builder: (context) {
    final dim = (18.0 * iconScaleOf(context)).clamp(18.0, 26.0);
    return SizedBox.square(
      dimension: dim,
      child: icon.glyph(15, color).centered,
    );
  },
);

/// Geometrically distinct compact status shapes so status never relies on color alone (WCAG 1.4.1).
enum BistreStatusShape { ring, triangle, dot, cross, filledCheck, dash }

/// Compact color-independent status mark pairing a distinct geometric [shape] with
/// an explicit localized [semanticsLabel].
class BistreStatusMark extends StatelessWidget {
  const BistreStatusMark({
    super.key,
    required this.shape,
    required this.color,
    this.innerColor,
    this.size = 10,
    this.semanticsLabel = '',
  });

  static L10nKey providerStatusKey({
    required bool isActiveGlobal,
    required bool isReady,
  }) => isActiveGlobal
      ? L10nKey.providerStatusActive
      : isReady
      ? L10nKey.providerStatusConnected
      : L10nKey.providerStatusNotConnected;

  factory BistreStatusMark.providerStatus(
    BuildContext context, {
    required bool isActiveGlobal,
    required bool isReady,
  }) {
    final theme = BistreTheme.of(context);
    return BistreStatusMark(
      shape: isActiveGlobal
          ? BistreStatusShape.filledCheck
          : isReady
          ? BistreStatusShape.ring
          : BistreStatusShape.dash,
      color: isActiveGlobal
          ? theme.accentWax
          : isReady
          ? theme.statusOk
          : theme.inkMuted,
      innerColor: theme.onAccentWax,
      semanticsLabel: BistreLocalizations.of(
        context,
      ).t(providerStatusKey(isActiveGlobal: isActiveGlobal, isReady: isReady)),
    );
  }

  final BistreStatusShape shape;
  final Color color;
  final Color? innerColor;
  final double size;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    label: semanticsLabel,
    container: semanticsLabel.isNotEmpty,
    child: SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: BistreStatusMarkPainter(
          shape: shape,
          color: color,
          innerColor: innerColor ?? BistreTheme.of(context).onAccentWax,
        ),
      ),
    ),
  );
}

/// Custom painter for [BistreStatusMark], exposed for geometry and shape tests.
@visibleForTesting
class BistreStatusMarkPainter extends CustomPainter {
  const BistreStatusMarkPainter({
    required this.shape,
    required this.color,
    required this.innerColor,
  });

  final BistreStatusShape shape;
  final Color color, innerColor;

  static Paint _stroke(Color c, double w) => Paint()
    ..color = c
    ..style = PaintingStyle.stroke
    ..strokeWidth = w
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final s = size.shortestSide;
    final c = Offset(size.width / 2, size.height / 2);
    final fill = Paint()..color = color;
    switch (shape) {
      case BistreStatusShape.ring:
        final w = (s * 0.20).clamp(1.35, 2.1);
        canvas.drawCircle(c, (s - w) / 2, _stroke(color, w));
      case BistreStatusShape.triangle:
        final strokeW = (s * 0.14).clamp(1.0, 1.8);
        final tri = Path()
          ..moveTo(c.dx, s * 0.16)
          ..lineTo(s * 0.88, s * 0.84)
          ..lineTo(s * 0.12, s * 0.84)
          ..close();
        canvas
          ..drawPath(tri, fill)
          ..drawPath(tri, _stroke(color, strokeW));
      case BistreStatusShape.dot:
        canvas.drawCircle(c, s * 0.39, fill);
      case BistreStatusShape.cross:
        final inset = s * 0.20;
        final p = _stroke(color, (s * 0.19).clamp(1.35, 2.1));
        canvas.drawLine(Offset(inset, inset), Offset(s - inset, s - inset), p);
        canvas.drawLine(Offset(s - inset, inset), Offset(inset, s - inset), p);
      case BistreStatusShape.filledCheck:
        canvas.drawCircle(c, s * 0.47, fill);
        canvas.drawPath(
          Path()
            ..moveTo(s * 0.28, s * 0.52)
            ..lineTo(s * 0.44, s * 0.67)
            ..lineTo(s * 0.73, s * 0.35),
          _stroke(innerColor, (s * 0.155).clamp(1.2, 1.8)),
        );
      case BistreStatusShape.dash:
        canvas.drawLine(
          Offset(s * 0.16, c.dy),
          Offset(s * 0.84, c.dy),
          _stroke(color, (s * 0.20).clamp(1.4, 2.2)),
        );
    }
  }

  @override
  bool shouldRepaint(BistreStatusMarkPainter old) =>
      old.shape != shape || old.color != color || old.innerColor != innerColor;
}
