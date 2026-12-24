import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../projects/shared_memory_section.dart';
import '../../projects/shared_schedule_section.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import 'app_skills_section.dart';

/// Unified Settings view (`SettingsTab.memory`) for:
/// 1. Cross-Chat Saved Memory (local SQLite `memory_entries`)
/// 2. Progressive-disclosure Workspace Skills (`SKILL.md`)
/// 3. Background Scheduled Tasks (`cron_jobs` owned by `bistre-daemon` / Android `WorkManager`).
class MemorySkillsSettingsView extends StatefulWidget {
  const MemorySkillsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
    this.showMemory = true,
    this.showSkills = true,
  });

  final FolioController controller;
  final bool embedded;
  final bool showMemory;
  final bool showSkills;

  @override
  State<MemorySkillsSettingsView> createState() =>
      _MemorySkillsSettingsViewState();
}

class _MemorySkillsSettingsViewState extends State<MemorySkillsSettingsView> {
  String? _expandedSkillPath;
  String _expandedSkillBody = '';

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.controller.refreshMemorySkillsAndCron(
        workspaceRootPath: widget.controller.workspaceRootPath,
      ),
    );
  }

  Future<void> _toggleSkill(EngineSkillIndex skill) async {
    if (_expandedSkillPath == skill.path) {
      setState(() {
        _expandedSkillPath = null;
        _expandedSkillBody = '';
      });
      return;
    }
    final body = await widget.controller.loadSkillBody(skill.path);
    if (!mounted) return;
    setState(() {
      _expandedSkillPath = skill.path;
      _expandedSkillBody = body;
    });
  }

  static const _pad16 = EdgeInsetsDirectional.all(BistreSpacing.s16);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller;
    final memories = ctrl.memoryEntries,
        skills = ctrl.discoveredSkills,
        jobs = ctrl.cronJobs;

    final content = bistreColumn([
      if (widget.showMemory) ...[
        // 1. Cross-Chat Saved Memory: creation form cleanly separated from saved rows
        // by a 1px divider (zero nested card cages).
        BistreSettingsSection(
          anchorKey: 'agent.memory',
          title: l10n.t(L10nKey.memoryTitle),
          children: [
            SharedMemoryList(
              controller: ctrl,
              entries: memories,
              placeholder: l10n.t(L10nKey.memoryAddPlaceholder),
              emptyMessage: l10n.t(L10nKey.memoryEmpty),
              withDividers: true,
              divideInput: true,
            ),
          ],
        ), // 2. Scheduled Tasks (Automations)
        BistreSettingsSection(
          anchorKey: 'agent.automations',
          title: l10n.t(L10nKey.automationsTitle),
          children: [
            SharedScheduleList(
              controller: ctrl,
              jobs: jobs,
              withDividers: true,
            ),
          ],
        ),
      ],
      if (widget.showSkills) ...[
        // 3. Progressive-Disclosure Workspace Skills (SKILL.md)
        BistreSettingsSection(
          anchorKey: 'agent.skills',
          title: l10n.t(L10nKey.skillsTitle),
          children: [
            if (skills.isEmpty)
              _pad16.pad(
                bistreColumn(
                  [
                    InkText.compact(
                      l10n.t(L10nKey.skillsEmpty),
                      color: theme.inkMuted,
                    ),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsAgentChooseFolder),
                      compact: true,
                      onPressed: () async {
                        final picked = await BistreDesktopHost.pickLocalFolder(
                          title: l10n.t(L10nKey.settingsAgentWorkspaceDir),
                        );
                        if (picked != null && picked.isNotEmpty) {
                          await ctrl.setWorkspaceRootPath(picked);
                          await ctrl.refreshMemorySkillsAndCron(
                            workspaceRootPath: picked,
                          );
                        }
                      },
                    ),
                  ],
                  spacing: 10,
                  start: true,
                ),
              )
            else
              for (final sk in skills)
                BistreSpacing.xy(BistreSpacing.s16, 14).pad(
                  bistreColumn([
                    Row(
                      spacing: 12,
                      children: [
                        PressFeedback(
                          pressScale: kRowPressScale,
                          hoverScale: 1,
                          child: PressableArea(
                            label: joinSemanticsLabel(sk.name, sk.description),
                            expanded: _expandedSkillPath == sk.path,
                            onPressed: () => unawaited(_toggleSkill(sk)),
                            child: Row(
                              spacing: 8,
                              children: [
                                bistreColumn(
                                  [
                                    InkText.label(sk.name),
                                    if (sk.description.isNotEmpty)
                                      InkText.caption(
                                        sk.description,
                                        color: theme.inkSecondary,
                                      ),
                                  ],
                                  spacing: 2,
                                  start: true,
                                ).exp,
                                (_expandedSkillPath == sk.path
                                        ? BistreUiIcon.chevronUp
                                        : BistreUiIcon.chevronDown)
                                    .glyph(13, theme.inkMuted),
                              ],
                            ),
                          ),
                        ).exp,
                        buildSkillEnableSwitch(ctrl, l10n, sk.name),
                      ],
                    ),
                    DisclosureReveal(
                      open:
                          _expandedSkillPath == sk.path &&
                          _expandedSkillBody.isNotEmpty,
                      child: bistreColumn([
                        BistreSpacing.xy(0, 8).pad(const FolioDivider()),
                        SingleChildScrollView(
                          child: InkText(
                            _expandedSkillBody,
                            role: InkTextRole.codeBlock,
                            color: theme.inkSecondary,
                          ),
                        ).constrain(maxHeight: 200),
                      ]),
                    ),
                  ], start: true),
                ),
          ],
        ),
        AppSkillsSection(controller: ctrl),
      ],
    ], spacing: BistreSpacing.s24);
    return settingsScrollPage(
      context,
      embedded: widget.embedded,
      bottom: 32,
      child: content,
    );
  }
}
