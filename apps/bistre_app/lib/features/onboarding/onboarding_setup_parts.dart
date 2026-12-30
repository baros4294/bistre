import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shared/settings_helpers.dart' show providerLabIcon;

/// Brand header block for [ProviderQuickSetupCard] with first-line icon
/// alignment under multi-line 200% text scale and Arabic RTL.
Widget buildQuickSetupBrandHeader(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool compact,
}) {
  final shieldColor = BistreAccentOption.readableInk(
    theme.accentBrass,
    <Color>[theme.bgSurface],
    theme.inkPrimary,
    minRatio: theme.reducedEffects ? 7.0 : 4.5,
  );
  final shield = BistreUiIcon.shield.glyph(13, shieldColor);
  final scaledIcon = 13.0 * iconScaleOf(context);
  final firstLineH =
      (theme.typography.baseFontSizePx - 2.0).clamp(11.0, 22.0) *
      1.4 *
      textScaleOf(context);
  final iconTop = ((firstLineH - scaledIcon) / 2).clamp(0.0, double.infinity);

  return bistreColumn([
    bistreRow([
      EngravedIcon(
        assetPath: 'assets/icons/bistre_icon.vec',
        semanticsLabel: l10n.t(L10nKey.appTitle),
        size: compact ? 24 : 28,
      ),
      InkText.label(l10n.t(L10nKey.appTitle), color: theme.inkSecondary),
    ], spacing: 10),
    SizedBox(height: compact ? 10 : 14),
    InkText(
      l10n.t(L10nKey.providerSetupTitle),
      role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
      isHeader: true,
    ),
    const SizedBox(height: BistreSpacing.s8),
    bistreRow(
      [
        compact ? BistreSpacing.only(t: iconTop).pad(shield) : shield,
        InkText.caption(
          l10n.t(L10nKey.providerSetupBody),
          color: theme.inkSecondary,
        ).flexible,
      ],
      spacing: 6,
      crossAxisAlignment: compact
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
    ),
  ], start: true);
}

/// Searchable vertical provider dropdown + local/custom server option.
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
        searchTerms: const <String>['local', 'custom', 'server'],
      ),
    ],
  ),
], spacing: BistreSpacing.s8);

/// Labeled single-line credential input field with optional secret reveal toggle.
Widget buildQuickSetupField(
  BuildContext context, {
  required TextEditingController controller,
  required FocusNode focusNode,
  required String keyName,
  required L10nKey labelKey,
  required String placeholder,
  required String? errorText,
  required ValueChanged<String> onChanged,
  required VoidCallback onSubmitted,
  bool? revealed,
  String? toggleKey,
  VoidCallback? onToggle,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final label = l10n.t(labelKey);
  return bistreColumn([
    InkText.label(label, color: theme.inkPrimary),
    QuillInput(
      key: Key(keyName),
      controller: controller,
      focusNode: focusNode,
      placeholder: placeholder,
      semanticsLabel: label,
      errorText: errorText,
      obscureText: revealed == false,
      maxLines: 1,
      textDirection: TextDirection.ltr,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      trailing: onToggle == null
          ? null
          : BistreIconButton(
              key: Key(toggleKey!),
              icon: revealed! ? BistreUiIcon.eyeOff : BistreUiIcon.eye,
              size: 16,
              dimension: 28,
              semanticsLabel: l10n.t(
                revealed
                    ? L10nKey.providerActionHideKey
                    : L10nKey.providerActionShowKey,
              ),
              onPressed: onToggle,
            ),
    ),
  ], spacing: BistreSpacing.s8);
}

/// Spatially stable inline error banner framed with a `1 px` hairline rounded container.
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
  final errInk = BistreAccentOption.readableInk(
    theme.statusErr,
    <Color>[bg, theme.bgElevated],
    theme.inkPrimary,
    minRatio: theme.reducedEffects ? 7.0 : 4.5,
  );
  return DecoratedBox(
    key: const Key('quick_setup_error_banner'),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BistreRadius.card,
      border: Border.all(color: hairline),
    ),
    child: BistreSpacing.xy(12, 8).pad(
      bistreRow(
        [
          BistreUiIcon.info.glyph(14, errInk),
          Semantics(
            liveRegion: true,
            child: QuillInlineError(message: message),
          ).exp,
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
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

/// Responsive action footer for [ProviderQuickSetupCard].
Widget buildQuickSetupFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool compact,
  required bool saving,
  required bool verificationFailed,
  required VoidCallback onSubmit,
  required VoidCallback onSaveAnyway,
  required VoidCallback onOpenProviders,
}) => bistreWrap(
  [
    bistreWrap(
      [
        EngravedButton(
          key: const Key('quick_setup_submit'),
          label: saving
              ? l10n.t(L10nKey.providerSetupVerifying)
              : l10n.t(L10nKey.providerSetupCta),
          primary: true,
          onPressed: saving ? null : onSubmit,
        ).constrain(minWidth: compact ? 0 : 148),
        if (verificationFailed)
          buildQuickSetupFooterLink(
            theme,
            const Key('quick_setup_save_anyway'),
            l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
            saving ? null : onSaveAnyway,
            flushStart: compact,
          ),
      ],
      spacing: BistreSpacing.s12,
      runSpacing: BistreSpacing.s8,
      center: true,
    ),
    buildQuickSetupFooterLink(
      theme,
      const Key('quick_setup_open_settings'),
      l10n.t(L10nKey.providerSetupFullSettings),
      onOpenProviders,
      showChevron: true,
      flushStart: compact,
      flushEnd: !compact,
    ),
  ],
  spacing: BistreSpacing.s16,
  runSpacing: BistreSpacing.s12,
  alignment: WrapAlignment.spaceBetween,
  center: true,
);
