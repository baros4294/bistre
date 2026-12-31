import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerToolbar;
import '../shared/settings_rows.dart' show SettingsInputActionBar;

/// Settings > Memory > Bistre's skills: the skills offered in every chat with tools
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
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  String _filterQuery = '';
  FuzzySearchIndex<EngineSkillIndex>? _skillIndex;
  int _skillIndexSig = 0;

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.libraryController.ensureLibraryLoaded());
  }

  @override
  void dispose() {
    _linkCtrl.dispose();
    _linkFocus.dispose();
    _filterCtrl.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  List<EngineSkillIndex> _filterSkills(List<EngineSkillIndex> skills) {
    if (_filterQuery.trim().isEmpty) return skills;
    final sig = Object.hashAll([
      for (final s in skills) Object.hash(s.path, s.name, s.description),
    ]);
    if (_skillIndex == null || _skillIndexSig != sig) {
      _skillIndexSig = sig;
      _skillIndex = FuzzySearchIndex<EngineSkillIndex>(
        skills,
        fieldsOf: (s) => <String>[s.name, s.description, s.path],
      );
    }
    return _skillIndex!.search(_filterQuery);
  }

  Future<void> _installLink() async {
    final ok = await widget.controller.libraryController.installSkill(
      _linkCtrl.text,
    );
    if (ok && mounted) _linkCtrl.clear();
  }

  Future<void> _installFolder(String title) async {
    final picked = await BistreDesktopHost.pickLocalFolder(title: title);
    if (picked != null && picked.isNotEmpty) {
      await widget.controller.libraryController.installSkill(picked);
    }
  }

  Future<void> _installFile(String title) async {
    final picked = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: BistreLocalizations.of(context).t(L10nKey.fileFilterZip),
      filterSpec: '*.zip;SKILL.md',
    );
    if (picked != null && picked.isNotEmpty) {
      await widget.controller.libraryController.installSkill(picked);
    }
  }

  void _clearFilter() {
    _filterCtrl.clear();
    setState(() => _filterQuery = '');
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final busy = ctrl.libraryController.installingSkill;
    final appSkills = ctrl.libraryController.appSkills;
    final filtered = _filterSkills(appSkills);
    return BistreSettingsSection(
      anchorKey: 'agent.app_skills',
      title: l10n.t(L10nKey.skillsAppTitle),
      subtitle: l10n.t(L10nKey.skillsAppHint),
      children: [
        BistreSpacing.xy(BistreSpacing.s4, 14).pad(
          SettingsInputActionBar(
            controller: _linkCtrl,
            focusNode: _linkFocus,
            placeholder: l10n.t(L10nKey.skillsLinkPlaceholder),
            actionLabel: l10n.t(L10nKey.skillsInstallLink),
            primaryAction: true,
            submitOnEnter: true,
            actionEnabled: !busy,
            responsive: true,
            technical: true,
            onSubmit: () => unawaited(_installLink()),
            extraActions: [
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(L10nKey.skillsInstallFolder),
                  compact: true,
                  icon: BistreUiIcon.folder,
                  iconSize: 12,
                  onPressed: busy
                      ? null
                      : () => unawaited(
                          _installFolder(l10n.t(L10nKey.skillsInstallFolder)),
                        ),
                ),
              ),
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(L10nKey.skillsInstallFile),
                  compact: true,
                  icon: BistreUiIcon.paperclip,
                  iconSize: 12,
                  onPressed: busy
                      ? null
                      : () => unawaited(
                          _installFile(l10n.t(L10nKey.skillsInstallFile)),
                        ),
                ),
              ),
            ],
          ),
        ),
        if (appSkills.length > 3)
          BistreSpacing.xy(BistreSpacing.s4, 10).pad(
            SettingsLedgerToolbar(
              searchInputKey: const Key('app_skills_search_input'),
              searchController: _filterCtrl,
              searchFocusNode: _filterFocus,
              visibleCount: filtered.length,
              totalCount: appSkills.length,
              isFiltered: _filterQuery.trim().isNotEmpty,
              onSearchChanged: (q) => setState(() => _filterQuery = q),
              onSearchClear: _clearFilter,
            ),
          ),
        if (appSkills.isEmpty)
          FolioEmptyState.compact(
            icon: BistreUiIcon.bookOpen,
            title: l10n.t(L10nKey.skillsAppEmpty),
          )
        else if (filtered.isEmpty)
          FolioEmptyState.compact(
            icon: BistreUiIcon.search,
            title: l10n.t(L10nKey.commonNoMatches),
            actionLabel: l10n.t(L10nKey.settingsClearSearch),
            onAction: _clearFilter,
            announce: true,
          )
        else
          for (final sk in filtered)
            BistreSpacing.xy(BistreSpacing.s4, 12).pad(
              bistreRow(
                [
                  bistreColumn([
                    InkText.label(sk.name),
                    if (sk.description.isNotEmpty)
                      InkText.caption(
                        sk.description,
                        color: theme.inkSecondary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ], start: true).exp,
                  buildSkillEnableSwitch(ctrl, l10n, sk.name),
                  AdaptiveTapTarget(
                    compact: true,
                    child: BistreTwoPressConfirmButton.icon(
                      key: ValueKey('skill_remove_${sk.path}'),
                      semanticsLabel: l10n.t(L10nKey.skillsRemove, {
                        'name': sk.name,
                      }),
                      confirmLabel: l10n.t(L10nKey.skillsRemoveConfirm),
                      onConfirmed: () =>
                          unawaited(ctrl.libraryController.removeAppSkill(sk)),
                    ),
                  ),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
            ),
      ],
    );
  }
}

/// Shared enable/disable switch for an installed or workspace skill row.
Widget buildSkillEnableSwitch(
  FolioController ctrl,
  BistreLocalizationController l10n,
  String skillName,
) => BistreSwitch(
  value: ctrl.catalog.isSkillEnabledGlobal(skillName),
  semanticsLabel: l10n.t(L10nKey.skillsToggleSemantics, {'name': skillName}),
  reduceMotionOverride: ctrl.reduceMotionOverride,
  onChanged: (enabled) => unawaited(
    ctrl.memoryCronController.setSkillEnabled(
      slug: ctrl.catalog.skillStateFor(skillName)?.slug ?? skillName,
      enabled: enabled,
    ),
  ),
);
