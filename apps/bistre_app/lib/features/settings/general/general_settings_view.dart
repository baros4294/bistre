import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../appearance/appearance_preferences_extra.dart';
import '../appearance/language_settings_view.dart';
import '../appearance/shortcuts_settings_view.dart';
import '../shell/settings_helpers.dart'
    show SettingsControllerListenerMixin, SettingsHubMixin, SettingsTextFields;
import '../shell/settings_rows.dart';

/// Settings > General: Profile, Language, Shortcuts drill-down, Chat behavior,
/// and OS notifications and tray controls.
class GeneralSettingsView extends StatefulWidget {
  const GeneralSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<GeneralSettingsView> createState() => _GeneralSettingsViewState();
}

class _GeneralSettingsViewState extends State<GeneralSettingsView>
    with
        SettingsControllerListenerMixin<GeneralSettingsView>,
        SettingsHubMixin<GeneralSettingsView, bool> {
  final SettingsTextFields _fields = SettingsTextFields(1);
  String _syncedName = '';

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.general;
  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _syncName();
    syncHubTarget();
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  @override
  bool? resolveHubPage(String? sec, String? anc) {
    if (sec == 'shortcuts' ||
        (anc != null && anc.startsWith('appearance.shortcuts'))) {
      return true;
    }
    if (sec != null || (anc != null && anc.isNotEmpty)) closeSubpage();
    return null;
  }

  @override
  void initState() {
    super.initState();
    _syncName(force: true);
    _fields.focus[0].addListener(() {
      if (!_fields.focus[0].hasFocus) _commitName();
    });
    syncHubTarget(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant GeneralSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _syncName(force: true);
    }
    syncHubTarget();
  }

  @override
  void deactivate() {
    _commitName();
    super.deactivate();
  }

  @override
  void dispose() {
    disposeHub();
    _fields.dispose();
    super.dispose();
  }

  void _syncName({bool force = false}) {
    final v = widget.controller.settings.userDisplayName;
    if (!force &&
        (v == _syncedName ||
            _fields.focus[0].hasFocus ||
            isImeComposing(_fields.ctrls[0].value))) {
      return;
    }
    _fields.ctrls[0].text = v;
    _syncedName = v;
  }

  void _commitName() {
    final name = _fields.ctrls[0].text.trim();
    if (name == widget.controller.settings.userDisplayName) return;
    _syncedName = name;
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(userDisplayName: name),
      ),
    );
  }

  Future<void> _pickProfileAvatar() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsProfileAvatar),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.setProfileAvatarPath(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return buildHubScrollView(
      context,
      top: 18,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BistreSpacing.s16,
          children: activeSubpage == true
              ? [
                  SettingsSubpageHeader(
                    title: l10n.t(L10nKey.settingsTabShortcuts),
                    onBack: closeSubpage,
                    headingFocusNode: subpageHeadingFocus,
                  ),
                  ShortcutsSettingsView(controller: ctrl, embedded: true),
                ]
              : [
                  _buildProfileSection(context, l10n, ctrl),
                  LanguageSettingsView(controller: ctrl, embedded: true),
                  BistreSettingsSection(
                    children: [
                      SettingsDrilldownRow(
                        key: const ValueKey<String>('general_shortcuts_row'),
                        anchorKey: 'appearance.shortcuts',
                        icon: BistreUiIcon.keyboard,
                        label: l10n.t(L10nKey.settingsTabShortcuts),
                        description: l10n.t(
                          L10nKey.settingsGeneralShortcutsHint,
                        ),
                        onTap: () => openSubpage(true),
                      ),
                    ],
                  ),
                  ...buildGeneralPreferenceSections(context, ctrl),
                ],
        ),
      ],
    );
  }

  Widget _buildProfileSection(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, avatar = ctrl.profileAvatarPath;
    return BistreSettingsSection(
      title: tr(L10nKey.settingsProfileSection),
      children: [
        SettingsInputRow(
          anchorKey: 'appearance.profile_name',
          label: tr(L10nKey.settingsProfileName),
          description: tr(L10nKey.settingsProfileNameHint),
          controller: _fields.ctrls[0],
          focusNode: _fields.focus[0],
          placeholder: tr(L10nKey.settingsProfileName),
          onSubmitted: _commitName,
        ),
        BistreSettingRow(
          anchorKey: 'appearance.profile_avatar',
          label: tr(L10nKey.settingsProfileAvatar),
          description: avatar.isNotEmpty ? avatar : null,
          trailing: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              UserAvatarThumb(path: avatar, size: 34),
              EngravedButton(
                label: tr(L10nKey.settingsProfileAvatarChoose),
                compact: true,
                onPressed: () => unawaited(_pickProfileAvatar()),
              ),
              if (avatar.isNotEmpty)
                EngravedButton(
                  label: tr(L10nKey.settingsProfileAvatarClear),
                  compact: true,
                  onPressed: () => unawaited(ctrl.setProfileAvatarPath('')),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
