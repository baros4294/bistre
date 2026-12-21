import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart' show SettingsInputActionBar;

/// Settings > Memory & Skills > Bistre's skills: the skills offered in every chat with tools
/// on, installed from a GitHub link, a folder, or a zip or `SKILL.md` file (a reinstall
/// replaces the skill of the same name), or saved from a reply; each can be removed.
class AppSkillsSection extends StatefulWidget {
  const AppSkillsSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AppSkillsSection> createState() => _AppSkillsSectionState();
}

class _AppSkillsSectionState extends State<AppSkillsSection> {
  final TextEditingController _linkCtrl = TextEditingController();
  final FocusNode _linkFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.ensureLibraryLoaded());
  }

  @override
  void dispose() {
    _linkCtrl.dispose();
    _linkFocus.dispose();
    super.dispose();
  }

  Future<void> _installLink() async {
    final ok = await widget.controller.installSkill(_linkCtrl.text);
    if (ok && mounted) _linkCtrl.clear();
  }

  Future<void> _installFolder(String title) async {
    final picked = await BistreDesktopHost.pickLocalFolder(title: title);
    if (picked != null && picked.isNotEmpty) {
      await widget.controller.installSkill(picked);
    }
  }

  Future<void> _installFile(String title) async {
    final picked = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: BistreLocalizations.of(context).t(L10nKey.fileFilterZip),
      filterSpec: '*.zip;SKILL.md',
    );
    if (picked != null && picked.isNotEmpty) {
      await widget.controller.installSkill(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final busy = ctrl.installingSkill;
    return BistreSettingsSection(
      anchorKey: 'agent.app_skills',
      title: l10n.t(L10nKey.skillsAppTitle),
      subtitle: l10n.t(L10nKey.skillsAppHint),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          child: SettingsInputActionBar(
            controller: _linkCtrl,
            focusNode: _linkFocus,
            placeholder: l10n.t(L10nKey.skillsLinkPlaceholder),
            actionLabel: l10n.t(L10nKey.skillsInstallLink),
            primaryAction: true,
            submitOnEnter: true,
            actionEnabled: !busy,
            responsive: true,
            onSubmit: () => unawaited(_installLink()),
            extraActions: [
              EngravedButton(
                label: l10n.t(L10nKey.skillsInstallFolder),
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.folder,
                  size: 12,
                  color: theme.inkSecondary,
                ),
                onPressed: busy
                    ? null
                    : () => unawaited(
                        _installFolder(l10n.t(L10nKey.skillsInstallFolder)),
                      ),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.skillsInstallFile),
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.paperclip,
                  size: 12,
                  color: theme.inkSecondary,
                ),
                onPressed: busy
                    ? null
                    : () => unawaited(
                        _installFile(l10n.t(L10nKey.skillsInstallFile)),
                      ),
              ),
            ],
          ),
        ),
        if (ctrl.appSkills.isEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
            child: InkText(
              l10n.t(L10nKey.skillsAppEmpty),
              role: InkTextRole.bodyCompact,
              color: theme.inkMuted,
            ),
          )
        else
          for (final sk in ctrl.appSkills)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                BistreSpacing.s16,
                12,
                10,
                12,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        InkText(sk.name, role: InkTextRole.labelStrong),
                        if (sk.description.isNotEmpty)
                          InkText(
                            sk.description,
                            role: InkTextRole.captionMeta,
                            color: theme.inkSecondary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  BistreSwitch(
                    value: ctrl.catalog.isSkillEnabled(sk.name),
                    semanticsLabel: l10n.t(
                      L10nKey.skillsToggleSemantics,
                      <String, Object?>{'name': sk.name},
                    ),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (enabled) => unawaited(
                      ctrl.setSkillEnabled(
                        slug:
                            ctrl.catalog.skillStateFor(sk.name)?.slug ??
                            sk.name,
                        enabled: enabled,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  BistreTwoPressConfirmButton.icon(
                    key: ValueKey<String>('skill_remove_${sk.path}'),
                    icon: BistreUiIcon.trash,
                    semanticsLabel: l10n.t(
                      L10nKey.skillsRemove,
                      <String, Object?>{'name': sk.name},
                    ),
                    confirmLabel: l10n.t(L10nKey.skillsRemoveConfirm),
                    onConfirmed: () => unawaited(ctrl.removeAppSkill(sk)),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}
