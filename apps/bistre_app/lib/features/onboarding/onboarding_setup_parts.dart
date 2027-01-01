import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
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
    <Color>[theme.bgElevated],
    theme.inkPrimary,
    minRatio: theme.reducedEffects ? 7.0 : 4.5,
  );
  final medallionBg = theme.reducedEffects
      ? theme.bgSurface
      : BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.07),
          theme.bgElevated,
        );
  final medallionBorder = theme.reducedEffects
      ? theme.borderControl
      : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.18);
  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          color: medallionBg,
          borderRadius: BistreRadius.surface,
          border: Border.all(color: medallionBorder),
        ),
        child: SizedBox.square(
          dimension: compact ? 42 : 48,
          child: EngravedIcon(
            assetPath: 'assets/icons/bistre_icon.vec',
            semanticsLabel: l10n.t(L10nKey.appTitle),
            size: compact ? 24 : 28,
          ).centered,
        ),
      ),
      SizedBox(height: compact ? 14 : 18),
      InkText(
        l10n.t(L10nKey.providerSetupTitle),
        role: InkTextRole.titleLarge,
        textAlign: TextAlign.center,
        isHeader: true,
      ),
      const SizedBox(height: BistreSpacing.s8),
      Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 6,
        children: [
          BistreUiIcon.shield.glyph(13, shieldColor),
          Flexible(
            child: InkText.caption(
              l10n.t(L10nKey.providerSetupBody),
              color: theme.inkSecondary,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    ],
  );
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

/// Unified single-column action footer for [ProviderQuickSetupCard].
Widget buildQuickSetupFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool compact,
  required bool saving,
  required bool verificationFailed,
  required VoidCallback onSubmit,
  required VoidCallback onSaveAnyway,
  required VoidCallback onOpenProviders,
}) => Column(
  mainAxisSize: MainAxisSize.min,
  crossAxisAlignment: CrossAxisAlignment.stretch,
  spacing: BistreSpacing.s12,
  children: [
    EngravedButton(
      key: const Key('quick_setup_submit'),
      label: saving
          ? l10n.t(L10nKey.providerSetupVerifying)
          : l10n.t(L10nKey.providerSetupCta),
      primary: true,
      expand: true,
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 24,
        vertical: 12,
      ),
      onPressed: saving ? null : onSubmit,
    ),
    if (verificationFailed)
      Center(
        child: EngravedButton(
          key: const Key('quick_setup_save_anyway'),
          label: l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
          quiet: true,
          compact: true,
          onPressed: saving ? null : onSaveAnyway,
        ),
      ),
    Center(
      child: EngravedButton(
        key: const Key('quick_setup_open_settings'),
        label: l10n.t(L10nKey.providerSetupFullSettings),
        quiet: true,
        compact: true,
        trailing: BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
        onPressed: onOpenProviders,
      ),
    ),
  ],
);
