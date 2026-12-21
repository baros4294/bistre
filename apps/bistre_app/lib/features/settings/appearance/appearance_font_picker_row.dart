import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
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
  final bool isMono;
  final bool open;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final String filter;
  final VoidCallback onToggleOpen;
  final ValueChanged<String> onFilterChanged;
  final VoidCallback onBrowse;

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
    final defaultFamily = isMono
        ? BistreTypography.fontMono
        : BistreTypography.fontProse;
    return BistreSettingRow(
      anchorKey: isMono ? 'appearance.mono_font' : 'appearance.prose_font',
      label: label,
      trailing: EngravedButton(
        label: selectedFamily.isNotEmpty ? selectedFamily : defaultFamily,
        semanticsLabel: label,
        expanded: open,
        compact: true,
        trailing: BistreIcon(
          open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
          size: 12,
          color: theme.inkSecondary,
        ),
        onPressed: onToggleOpen,
      ),
      bottom: open
          ? AppearanceFontPickerList(
              fonts: isMono
                  ? controller.systemFonts
                        .where((f) => f.isMonospaceHint)
                        .toList(growable: false)
                  : controller.systemFonts,
              filterCtrl: filterCtrl,
              filterFocus: filterFocus,
              filter: filter,
              selectedFamily: selectedFamily,
              onFilterChanged: onFilterChanged,
              onReset: () => unawaited(
                isMono
                    ? controller.resetMonoFont()
                    : controller.resetProseFont(),
              ),
              onBrowse: onBrowse,
              onPickFont: (f) => unawaited(
                isMono
                    ? controller.applyLocalMonoFont(
                        familyLabel: f.familyName,
                        filePath: f.filePath,
                      )
                    : controller.applyLocalProseFont(
                        familyLabel: f.familyName,
                        filePath: f.filePath,
                      ),
              ),
            )
          : null,
    );
  }
}
