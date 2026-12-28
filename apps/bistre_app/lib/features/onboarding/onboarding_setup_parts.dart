import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shared/settings_helpers.dart' show providerLabIcon;

export 'onboarding_provider_roster.dart';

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

/// Spatially stable inline error slot for [ProviderQuickSetupCard] with
/// directional `2 px` semantic start rail and crisp `1 px` hairline frame.
Widget buildQuickSetupErrorBanner(BistreThemeData theme, String? message) {
  if (message == null) return const SizedBox.shrink().constrain(minHeight: 20);
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final bg = theme.reducedEffects
      ? theme.bgElevated
      : BistreHsv.blendOver(
          theme.statusErr.withValues(alpha: theme.isDark ? 0.08 : 0.045),
          theme.bgElevated,
        );
  final minRatio = theme.reducedEffects ? 7.0 : 4.5;
  final errInk = BistreAccentOption.readableInk(
    theme.statusErr,
    <Color>[bg, theme.bgElevated],
    theme.inkPrimary,
    minRatio: minRatio,
  );
  final railColor = theme.reducedEffects ? theme.borderControl : errInk;
  return DecoratedBox(
    key: const Key('quick_setup_error_banner'),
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
            key: const Key('quick_setup_error_rail'),
            color: railColor,
          ),
        ),
        BistreSpacing.steb(12, 8, 10, 8).pad(
          Builder(
            builder: (context) {
              final scaledIcon = 14.0 * iconScaleOf(context);
              final firstLineH =
                  (theme.typography.baseFontSizePx - 1.0).clamp(12.0, 24.0) *
                  1.44 *
                  textScaleOf(context);
              final iconTop = ((firstLineH - scaledIcon) / 2).clamp(
                0.0,
                double.infinity,
              );
              return bistreRow(
                [
                  BistreSpacing.only(t: iconTop)
                      .pad(BistreUiIcon.info.glyph(14, errInk)),
                  Semantics(
                    liveRegion: true,
                    child: QuillInlineError(message: message),
                  ).exp,
                ],
                spacing: BistreSpacing.s8,
                max: true,
                crossAxisAlignment: CrossAxisAlignment.start,
              );
            },
          ),
        ),
      ],
    ),
  ).constrain(minHeight: 20);
}

/// Quiet borderless secondary action link used in [ProviderQuickSetupCard]'s footer.
Widget buildQuickSetupFooterLink(
  BistreThemeData theme,
  Key linkKey,
  String label,
  VoidCallback? onTap, {
  bool showChevron = false,
  bool flushStart = false,
  bool flushEnd = false,
}) => AdaptiveTapTarget(
  compact: true,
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
      final flush = !hovered && !focused && !theme.reducedEffects;
      final pad = BistreSpacing.steb(
        flush && flushStart ? 0 : BistreSpacing.s12,
        7,
        flush && flushEnd ? 0 : BistreSpacing.s12,
        7,
      );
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
    final l10n = BistreLocalizations.of(context);
    final minRatio = theme.reducedEffects ? 7.0 : 4.5;
    Color readable(Color c) => BistreAccentOption.readableInk(
      c,
      <Color>[theme.bgSurface, theme.bgElevated],
      theme.inkPrimary,
      minRatio: minRatio,
    );
    final step2Shape = hasError
        ? BistreStatusShape.cross
        : hasCredentials
        ? BistreStatusShape.filledCheck
        : BistreStatusShape.ring;
    final step2Color = readable(
      hasError
          ? theme.statusErr
          : hasCredentials
          ? theme.statusOk
          : theme.accentBrass,
    );
    final step3Shape = verifying
        ? BistreStatusShape.dot
        : hasCredentials
        ? BistreStatusShape.ring
        : BistreStatusShape.dash;
    final step3Color = verifying
        ? readable(theme.accentBrass)
        : hasCredentials
        ? readable(theme.accentWax)
        : theme.inkMuted;
    final barColor = theme.reducedEffects
        ? theme.borderControl
        : readable(
            hasError
                ? theme.statusErr
                : verifying
                ? theme.accentBrass
                : theme.accentWax,
          );
    final stageProvider = l10n.t(L10nKey.providerSetupStepProvider);
    final stageCredentials = l10n.t(L10nKey.providerSetupStepCredentials);
    final stageVerify = l10n.t(L10nKey.providerSetupStepVerify);
    final (activeStep, activeStage) = verifying
        ? (3, stageVerify)
        : hasCredentials
        ? (2, stageCredentials)
        : (1, stageProvider);
    final counter = '0$activeStep / 03';
    final announcement = l10n.t(L10nKey.providerSetupStepAnnouncement, {
      'step': activeStep,
      'total': 3,
      'stage': activeStage,
    });

    return Semantics(
      liveRegion: true,
      label: announcement,
      excludeSemantics: true,
      child: RepaintBoundary(
        key: const Key('onboarding_progress_rail'),
        child: bistreColumn([
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              counter,
              key: const Key('onboarding_step_counter'),
              role: InkTextRole.sectionEyebrow,
              color: readable(theme.accentBrass),
              tabularFigures: true,
              singleLine: true,
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: compact ? 8 : 12,
              runSpacing: 6,
              children: [
                _stageNode(
                  theme,
                  label: stageProvider,
                  shape: BistreStatusShape.filledCheck,
                  color: readable(theme.statusOk),
                  active: true,
                ),
                _stageNode(
                  theme,
                  label: stageCredentials,
                  shape: step2Shape,
                  color: step2Color,
                  active: true,
                ),
                _stageNode(
                  theme,
                  label: stageVerify,
                  shape: step3Shape,
                  color: step3Color,
                  active: hasCredentials || verifying,
                ),
              ],
            ),
          ),
          FolioProgressBar(
            progress: _barProgress,
            color: barColor,
            reduceMotionOverride: reduceMotionOverride,
          ),
        ], spacing: compact ? 6 : 7),
      ),
    );
  }

  Widget _stageNode(
    BistreThemeData theme, {
    required String label,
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
      label,
      color: active ? theme.inkPrimary : theme.inkMuted,
      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
    ).flexible,
  ], spacing: 6);
}
