import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shared/settings_helpers.dart' show providerLabIcon;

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
  bool flushStart = false,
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
      final pad = flushStart && !hovered && !focused && !theme.reducedEffects
          ? BistreSpacing.steb(0, 7, BistreSpacing.s12, 7)
          : BistreSpacing.xy(BistreSpacing.s12, 7);
      return EaseDecoration(
        decoration: bistreBox(
          color: fill,
          radius: BistreRadius.control,
          borderColor: border,
          borderWidth: focused ? 2 : 1,
        ),
        child: pad.pad(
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

/// Architectural 3-stage hairline progress ledger communicating provider selection,
/// credential readiness, and verification state without prose clutter.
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
    final stageStatus = verifying
        ? '03'
        : hasCredentials
        ? '02'
        : '01';

    return Semantics(
      liveRegion: true,
      label: stageStatus,
      child: RepaintBoundary(
        key: const Key('onboarding_progress_rail'),
        child: bistreColumn([
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _stageNode(
                theme,
                indexLabel: '01',
                shape: BistreStatusShape.filledCheck,
                color: theme.statusOk,
                active: true,
              ),
              _stageNode(
                theme,
                indexLabel: '02',
                shape: step2Shape,
                color: step2Color,
                active: true,
              ),
              _stageNode(
                theme,
                indexLabel: '03',
                shape: step3Shape,
                color: step3Color,
                active: hasCredentials || verifying,
              ),
            ],
          ),
          FolioProgressBar(
            progress: _barProgress,
            color: barColor,
            reduceMotionOverride: reduceMotionOverride,
          ),
        ], spacing: compact ? 7 : 8),
      ),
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
}

/// Hairline-separated vertical provider roster in the desktop split left register.
/// Uses GPU-composited [SlidingRubricSelectionRail] spring choreography and keyboard
/// arrow traversal across unlimited vertical items.
class OnboardingProviderRoster extends StatelessWidget {
  const OnboardingProviderRoster({
    super.key,
    required this.starters,
    required this.selectedId,
    required this.customId,
    required this.onSelected,
    this.reduceMotionOverride = false,
  });

  final List<EngineProvider> starters;
  final String selectedId, customId;
  final ValueChanged<String> onSelected;
  final bool reduceMotionOverride;

  void _stepSelection(List<String> ids, int delta) {
    if (ids.isEmpty) return;
    final current = ids.indexOf(selectedId);
    final next = current < 0 ? 0 : (current + delta).clamp(0, ids.length - 1);
    if (ids[next] != selectedId) onSelected(ids[next]);
  }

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
    final ids = <String>[for (final r in rows) r.id];

    final rail = CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _stepSelection(ids, 1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _stepSelection(ids, -1),
      },
      child: FocusTraversalGroup(
        child: SlidingRubricSelectionRail<String>(
          selected: ids.contains(selectedId) ? selectedId : null,
          itemIds: ids,
          reduceMotionOverride: reduceMotionOverride,
          borderRadius: BorderRadius.zero,
          fillColor: theme.bgElevated,
          borderColor: const Color(0x00000000),
          barHeight: 18,
          barStartInset: 10,
          builder: (_, keyFor, gliding) => bistreColumn([
            for (var i = 0; i < rows.length; i++)
              KeyedSubtree(
                key: keyFor(rows[i].id),
                child: _RosterRow(
                  rowKey: ValueKey<String>('onboarding_roster_${rows[i].id}'),
                  label: rows[i].label,
                  icon: rows[i].icon,
                  selected: rows[i].id == selectedId,
                  suppressActiveChrome: gliding && rows[i].id == selectedId,
                  showTopBorder: i > 0,
                  onTap: () => onSelected(rows[i].id),
                ),
              ),
          ]),
        ),
      ),
    );

    if (rows.length <= 6) {
      return KeyedSubtree(
        key: const Key('onboarding_provider_roster'),
        child: rail,
      );
    }
    return SizedBox(
      key: const Key('onboarding_provider_roster'),
      height: 272,
      child: SingleChildScrollView(child: rail),
    );
  }
}

class _RosterRow extends StatelessWidget {
  const _RosterRow({
    required this.rowKey,
    required this.label,
    required this.icon,
    required this.selected,
    required this.suppressActiveChrome,
    required this.showTopBorder,
    required this.onTap,
  });

  final Key rowKey;
  final String label;
  final Widget icon;
  final bool selected, suppressActiveChrome, showTopBorder;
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
      focusBorderRadius: 0,
      pressScale: 0.99,
      builder: (_, hovered, focused) {
        final showActive = selected && !suppressActiveChrome;
        final bg = showActive
            ? theme.bgElevated
            : hovered
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
            : null;
        return EaseDecoration(
          decoration: BoxDecoration(
            color: bg,
            border: showTopBorder
                ? Border(top: BorderSide(color: hairline, width: 1))
                : null,
          ),
          child: Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [
              if (showActive || focused)
                PositionedDirectional(
                  start: 10,
                  width: kRubricMarkWidth,
                  height: 18,
                  child: bistrePanel(
                    focused ? theme.accentBrass : theme.accentWax,
                    radius: BistreRadius.tiny,
                  ),
                ),
              BistreSpacing.steb(24, 12, 20, 12).pad(
                bistreRow(
                  [
                    SizedBox(width: 18, height: 18, child: Center(child: icon)),
                    InkText(
                      label,
                      role: selected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: selected ? theme.inkPrimary : theme.inkSecondary,
                      singleLine: true,
                    ).exp,
                    if (selected)
                      BistreUiIcon.chevronEnd.glyph(12, theme.accentBrass),
                  ],
                  spacing: 10,
                  max: true,
                ),
              ),
            ],
          ),
        ).constrain(minHeight: 46);
      },
    );
  }
}
