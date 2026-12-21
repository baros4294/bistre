import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/label_control_layout.dart';
import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Shared calm elevated diagnostic banner frame used by `ComposerNotice` and `SettingsErrorBanner`.
class DiagnosticBannerSurface extends StatelessWidget {
  const DiagnosticBannerSurface({
    super.key,
    required this.dotColor,
    required this.message,
    required this.onDismiss,
    required this.reduceMotionOverride,
    this.reason,
    this.actions = const <Widget>[],
    this.onCopyDetails,
    this.beginOffset = const Offset(0, 0.12),
    this.copyKey,
    this.dismissKey,
  });

  final Color dotColor;
  final String message;
  final String? reason;
  final List<Widget> actions;
  final VoidCallback? onCopyDetails;
  final VoidCallback onDismiss;
  final bool reduceMotionOverride;
  final Offset beginOffset;
  final Key? copyKey;
  final Key? dismissKey;

  Widget _buildActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final allActions = <Widget>[
      ...actions,
      if (onCopyDetails != null)
        EngravedButton(
          key: copyKey,
          label: l10n.t(L10nKey.chatFixCopyDetails),
          semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.copy,
            size: 13,
            color: theme.inkSecondary,
          ),
          onPressed: onCopyDetails,
        ),
    ];
    return allActions.isEmpty
        ? const SizedBox.shrink()
        : Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: allActions,
          );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return FolioFadeSlide(
      beginOffset: beginOffset,
      reduceMotionOverride: reduceMotionOverride,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BistreRadius.surface,
          border: Border.all(color: theme.borderHairline),
          boxShadow: theme.cardShadow,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            BistreSpacing.s12,
            8,
            8,
            8,
          ),
          child: Row(
            children: [
              SizedBox.square(
                dimension: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              const SizedBox(width: BistreSpacing.s8),
              Expanded(
                child: LabelControlLayout(
                  gap: BistreSpacing.s8,
                  label: Semantics(
                    liveRegion: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkText(message, role: InkTextRole.bodyCompact),
                        if (reason case final r? when r.isNotEmpty)
                          InkText(
                            r,
                            role: InkTextRole.captionMeta,
                            color: theme.inkSecondary,
                          ),
                      ],
                    ),
                  ),
                  control: _buildActions(theme, l10n),
                ),
              ),
              const SizedBox(width: 4),
              BistreIconButton(
                key: dismissKey,
                icon: BistreUiIcon.close,
                size: 13,
                dimension: 26,
                semanticsLabel: l10n.t(L10nKey.shellDismiss),
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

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
    final l10n = BistreLocalizations.of(context);
    final key = providerStatusKey(
      isActiveGlobal: isActiveGlobal,
      isReady: isReady,
    );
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
      semanticsLabel: l10n.t(key),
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
  final Color color;
  final Color innerColor;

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
        final w = (s * 0.22).clamp(1.4, 2.2);
        canvas.drawCircle(c, (s - w) / 2, _stroke(color, w));
      case BistreStatusShape.triangle:
        canvas.drawPath(
          Path()
            ..moveTo(c.dx, s * 0.08)
            ..lineTo(s * 0.94, s * 0.90)
            ..lineTo(s * 0.06, s * 0.90)
            ..close(),
          fill,
        );
      case BistreStatusShape.dot:
        canvas.drawCircle(c, s * 0.40, fill);
      case BistreStatusShape.cross:
        final inset = s * 0.18;
        final p = _stroke(color, (s * 0.20).clamp(1.4, 2.2));
        canvas.drawLine(Offset(inset, inset), Offset(s - inset, s - inset), p);
        canvas.drawLine(Offset(s - inset, inset), Offset(inset, s - inset), p);
      case BistreStatusShape.filledCheck:
        canvas.drawCircle(c, s * 0.48, fill);
        canvas.drawPath(
          Path()
            ..moveTo(s * 0.28, s * 0.52)
            ..lineTo(s * 0.44, s * 0.68)
            ..lineTo(s * 0.74, s * 0.34),
          _stroke(innerColor, (s * 0.16).clamp(1.2, 1.8)),
        );
      case BistreStatusShape.dash:
        canvas.drawLine(
          Offset(s * 0.14, c.dy),
          Offset(s * 0.86, c.dy),
          _stroke(color, (s * 0.22).clamp(1.5, 2.4)),
        );
    }
  }

  @override
  bool shouldRepaint(BistreStatusMarkPainter old) =>
      old.shape != shape || old.color != color || old.innerColor != innerColor;
}
