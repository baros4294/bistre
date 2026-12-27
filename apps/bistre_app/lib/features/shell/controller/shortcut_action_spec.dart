import '../../../l10n/l10n_keys.g.dart';

/// Canonical keyboard shortcut action identifiers and default combos.
class ShortcutActionSpec {
  const ShortcutActionSpec({
    required this.id,
    required this.labelKey,
    required this.defaultCombo,
  });

  const ShortcutActionSpec._(this.id, this.labelKey, this.defaultCombo);

  final String id, defaultCombo;
  final L10nKey labelKey;

  static const List<ShortcutActionSpec> defaults = <ShortcutActionSpec>[
    ShortcutActionSpec._('palette', L10nKey.shortcutPalette, 'Ctrl+K'),
    ShortcutActionSpec._('new_chat', L10nKey.shortcutNewFolio, 'Ctrl+N'),
    ShortcutActionSpec._('sidebar', L10nKey.shortcutSidebar, 'Ctrl+B'),
    ShortcutActionSpec._('settings', L10nKey.shortcutSettings, 'Ctrl+,'),
    ShortcutActionSpec._('find_in_chat', L10nKey.shortcutFindInChat, 'Ctrl+F'),
    ShortcutActionSpec._('search', L10nKey.shortcutSearch, 'Ctrl+Shift+F'),
    ShortcutActionSpec._('theme', L10nKey.shortcutTheme, 'Ctrl+Shift+L'),
    ShortcutActionSpec._('shortcuts', L10nKey.shortcutShortcuts, 'Ctrl+/'),
    ShortcutActionSpec._(
      'jump_prompt',
      L10nKey.shortcutJumpPrompt,
      'Ctrl+Alt+G',
    ),
    ShortcutActionSpec._('stop_reply', L10nKey.shortcutStopReply, 'Ctrl+.'),
    ShortcutActionSpec._(
      'toggle_plan_mode',
      L10nKey.shortcutTogglePlanMode,
      'Ctrl+Shift+P',
    ),
  ];
}
