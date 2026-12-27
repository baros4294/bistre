import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shell/settings_helpers.dart' show providerLabIcon;

/// Searchable vertical provider dropdown + local/custom server option for [ProviderQuickSetupCard].
Widget buildQuickSetupProviderSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProvider> starters,
  required EngineProvider? selected,
  required String customId,
  required ValueChanged<String> onSelected,
  bool reduceMotionOverride = false,
}) => bistreColumn([
  InkText.label(
    l10n.t(L10nKey.settingsAssistantsDefaultProvider),
    color: theme.inkPrimary,
  ),
  BistreDropdown<String>(
    key: const ValueKey('quick_setup_provider_dropdown'),
    semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
    selected: selected?.id ?? customId,
    expand: true,
    alignStart: true,
    formField: true,
    searchable: true,
    reduceMotionOverride: reduceMotionOverride,
    onSelected: onSelected,
    options: [
      for (final p in starters)
        BistreDropdownOption<String>(
          value: p.id,
          label: p.name,
          leading: providerLabIcon(p, size: 15),
          searchTerms: <String>[p.id, p.dialect],
        ),
      BistreDropdownOption<String>(
        value: customId,
        label: l10n.t(L10nKey.providerSetupLocalOption),
        leading: BistreUiIcon.server.glyph(14, theme.inkSecondary),
        searchTerms: const <String>['local', 'custom', 'server', 'ollama'],
      ),
    ],
  ),
], spacing: BistreSpacing.s8);

/// Searchable vertical local-server preset dropdown (`Ollama`, `LM Studio`, `vLLM`, `Custom`).
Widget buildQuickSetupPresetSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProviderPreset> presets,
  required String? activeSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
  bool reduceMotionOverride = false,
}) {
  final bySlug = {for (final p in presets) p.iconSlug: p};
  final selectedSlug = activeSlug != null && bySlug.containsKey(activeSlug)
      ? activeSlug
      : presets.first.iconSlug;
  return bistreColumn([
    InkText.label(
      l10n.t(L10nKey.providerSetupServerPreset),
      color: theme.inkPrimary,
    ),
    BistreDropdown<String>(
      key: const ValueKey('quick_setup_preset_dropdown'),
      semanticsLabel: l10n.t(L10nKey.providerSetupServerPreset),
      selected: selectedSlug,
      expand: true,
      alignStart: true,
      formField: true,
      searchable: true,
      reduceMotionOverride: reduceMotionOverride,
      onSelected: (slug) {
        final preset = bySlug[slug];
        if (preset != null) onSelected(preset);
      },
      options: [
        for (final preset in presets)
          BistreDropdownOption<String>(
            value: preset.iconSlug,
            label: preset.name,
            searchTerms: <String>[preset.iconSlug, preset.defaultBaseUrl],
          ),
      ],
    ),
  ], spacing: BistreSpacing.s8);
}

/// Spatially stable inline error slot for [ProviderQuickSetupCard].
Widget buildQuickSetupErrorBanner(BistreThemeData theme, String? message) =>
    (message == null
            ? const SizedBox.shrink()
            : bistreRow(
                [
                  BistreSpacing.only(t: 7)
                      .pad(BistreUiIcon.info.glyph(14, theme.statusErr)),
                  QuillInlineError(message: message).exp,
                ],
                spacing: BistreSpacing.s8,
                max: true,
                crossAxisAlignment: CrossAxisAlignment.start,
              ))
        .constrain(minHeight: 20);

/// Quiet borderless secondary action link used in [ProviderQuickSetupCard]'s footer.
Widget buildQuickSetupFooterLink(
  BistreThemeData theme,
  Key linkKey,
  String label,
  VoidCallback? onTap, {
  bool showChevron = false,
}) => TapTargetExpander(
  minSize: math.max(minTapTarget, 44.0),
  child: BistreInteractive(
    key: linkKey,
    enabled: onTap != null,
    onTap: onTap,
    semanticsLabel: label,
    pressScale: 0.97,
    builder: (_, hovered, focused) {
      final active = onTap != null;
      final fill = hovered && active
          ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
          : null;
      final border = focused
          ? theme.accentBrass
          : theme.reducedEffects
          ? theme.borderControl
          : null;
      final fg = active
          ? (hovered ? theme.inkPrimary : theme.inkSecondary)
          : theme.inkMuted;
      return EaseDecoration(
        decoration: bistreBox(
          color: fill,
          radius: BistreRadius.control,
          borderColor: border,
          borderWidth: focused ? 2 : 1,
        ),
        child: BistreSpacing.xy(BistreSpacing.s12, 7).pad(
          bistreRow([
            InkText.label(label, color: fg).flexible,
            if (showChevron)
              BistreIcon(
                BistreUiIcon.chevronEnd,
                size: 13,
                color: active ? theme.inkMuted : fg,
              ),
          ], spacing: 6),
        ),
      ).constrain(minHeight: 36);
    },
  ),
);

/// Visual 3-stage architectural hairline progress rail communicating provider selection,
/// credential readiness, and live connection state without prose clutter.
class OnboardingProgressRail extends StatelessWidget {
  const OnboardingProgressRail({
    super.key,
    required this.hasCredentials,
    required this.verifying,
    required this.hasError,
    required this.reduceMotionOverride,
    this.compact = false,
  });

  final bool hasCredentials, verifying, hasError, reduceMotionOverride, compact;

