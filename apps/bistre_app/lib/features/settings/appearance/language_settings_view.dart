import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart' show settingsScrollPage;
import '../shell/settings_rows.dart';

/// Clean vertical Language selector supporting live runtime ICU switching (EN / VI / AR RTL).
class LanguageSettingsView extends StatelessWidget {
  const LanguageSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

  /// Each language named in itself; the selected one carries a check.
  static const List<(String, String)> _locales = <(String, String)>[
    ('en', 'English'),
    ('vi', 'Tiếng Việt'),
    ('ar', 'العربية'),
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final currentLocale = controller.settings.locale;
    return settingsScrollPage(
      context,
      embedded: embedded,
      child: BistreSettingsSection(
        anchorKey: 'appearance.language',
        title: l10n.t(L10nKey.settingsLanguageHeading),
        children: [
          for (final (code, name) in _locales)
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 6,
                vertical: 2,
              ),
              child: SettingsOptionTile(
                label: name,
                selected: currentLocale == code,
                onTap: () => controller.syncLocale(code),
              ),
            ),
        ],
      ),
    );
  }
}
