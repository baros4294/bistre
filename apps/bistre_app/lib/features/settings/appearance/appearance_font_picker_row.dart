import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'appearance_settings_rows.dart';

/// Prose or monospace font selector row with expandable local font picker.
class AppearanceFontPickerRow extends StatelessWidget {
  const AppearanceFontPickerRow({
    required this.controller,
    required this.isMono,
    required this.open,
    required this.filterCtrl,
    required this.filterFocus,
    required this.filter,
    required this.onToggleOpen,
    required this.onFilterChanged,
    required this.onBrowse,
    super.key,
  });

  final FolioController controller;
  final bool isMono, open;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final String filter;
  final VoidCallback onToggleOpen, onBrowse;
  final ValueChanged<String> onFilterChanged;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final s = controller.settings;
    final label = l10n.t(
      isMono
          ? L10nKey.settingsAppearanceMonoFont
          : L10nKey.settingsAppearanceProseFont,
    );
    final selectedFamily = isMono ? s.monoFontFamily : s.proseFontFamily;
    final displayFamily = switch (selectedFamily) {
      '' => isMono ? BistreTypography.fontMono : BistreTypography.fontProse,
      BistreTypography.fontDisplay => 'Source Serif 4',
      _ => selectedFamily,
    };
    final sc = controller.settingsController;
    return BistreSettingRow(
      anchorKey: isMono ? 'appearance.mono_font' : 'appearance.prose_font',
      label: label,
      clampedTrailing: true,
      trailing: EngravedButton(
        key: ValueKey<String>(
          isMono
              ? 'appearance_mono_font_dropdown'
              : 'appearance_prose_font_dropdown',
        ),
        label: displayFamily,
        semanticsLabel: label,
        expanded: open,
        compact: true,
        expand: true,
        trailing: VSyncDisclosureChevron(
          open: open,
          vertical: true,
          color: theme.inkSecondary,
          reduceMotionOverride: controller.reduceMotionOverride,
        ),
        onPressed: onToggleOpen,
      ),
      bottomSpacing: open ? BistreSpacing.s12 : 0,
      bottom: DisclosureReveal(
        open: open,
        reduceMotionOverride: controller.reduceMotionOverride,
        childBuilder: (ctx) => buildAppearanceFontPickerList(
          ctx,
          fonts: isMono
              ? controller.systemFonts
                    .where((f) => f.isMonospaceHint)
                    .toList(growable: false)
              : controller.systemFonts,
          isMono: isMono,
          filterCtrl: filterCtrl,
          filterFocus: filterFocus,
          filter: filter,
          selectedFamily: selectedFamily,
          onFilterChanged: onFilterChanged,
          onReset: () =>
              unawaited((isMono ? sc.resetMonoFont : sc.resetProseFont)()),
          onPickBundled: isMono
              ? null
              : (family) => unawaited(sc.applyBundledProseFont(family)),
          onBrowse: onBrowse,
          onPickFont: (f) => unawaited(
            (isMono ? sc.applyLocalMonoFont : sc.applyLocalProseFont)(
              familyLabel: f.familyName,
              filePath: f.filePath,
            ),
          ),
        ),
      ),
    );
  }
}