  double? get _barProgress {
    if (verifying) return null;
    if (hasError) return 0.66;
    return hasCredentials ? 0.68 : 0.34;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final step2Shape = hasError
        ? BistreStatusShape.cross
        : hasCredentials
        ? BistreStatusShape.filledCheck
        : BistreStatusShape.ring;
    final step2Color = hasError
        ? theme.statusErr
        : hasCredentials
        ? theme.statusOk
        : theme.accentBrass;
    final step3Shape = verifying
        ? BistreStatusShape.dot
        : hasCredentials
        ? BistreStatusShape.ring
        : BistreStatusShape.dash;
    final step3Color = verifying
        ? theme.accentBrass
        : hasCredentials
        ? theme.accentWax
        : theme.inkMuted;
    final barColor = hasError
        ? theme.statusErr
        : verifying
        ? theme.accentBrass
        : theme.accentWax;

    return RepaintBoundary(
      key: const Key('onboarding_progress_rail'),
      child: bistreColumn([
        bistreRow(
          [
            _stageNode(
              theme,
              indexLabel: '01',
              shape: BistreStatusShape.filledCheck,
              color: theme.statusOk,
              active: true,
            ),
            _hairlineConnector(theme, active: true).exp,
            _stageNode(
              theme,
              indexLabel: '02',
              shape: step2Shape,
              color: step2Color,
              active: true,
            ),
            _hairlineConnector(theme, active: hasCredentials || verifying).exp,
            _stageNode(
              theme,
              indexLabel: '03',
              shape: step3Shape,
              color: step3Color,
              active: hasCredentials || verifying,
            ),
          ],
          spacing: compact ? BistreSpacing.s8 : BistreSpacing.s12,
          max: true,
        ),
        FolioProgressBar(
          progress: _barProgress,
          color: barColor,
          reduceMotionOverride: reduceMotionOverride,
        ),
      ], spacing: compact ? 8 : 10),
    );
  }

  Widget _stageNode(
    BistreThemeData theme, {
    required String indexLabel,
    required BistreStatusShape shape,
    required Color color,
    required bool active,
  }) => bistreRow([
    BistreStatusMark(
      shape: shape,
      color: color,
      innerColor: theme.onAccentWax,
      size: 11,
    ),
    InkText.caption(
      indexLabel,
      color: active ? theme.inkPrimary : theme.inkMuted,
      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
      tabularFigures: true,
    ),
  ], spacing: 6);

  Widget _hairlineConnector(BistreThemeData theme, {required bool active}) =>
      SizedBox(
        height: 1,
        child: ColoredBox(
          color: active ? theme.borderControl : theme.borderHairline,
        ),
      );
}

/// Flat hairline-separated vertical provider roster rendered in the desktop split left pane.
/// Supports unlimited providers via vertical scrolling with 1-click selection synced to the dropdown.
class OnboardingProviderRoster extends StatelessWidget {
  const OnboardingProviderRoster({
    super.key,
    required this.starters,
    required this.selectedId,
    required this.customId,
    required this.onSelected,
  });

  final List<EngineProvider> starters;
  final String selectedId, customId;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rows = <({String id, String label, Widget icon})>[
      for (final p in starters)
        (id: p.id, label: p.name, icon: providerLabIcon(p, size: 16)),
      (
        id: customId,
        label: l10n.t(L10nKey.providerSetupLocalOption),
        icon: BistreUiIcon.server.glyph(15, theme.inkSecondary),
      ),
    ];

    final column = bistreColumn([
      for (var i = 0; i < rows.length; i++)
        _RosterRow(
          rowKey: ValueKey<String>('onboarding_roster_${rows[i].id}'),
          label: rows[i].label,
          icon: rows[i].icon,
          selected: rows[i].id == selectedId,
          showTopBorder: i > 0,
          onTap: () => onSelected(rows[i].id),
        ),
    ]);

    if (rows.length <= 6) {
      return KeyedSubtree(
        key: const Key('onboarding_provider_roster'),
        child: column,
      );
    }
    return SizedBox(
      key: const Key('onboarding_provider_roster'),
      height: 272,
      child: SingleChildScrollView(child: column),
    );
  }
}

class _RosterRow extends StatelessWidget {
  const _RosterRow({
    required this.rowKey,
    required this.label,
    required this.icon,
    required this.selected,
    required this.showTopBorder,
    required this.onTap,
  });

  final Key rowKey;
  final String label;
  final Widget icon;
  final bool selected, showTopBorder;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return BistreInteractive(
      key: rowKey,
      onTap: onTap,
      semanticsLabel: label,
      selected: selected,
      pressScale: 0.99,
      builder: (_, hovered, focused) {
        final bg = selected
            ? theme.bgElevated
            : hovered
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
            : null;
        return EaseDecoration(
          decoration: BoxDecoration(
            color: bg,
            border: BorderDirectional(
              top: showTopBorder
                  ? BorderSide(color: hairline, width: 1)
                  : BorderSide.none,
              start: BorderSide(
                color: focused
                    ? theme.accentBrass
                    : selected
                    ? theme.accentWax
                    : const Color(0x00000000),
                width: 2.5,
              ),
            ),
          ),
          child: BistreSpacing.steb(12, 11, 12, 11).pad(
            bistreRow(
              [
                icon,
                InkText(
                  label,
                  role: selected
                      ? InkTextRole.labelStrong
                      : InkTextRole.bodyCompact,
                  color: selected ? theme.inkPrimary : theme.inkSecondary,
                  singleLine: true,
                ).exp,
                if (selected)
                  BistreStatusMark(
                    shape: BistreStatusShape.dot,
                    color: theme.accentWax,
                    size: 7,
                  ),
              ],
              spacing: 10,
              max: true,
            ),
          ),
        ).constrain(minHeight: 44);
      },
    );
  }
}
