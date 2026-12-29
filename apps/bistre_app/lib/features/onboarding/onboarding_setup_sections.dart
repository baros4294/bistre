import 'package:flutter/widgets.dart';

import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'onboarding_setup_parts.dart';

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
    SizedBox(height: compact ? 12 : 16),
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

/// Responsive action footer for [ProviderQuickSetupCard] that wraps cleanly at
/// 320 dp / 200% Arabic RTL without overflowing the primary button.
Widget buildQuickSetupFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool compact,
  required bool saving,
  required bool verificationFailed,
  required bool reduceMotion,
  required VoidCallback onSubmit,
  required VoidCallback onSaveAnyway,
  required VoidCallback onOpenProviders,
}) => bistreWrap(
  [
    bistreWrap(
      [
        bistreRow([
          Flexible(
            child: EngravedButton(
              key: const Key('quick_setup_submit'),
              label: saving
                  ? l10n.t(L10nKey.providerSetupVerifying)
                  : l10n.t(L10nKey.providerSetupCta),
              primary: true,
              onPressed: saving ? null : onSubmit,
            ).constrain(minWidth: compact ? 0 : 148),
          ),
          if (saving)
            StreamingPulseDot(
              color: theme.accentBrass,
              reduceMotionOverride: reduceMotion,
            ),
        ], spacing: BistreSpacing.s8),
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
