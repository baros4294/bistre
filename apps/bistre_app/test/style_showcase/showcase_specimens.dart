import 'dart:math' as math;

import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/bistre_switch.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/engraved_button.dart';
import 'package:bistre_app/design/primitives/folio_surfaces.dart';
import 'package:bistre_app/design/primitives/ink_text.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_directions.dart';

/// Specimen sheet 1 (`1440x900`): searchable vertical model picker overlay and
/// uniform-alignment settings controls column.
class SpecimenOverlaysAndControlsSheet extends StatelessWidget {
  const SpecimenOverlaysAndControlsSheet({super.key, required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return ColoredBox(
      color: theme.bgCanvas,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const InkText(
                  'Component and Overlay Specimen',
                  role: InkTextRole.titleLarge,
                ),
                const Spacer(),
                InkText.caption(
                  '${spec.code} ${spec.name}  |  1440x900  |  Zero nested cards',
                  color: theme.inkMuted,
                  tabularFigures: true,
                ),
              ],
            ),
            const SizedBox(height: 12),
            const FolioDivider(),
            const SizedBox(height: 22),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(width: 560, child: _ModelPickerSpecimen(spec: spec)),
                  const SizedBox(width: 32),
                  Expanded(child: _SettingsControlsSpecimen(spec: spec)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ModelPickerSpecimen extends StatelessWidget {
  const _ModelPickerSpecimen({required this.spec});

  final StyleDirectionSpec spec;

  static const List<(String, String, String, bool)> _models =
      <(String, String, String, bool)>[
        ('bistre-reasoner-32b', 'OpenRouter', '128k ctx', true),
        ('open-reasoner-70b', 'Anthropic', '200k ctx', false),
        ('local-coder-14b', 'Local', '64k ctx', false),
        ('sepia-analyst-24b', 'OpenAI', '128k ctx', false),
        ('compact-vision-12b', 'Google', '32k ctx', false),
        ('fast-draft-8b', 'Local', '32k ctx', false),
      ];

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const InkText(
          'Searchable Vertical Model Picker',
          role: InkTextRole.titleMedium,
        ),
        const SizedBox(height: 4),
        InkText.caption(
          'Unlimited-item vertical list with fuzzy search and inline effort control (zero horizontal chip rows).',
          color: theme.inkMuted,
        ),
        const SizedBox(height: 14),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgElevated,
            borderRadius: BistreRadius.surface,
            border: Border.all(color: theme.borderHairline),
            boxShadow: folioFloatingShadows(theme, focused: true),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsetsDirectional.all(12),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.recessedSurfaceOn(theme.bgElevated),
                    borderRadius: BistreRadius.control,
                    border: Border.all(color: calibratedFocusRingColor(theme)),
                    boxShadow: calibratedFocusRingShadows(theme),
                  ),
                  child: Padding(
                    padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      children: <Widget>[
                        BistreIcon(
                          BistreUiIcon.search,
                          size: 15,
                          color: theme.accentBrass,
                        ),
                        const SizedBox(width: 8),
                        const InkText('reason', role: InkTextRole.bodyCompact),
                        const Spacer(),
                        InkText.caption(
                          '6 / 48',
                          color: theme.inkMuted,
                          tabularFigures: true,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const FolioDivider(),
              for (var i = 0; i < _models.length; i++) ...<Widget>[
                if (i > 0) const FolioDivider(),
                _ModelPickerRow(
                  theme: theme,
                  name: _models[i].$1,
                  provider: _models[i].$2,
                  contextWindow: _models[i].$3,
                  selected: _models[i].$4,
                ),
              ],
              const FolioDivider(),
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Row(
                  children: <Widget>[
                    InkText.label(
                      'Reasoning effort',
                      color: theme.inkSecondary,
                    ),
                    const Spacer(),
                    _CompactEffortRail(theme: theme),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ModelPickerRow extends StatelessWidget {
  const _ModelPickerRow({
    required this.theme,
    required this.name,
    required this.provider,
    required this.contextWindow,
    required this.selected,
  });

  final BistreThemeData theme;
  final String name;
  final String provider;
  final String contextWindow;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: selected
          ? theme.activeSelectionFill(theme.bgElevated)
          : const Color(0x00000000),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 14,
          vertical: 10,
        ),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 18,
              child: selected
                  ? BistreIcon(
                      BistreUiIcon.check,
                      size: 15,
                      color: theme.accentBrass,
                    )
                  : null,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: InkText(
                name,
                role: InkTextRole.bodyCompact,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                singleLine: true,
              ),
            ),
            const SizedBox(width: 12),
            InkText.caption(provider, color: theme.inkSecondary),
            const SizedBox(width: 14),
            SizedBox(
              width: 64,
              child: InkText(
                contextWindow,
                role: InkTextRole.codeBlock,
                color: theme.inkMuted,
                textAlign: TextAlign.end,
                tabularFigures: true,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactEffortRail extends StatelessWidget {
  const _CompactEffortRail({required this.theme});

  final BistreThemeData theme;

  @override
  Widget build(BuildContext context) {
    const labels = <String>['Low', 'Medium', 'High'];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.recessedSurfaceOn(theme.bgElevated),
        borderRadius: BistreRadius.control,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (var i = 0; i < labels.length; i++)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: i == 1 ? theme.bgElevated : null,
                  borderRadius: BistreRadius.chip,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  child: InkText.caption(
                    labels[i],
                    color: i == 1 ? theme.inkPrimary : theme.inkMuted,
                    fontWeight: i == 1 ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SettingsControlsSpecimen extends StatelessWidget {
  const _SettingsControlsSpecimen({required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const InkText(
          'Settings Controls Column',
          role: InkTextRole.titleMedium,
        ),
        const SizedBox(height: 4),
        InkText.caption(
          'Uniform 220 dp trailing dropdowns, 16 dp chevrons, <= 1.5 dp action-bar alignment, critical-only red.',
          color: theme.inkMuted,
        ),
        const SizedBox(height: 14),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface,
            borderRadius: BistreRadius.card,
            border: Border.all(color: theme.borderHairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const _SettingsSwitchRow(label: 'Smooth scrolling', value: true),
              const FolioDivider(),
              const _SettingsSwitchRow(
                label: 'Local vault encryption',
                value: true,
              ),
              const FolioDivider(),
              _SettingsDropdownRow(
                key: const ValueKey<String>('specimen_dd_1'),
                theme: theme,
                label: 'Color mode',
                selected: 'Dark Bistre',
              ),
              const FolioDivider(),
              _SettingsDropdownRow(
                key: const ValueKey<String>('specimen_dd_2'),
                theme: theme,
                label: 'Default provider',
                selected: 'OpenRouter',
              ),
              const FolioDivider(),
              _SettingsDropdownRow(
                key: const ValueKey<String>('specimen_dd_3'),
                theme: theme,
                label: 'Reading width',
                selected: '720 dp',
              ),
              const FolioDivider(),
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: <Widget>[
                    const InkText(
                      'Advanced sampling',
                      role: InkTextRole.bodyCompact,
                      fontWeight: FontWeight.w500,
                    ),
                    const Spacer(),
                    InkText.caption(
                      'Temp 0.70  |  Top P 0.95',
                      color: theme.inkMuted,
                      tabularFigures: true,
                    ),
                    const SizedBox(width: 8),
                    BistreIcon(
                      BistreUiIcon.chevronDown,
                      size: 16,
                      color: theme.inkMuted,
                    ),
                  ],
                ),
              ),
              const FolioDivider(),
              Padding(
                padding: const EdgeInsetsDirectional.all(16),
                child: Row(
                  children: <Widget>[
                    EngravedButton(
                      key: const ValueKey<String>('specimen_action_save'),
                      label: 'Save changes',
                      primary: true,
                      onPressed: () {},
                    ),
                    const SizedBox(width: 10),
                    EngravedButton(
                      key: const ValueKey<String>('specimen_action_reset'),
                      label: 'Reset defaults',
                      onPressed: () {},
                    ),
                    const Spacer(),
                    EngravedButton(
                      key: const ValueKey<String>('specimen_action_delete'),
                      label: 'Delete vault',
                      destructive: true,
                      icon: BistreUiIcon.trash,
                      onPressed: () {},
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({required this.label, required this.value});

  final String label;
  final bool value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 16,
        vertical: 10,
      ),
      child: Row(
        children: <Widget>[
          InkText(label, role: InkTextRole.bodyCompact),
          const Spacer(),
          BistreSwitch(
            value: value,
            onChanged: (_) {},
            semanticsLabel: label,
            reduceMotionOverride: true,
          ),
        ],
      ),
    );
  }
}

class _SettingsDropdownRow extends StatelessWidget {
  const _SettingsDropdownRow({
    super.key,
    required this.theme,
    required this.label,
    required this.selected,
  });

  final BistreThemeData theme;
  final String label;
  final String selected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 16,
        vertical: 10,
      ),
      child: Row(
        children: <Widget>[
          InkText(label, role: InkTextRole.bodyCompact),
          const Spacer(),
          SizedBox(
            width: 220,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgElevated,
                borderRadius: BistreRadius.control,
                border: Border.all(color: theme.borderHairline),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: InkText.compact(selected, singleLine: true),
                    ),
                    BistreIcon(
                      BistreUiIcon.chevronDown,
                      size: 16,
                      color: theme.inkMuted,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Specimen sheet 2 (`1440x900`): OKLCH and APCA Lc token swatches across all 4
/// directions plus critically damped motion and smooth-scrolling strip.
class SpecimenTokensAndMotionSheet extends StatelessWidget {
  const SpecimenTokensAndMotionSheet({super.key, required this.directions});

  final List<StyleDirectionSpec> directions;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return ColoredBox(
      color: theme.bgCanvas,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const InkText(
                  'OKLCH Tokens, APCA Contrast, and Critically Damped Motion',
                  role: InkTextRole.titleLarge,
                ),
                const Spacer(),
                InkText.caption(
                  'Live BistreOklch and BistreContrast measurements',
                  color: theme.inkMuted,
                ),
              ],
            ),
            const SizedBox(height: 10),
            const FolioDivider(),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (var i = 0; i < directions.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(width: 14),
                  Expanded(child: _DirectionTokenColumn(spec: directions[i])),
                ],
              ],
            ),
            const SizedBox(height: 18),
            const FolioDivider(),
            const SizedBox(height: 14),
            Expanded(child: _MotionTimingStrip(theme: theme)),
          ],
        ),
      ),
    );
  }
}

class _DirectionTokenColumn extends StatelessWidget {
  const _DirectionTokenColumn({required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final t = spec.theme;
    final swatches = <(String, Color, String)>[
      ('bg.canvas', t.bgCanvas, formatOklch(t.bgCanvas)),
      (
        'bg.sidebar',
        spec.bgSidebar,
        'dL ${spec.sidebarLightnessDelta.toStringAsFixed(3)}',
      ),
      ('bg.surface', t.bgSurface, formatOklch(t.bgSurface)),
      ('text.primary', t.inkPrimary, formatApcaLc(t.inkPrimary, t.bgCanvas)),
      (
        'text.secondary',
        t.inkSecondary,
        formatApcaLc(t.inkSecondary, t.bgCanvas),
      ),
      ('accent.wax', t.accentWax, formatOklch(t.accentWax)),
      ('status.critical', t.statusErr, formatOklch(t.statusErr)),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.bgCanvas,
        borderRadius: BistreRadius.card,
        border: Border.all(color: t.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                InkText(
                  '${spec.code} ${spec.name}',
                  role: InkTextRole.labelStrong,
                  color: t.inkPrimary,
                  singleLine: true,
                ),
                const Spacer(),
                InkText.caption(t.isDark ? 'Dark' : 'Sepia', color: t.inkMuted),
              ],
            ),
            const SizedBox(height: 8),
            for (final s in swatches)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 5),
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      width: 22,
                      height: 16,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: s.$2,
                          borderRadius: BistreRadius.tiny,
                          border: Border.all(color: t.borderHairline),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: InkText.caption(
                        s.$1,
                        color: t.inkSecondary,
                        singleLine: true,
                      ),
                    ),
                    InkText(
                      s.$3,
                      role: InkTextRole.codeBlock,
                      color: t.inkMuted,
                      tabularFigures: true,
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 6),
            DecoratedBox(
              decoration: BoxDecoration(
                color: t.bgSurface,
                borderRadius: BistreRadius.chip,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 8,
                  vertical: 6,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    InkText(
                      'Inter ${t.typography.baseFontSizePx}px / ${t.typography.lineHeightFactor}  |  400 500 600',
                      role: InkTextRole.captionMeta,
                      color: t.inkPrimary,
                      tabularFigures: true,
                    ),
                    const SizedBox(height: 2),
                    InkText(
                      'JetBrainsMono 0123456789 14:20',
                      role: InkTextRole.codeBlock,
                      color: t.inkSecondary,
                      tabularFigures: true,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MotionTimingStrip extends StatelessWidget {
  const _MotionTimingStrip({required this.theme});

  final BistreThemeData theme;

  static const List<(String, String, int)> _timings = <(String, String, int)>[
    ('Press / Reduced', '0 ms instant', 0),
    ('Hover wash', '80 ms', 80),
    ('Menu close', '100 ms', 100),
    ('Menu open', '140 ms', 140),
    ('Accordion', '160 ms', 160),
    ('Sidebar / route', '200 ms', 200),
  ];

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            const InkText(
              'Critically Damped Motion and Smooth Scrolling',
              role: InkTextRole.titleMedium,
            ),
            const Spacer(),
            InkText.caption(
              'Zero bounce  |  Zero overshoot  |  0 ms under disableAnimations  |  16.6 ms VSYNC coalescing',
              color: theme.inkMuted,
              tabularFigures: true,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (var i = 0; i < _timings.length; i++) ...<Widget>[
                if (i > 0) const SizedBox(width: 12),
                Expanded(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.bgSurface,
                      borderRadius: BistreRadius.card,
                      border: Border.all(color: theme.borderHairline),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.all(10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          InkText(
                            _timings[i].$1,
                            role: InkTextRole.labelStrong,
                            singleLine: true,
                          ),
                          InkText(
                            _timings[i].$2,
                            role: InkTextRole.codeBlock,
                            color: theme.accentBrass,
                            tabularFigures: true,
                          ),
                          const SizedBox(height: 8),
                          Expanded(
                            child: CustomPaint(
                              size: Size.infinite,
                              painter: _CriticallyDampedCurvePainter(
                                durationMs: _timings[i].$3,
                                curveColor: theme.accentBrass,
                                gridColor: theme.borderHairline,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _CriticallyDampedCurvePainter extends CustomPainter {
  const _CriticallyDampedCurvePainter({
    required this.durationMs,
    required this.curveColor,
    required this.gridColor,
  });

  final int durationMs;
  final Color curveColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height - 4),
      Offset(size.width, size.height - 4),
      gridPaint,
    );
    canvas.drawLine(const Offset(0, 6), Offset(size.width, 6), gridPaint);

    final curvePaint = Paint()
      ..color = curveColor
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke;

    final path = Path();
    if (durationMs == 0) {
      path
        ..moveTo(0, size.height - 4)
        ..lineTo(4, 6)
        ..lineTo(size.width, 6);
    } else {
      final frac = (durationMs / 200.0).clamp(0.25, 1.0);
      final settleX = size.width * frac;
      const wMax = 6.5;
      final norm = 1.0 - (1.0 + wMax) * math.exp(-wMax);
      const steps = 48;
      for (var i = 0; i <= steps; i++) {
        final u = i / steps;
        final x = u * size.width;
        final tau = (x / settleX).clamp(0.0, 1.0);
        final w = wMax * tau;
        final yNorm = tau >= 1.0
            ? 1.0
            : ((1.0 - (1.0 + w) * math.exp(-w)) / norm).clamp(0.0, 1.0);
        final y = (size.height - 4) - yNorm * (size.height - 10);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
    }
    canvas.drawPath(path, curvePaint);
  }

  @override
  bool shouldRepaint(_CriticallyDampedCurvePainter oldDelegate) =>
      oldDelegate.durationMs != durationMs ||
      oldDelegate.curveColor != curveColor ||
      oldDelegate.gridColor != gridColor;
}
