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
}) {
  final allActions = <Widget>[
    ...actions,
    if (onCopyDetails != null)
      useCopyIconButton
          ? BistreCopyIconButton(
              key: copyKey,
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              copiedSemanticsLabel: l10n.t(L10nKey.bootCopied),
              color: theme.inkSecondary,
              onCopy: onCopyDetails,
            )
          : EngravedButton(
              key: copyKey,
              label: l10n.t(L10nKey.chatFixCopyDetails),
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              compact: true,
              quiet: true,
              icon: BistreUiIcon.copy,
              onPressed: onCopyDetails,
            ),
  ];
  final bg = theme.reducedEffects
      ? theme.bgElevated
      : BistreHsv.blendOver(
          dotColor.withValues(alpha: theme.isDark ? 0.075 : 0.042),
          theme.bgCanvas,
        );
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final leading = icon != null
      ? buildBannerIconBadge(theme, icon: icon, color: dotColor)
      : Builder(
          builder: (context) => BistreSpacing.only(
            t:
                (((theme.typography.baseFontSizePx - 1.0).clamp(12.0, 24.0) *
                        1.44 *
                        textScaleOf(context)) -
                    6) /
                2,
          ).pad(bistreDot(dotColor, 6)),
        );
  final content = bistreRow(
    [
      LabelControlLayout(
        gap: BistreSpacing.s8,
        stackGap: stackActions ? BistreSpacing.s8 : 6,
        forceStacked: stackActions && allActions.isNotEmpty ? true : null,
        label: bistreRow(
          [
            leading,
            Semantics(
              liveRegion: true,
              child: bistreColumn([
                InkText.compact(message, fontWeight: FontWeight.w500),
                if (reason != null && reason.isNotEmpty || occurredAt != null)
                  Builder(
                    builder: (context) => bistreWrap(
                      [
                        if (reason case final r? when r.isNotEmpty)
                          InkText.caption(r, color: theme.inkSecondary),
                        if (occurredAt case final at?)
                          InkText.caption(
                            formatFolioTimestamp(context, at),
                            color: theme.inkMuted,
                            tabularFigures: true,
                            singleLine: true,
                          ),
                      ],
                      spacing: BistreSpacing.s8,
                      runSpacing: 2,
                      center: true,
                    ),
                  ),
              ], start: true),
            ).exp,
          ],
          spacing: BistreSpacing.s8,
          crossAxisAlignment: icon != null
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
        ),
        control: allActions.isEmpty
            ? const SizedBox.shrink()
            : bistreWrap(
                allActions,
                spacing: stackActions ? 8 : 6,
                runSpacing: stackActions ? 6 : 4,
                center: true,
              ),
      ).exp,
      if (onDismiss case final dismiss?)
        bistreCloseButton(
          l10n.t(L10nKey.shellDismiss),
          dismiss,
          key: dismissKey,
          dimension: 26,
        ),
    ],
    spacing: BistreSpacing.s8,
    max: true,
    crossAxisAlignment: CrossAxisAlignment.start,
  );
  final panel = DecoratedBox(
    key: animate ? null : key,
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
          width: 2.5,
          child: ColoredBox(
            key: const Key('diagnostic_banner_accent_bar'),
            color: dotColor,
          ),
        ),
        (icon != null
                ? BistreSpacing.steb(14, 8, 8, 8)
                : BistreSpacing.steb(14, 7, 8, 7))
            .pad(content),
      ],
    ),
  );
  if (!animate) return panel;
  return FolioFadeSlide(
    key: key,
    beginOffset: beginOffset,
    beginScale: 0.985,
    fade: fade,
    reduceMotionOverride: reduceMotionOverride || theme.reducedEffects,
    child: panel,
  );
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
