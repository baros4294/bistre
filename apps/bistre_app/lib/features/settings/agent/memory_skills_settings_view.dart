import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import 'app_skills_section.dart';
import 'shared_memory_section.dart';
import 'shared_schedule_section.dart';

/// Dedicated section selector for [MemorySkillsSettingsView].
enum AgentLibrarySection { memory, schedules, skills }

/// Settings view for cross-chat saved memory, scheduled tasks, and skills.
class MemorySkillsSettingsView extends StatefulWidget {
  const MemorySkillsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
    this.section,
  });

  final FolioController controller;
  final bool embedded;
  final AgentLibrarySection? section;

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
      widget.controller.memoryCronController.refreshMemorySkillsAndCron(),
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
    final body = await widget.controller.memoryCronController.loadSkillBody(
      skill.path,
    );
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
    final memories = ctrl.memoryCronController.memoryEntries,
        skills = ctrl.memoryCronController.discoveredSkills,
        jobs = ctrl.memoryCronController.cronJobs;

    final sec = widget.section;
    final content = bistreColumn([
      if (sec == null || sec == AgentLibrarySection.memory)
        BistreSettingsSection(
          anchorKey: 'agent.memory',
          title: widget.embedded && sec != null
              ? ''
              : l10n.t(L10nKey.memoryTitle),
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
        ),
      if (sec == null || sec == AgentLibrarySection.schedules)
        BistreSettingsSection(
          anchorKey: 'agent.automations',
          title: widget.embedded && sec != null
              ? ''
              : l10n.t(L10nKey.automationsTitle),
          children: [
            SharedScheduleList(
              controller: ctrl,
              jobs: jobs,
              withDividers: true,
            ),
          ],
        ),
      if (sec == null || sec == AgentLibrarySection.skills) ...[
        // 3. Progressive-Disclosure Workspace Skills (SKILL.md)
        BistreSettingsSection(
          anchorKey: 'agent.skills',
          title: widget.embedded && sec != null
              ? ''
              : l10n.t(L10nKey.skillsTitle),
          children: [
            if (skills.isEmpty)
              _pad16.pad(
                FolioEmptyState.compact(
                  icon: BistreUiIcon.code,
                  title: l10n.t(L10nKey.skillsEmpty),
                  actionLabel: l10n.t(L10nKey.settingsAgentChooseFolder),
                  onAction: () async {
                    final picked = await BistreDesktopHost.pickLocalFolder(
                      title: l10n.t(L10nKey.settingsAgentWorkspaceDir),
                    );
                    if (picked != null && picked.isNotEmpty) {
                      await ctrl.threadWorkspaceController
                          .addAndActivateWorkspaceFolder(picked);
                    }
                  },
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
                                VSyncDisclosureChevron(
                                  open: _expandedSkillPath == sk.path,
                                  vertical: true,
                                  size: 13,
                                  color: theme.inkMuted,
                                  reduceMotionOverride:
                                      ctrl.reduceMotionOverride,
                                ),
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
                      reduceMotionOverride: ctrl.reduceMotionOverride,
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
