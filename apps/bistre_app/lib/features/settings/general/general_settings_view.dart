import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart'
    show SettingsControllerListenerMixin, SettingsHubMixin;
import '../shared/settings_rows.dart';

/// Settings > General: Profile, Language, Shortcuts drill-down, Chat behavior,
/// and OS notifications/tray controls rendered via [SchemaSettingsSheet].
class GeneralSettingsView extends StatefulWidget {
  const GeneralSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
    this.shortcutsBuilder,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;
  final Widget Function(FolioController controller)? shortcutsBuilder;

  @override
  State<GeneralSettingsView> createState() => _GeneralSettingsViewState();
}

class _GeneralSettingsViewState extends State<GeneralSettingsView>
    with
        SettingsControllerListenerMixin<GeneralSettingsView>,
        SettingsHubMixin<GeneralSettingsView, bool> {
  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.general;
  @override
  void onListenedControllerChanged() {
    if (mounted) syncHubTarget();
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  @override
  bool? resolveHubPage(String? sec, String? anc) {
    if (widget.shortcutsBuilder != null &&
        (sec == 'shortcuts' ||
            (anc?.startsWith('appearance.shortcuts') ?? false))) {
      return true;
    }
    if (sec != null || (anc?.isNotEmpty ?? false)) closeSubpage();
    return null;
  }

  @override
  void initState() {
    super.initState();
    syncHubTarget(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant GeneralSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    syncHubTarget();
  }

  @override
  void dispose() {
    disposeHub();
    super.dispose();
  }

  Future<void> _pickProfileAvatar(BistreLocalizationController l10n) async {
    final chosen = await BistreHostBridge.pickLocalFile(
      title: l10n.t(L10nKey.settingsProfileAvatar),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen?.isNotEmpty ?? false) {
      await widget.controller.setProfileAvatarPath(chosen!);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    return buildHubScrollView(
      context,
      top: 18,
      children: activeSubpage == true && widget.shortcutsBuilder != null
          ? [
              SettingsSubpageHeader(
                title: l10n.t(L10nKey.settingsTabShortcuts),
                onBack: closeSubpage,
                headingFocusNode: subpageHeadingFocus,
              ),
              widget.shortcutsBuilder!(ctrl),
            ]
          : [
              SettingsTwoColumnBand(
                start: bistreColumn(
                  [
                    SchemaSettingsSheet(
                      controller: ctrl,
                      sectionIds: const ['general.profile', 'general.language'],
                      sectionExtraChildren: {
                        'general.profile': [_buildAvatarRow(l10n, ctrl)],
                      },
                    ),
                    if (widget.shortcutsBuilder != null)
                      BistreSettingsSection(
                        children: [
                          SettingsDrilldownRow(
                            key: const ValueKey<String>(
                              'general_shortcuts_row',
                            ),
                            anchorKey: 'appearance.shortcuts',
                            icon: BistreUiIcon.keyboard,
                            label: l10n.t(L10nKey.settingsTabShortcuts),
                            onTap: () => openSubpage(true),
                          ),
                        ],
                      ),
                  ],
                  spacing: isPhoneWidth(context) || textScaleOf(context) >= 1.5
                      ? 14.0
                      : 20.0,
                ),
                end: SchemaSettingsSheet(
                  controller: ctrl,
                  sectionIds: const [
                    'general.behavior',
                    'general.rendering',
                    'general.desktop',
                  ],
                  rowBottomBuilders: {
                    'desktop_notify_sound': (_) => EngravedButton(
                      label: l10n.t(L10nKey.settingsDesktopNotifyPreview),
                      compact: true,
                      onPressed: () => unawaited(
                        (BistreHostBridge.desktop?.playNotificationSound() ??
                                Future<bool>.value(false))
                            .then((ok) {
                              if (!ok && !ctrl.session.disposed) {
                                ctrl.showToast(
                                  L10nKey.toastNotificationSoundFailed,
                                  tone: ToastTone.error,
                                );
                              }
                            }),
                      ),
                    ).align(AlignmentDirectional.centerStart),
                  },
                ),
              ),
            ],
    );
  }

  Widget _buildAvatarRow(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, avatar = ctrl.profileAvatarPath;
    return BistreSettingRow(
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
            onPressed: () => unawaited(_pickProfileAvatar(l10n)),
          ),
          if (avatar.isNotEmpty)
            EngravedButton(
              label: tr(L10nKey.settingsProfileAvatarClear),
              compact: true,
              onPressed: () => unawaited(ctrl.setProfileAvatarPath('')),
            ),
        ],
      ),
    );
  }
}
