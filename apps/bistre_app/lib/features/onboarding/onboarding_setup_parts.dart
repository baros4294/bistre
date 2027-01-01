import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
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
  final outerDim = compact ? 70.0 : 84.0;
  final markSize = compact ? 42.0 : 52.0;
  final plaqueInk = theme.reducedEffects
      ? theme.inkPrimary
      : (theme.isDark ? const Color(0xFFF6E7CE) : const Color(0xFF2B180B));
  final plaqueGradient = theme.reducedEffects
      ? null
      : LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: theme.isDark
              ? const <Color>[
                  Color(0xFF47311E),
                  Color(0xFF332113),
                  Color(0xFF26170C),
                ]
              : const <Color>[
                  Color(0xFFE0C5A0),
                  Color(0xFFC8A375),
                  Color(0xFFB38B5B),
                ],
        );
  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      folioPorcelainMedallion(
        theme,
        size: outerDim,
        child: BistreBrandMark(
          semanticsLabel: l10n.t(L10nKey.appTitle),
          size: markSize,
          framed: false,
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
      DecoratedBox(
        decoration: BoxDecoration(
          color: theme.reducedEffects ? theme.bgSurface : null,
          gradient: plaqueGradient,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: theme.reducedEffects
                ? theme.borderControl
                : (theme.isDark
                      ? const Color(0xFF7D5834)
                      : const Color(0xFF8C6438)),
          ),
          boxShadow: theme.reducedEffects
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    color: (theme.isDark ? theme.scrim : theme.inkPrimary)
                        .withValues(alpha: theme.isDark ? 0.42 : 0.16),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: FolioMetallicBevelOverlay(
            radius: BorderRadius.circular(14),
            child: BistreSpacing.xy(12, 5).pad(
              Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 6,
                children: [
                  BistreUiIcon.shield.glyph(13, plaqueInk),
                  Flexible(
                    child: InkText.caption(
                      l10n.t(L10nKey.providerSetupBody),
                      color: plaqueInk,
                      fontWeight: FontWeight.w600,
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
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
      leading: revealed == null
          ? null
          : BistreUiIcon.key.glyph(14, theme.inkMuted),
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
