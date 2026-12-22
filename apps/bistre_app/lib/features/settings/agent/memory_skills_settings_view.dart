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
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'app_skills_section.dart';
import 'schedule_words.dart';

/// Unified Settings view (`SettingsTab.memory`) for:
/// 1. Cross-Chat Saved Memory (local SQLite `memory_entries`)
/// 2. Progressive-disclosure Workspace Skills (`SKILL.md`)
/// 3. Background Scheduled Tasks (`cron_jobs` owned by `bistre-daemon` / Android `WorkManager`).
class MemorySkillsSettingsView extends StatefulWidget {
  const MemorySkillsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

  @override
  State<MemorySkillsSettingsView> createState() =>
      _MemorySkillsSettingsViewState();
}

class _MemorySkillsSettingsViewState extends State<MemorySkillsSettingsView> {
  final SettingsTextFields _fields = SettingsTextFields(4);
  List<TextEditingController> get _ctrls => _fields.ctrls;
  List<FocusNode> get _focus => _fields.focus;

  String? _expandedSkillPath;
  String _expandedSkillBody = '';
  final List<L10nKey?> _cronErrors = [null, null];

  void _setCronErrors([L10nKey? schedule, L10nKey? prompt]) => setState(() {
    _cronErrors[0] = schedule;
    _cronErrors[1] = prompt;
  });

  void _clearCronErr(int i) {
    if (_cronErrors[i] != null) setState(() => _cronErrors[i] = null);
  }

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.controller.refreshMemorySkillsAndCron(
        workspaceRootPath: widget.controller.workspaceRootPath,
      ),
    );
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  Future<void> _saveMemory() async {
    final text = _ctrls[0].text.trim();
    if (text.isEmpty) return;
    widget.controller.clearDiagnostic();
    await widget.controller.addMemoryEntry(content: text);
    if (mounted && widget.controller.lastDiagnosticKey == null) {
      _ctrls[0].clear();
    }
  }

  Future<void> _addSchedule() async {
    final expr = _ctrls[2].text.trim();
    final prompt = _ctrls[3].text.trim();
    final scheduleErr = expr.isEmpty
        ? L10nKey.automationsScheduleRequired
        : null;
    final promptErr = prompt.isEmpty ? L10nKey.automationsPromptRequired : null;
    if (scheduleErr != null || promptErr != null) {
      _setCronErrors(scheduleErr, promptErr);
      _focus[scheduleErr != null ? 2 : 3].requestFocus();
      return;
    }
    final ctrl = widget.controller;
    final name = _ctrls[1].text.trim().isEmpty
        ? prompt.split('\n').first
        : _ctrls[1].text.trim();
    final beforeIds = ctrl.cronJobs.map((j) => j.id).toSet();
    final beforeCount = ctrl.cronJobs.length;
    ctrl.clearDiagnostic();
    await ctrl.createCronJob(name: name, scheduleExpr: expr, prompt: prompt);
    if (!mounted) return;
    final ok =
        ctrl.lastDiagnosticKey == null &&
        (ctrl.cronJobs.length > beforeCount ||
            ctrl.cronJobs.any((j) => !beforeIds.contains(j.id)));
    if (ok) {
      _setCronErrors();
      for (var i = 1; i < 4; i++) {
        _ctrls[i].clear();
      }
    } else {
      _setCronErrors(L10nKey.automationsInvalidSchedule);
      _focus[2].requestFocus();
    }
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
    if (mounted) {
      setState(() {
        _expandedSkillPath = skill.path;
        _expandedSkillBody = body;
      });
    }
  }

  static String _formatCronMeta(
    BistreLocalizationController l10n,
    EngineCronJob job,
    DateTime now,
  ) {
    final status = scheduleStatusInWords(l10n, job.lastStatus);
    return l10n.joinMeta(<String>[
      scheduleInWords(
        l10n,
        job.scheduleExpr,
        timezone: formatLocalTimezoneLabel(now),
        utcOffset: now.timeZoneOffset,
      ),
      if (status != null) status,
    ]);
  }

  static Widget _emptyNote(BistreThemeData theme, String text) =>
      (const EdgeInsetsDirectional.all(BistreSpacing.s16))
          .pad(InkText.compact(text, color: theme.inkMuted));

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final memories = ctrl.memoryEntries;
    final skills = ctrl.discoveredSkills;
    final jobs = ctrl.cronJobs;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: BistreSpacing.s24,
      children: [
        // 1. Cross-Chat Saved Memory: creation form cleanly separated from saved rows
        // by a 1px divider (zero nested card cages).
        BistreSettingsSection(
          anchorKey: 'agent.memory',
          title: l10n.t(L10nKey.memoryTitle),
          children: [
            (const EdgeInsetsDirectional.all(BistreSpacing.s16)).pad(
              SettingsInputActionBar(
                controller: _ctrls[0],
                focusNode: _focus[0],
                placeholder: l10n.t(L10nKey.memoryAddPlaceholder),
                actionLabel: l10n.t(L10nKey.memoryAddAction),
                primaryAction: true,
                submitOnEnter: true,
                responsive: true,
                narrowMaxLines: 3,
                onSubmit: () => unawaited(_saveMemory()),
              ),
            ),
            if (memories.isEmpty)
              _emptyNote(theme, l10n.t(L10nKey.memoryEmpty))
            else
              for (final mem in memories)
                BistreSpacing.steb(BistreSpacing.s16, 12, 10, 12).pad(
                  Row(
                    children: [
                      InkText.compact(mem.content, color: theme.inkPrimary).exp,
                      const SizedBox(width: 6),
                      BistreIconButton(
                        icon: mem.pinned
                            ? BistreUiIcon.pinFilled
                            : BistreUiIcon.pin,
                        size: 14,
                        dimension: 28,
                        color: mem.pinned ? theme.accentBrass : theme.inkMuted,
                        semanticsLabel: l10n.t(
                          mem.pinned ? L10nKey.memoryUnpin : L10nKey.memoryPin,
                          {'content': mem.content},
                        ),
                        onPressed: () =>
                            unawaited(ctrl.toggleMemoryPinned(mem)),
                      ),
                      BistreTwoPressConfirmButton.icon(
                        key: ValueKey('memory_delete_${mem.id}'),
                        icon: BistreUiIcon.trash,
                        semanticsLabel: l10n.t(L10nKey.memoryDelete, {
                          'content': mem.content,
                        }),
                        confirmLabel: l10n.t(L10nKey.memoryDeleteConfirm),
                        onConfirmed: () =>
                            unawaited(ctrl.deleteMemoryEntry(mem.id)),
                      ),
                    ],
                  ),
                ),
          ],
        ), // 2. Scheduled Tasks (Automations)
        BistreSettingsSection(
          anchorKey: 'agent.automations',
          title: l10n.t(L10nKey.automationsTitle),
          children: [
            (const EdgeInsetsDirectional.all(BistreSpacing.s16)).pad(
              LayoutBuilder(
                builder: (context, box) {
                  final narrow = box.maxWidth < BistreBreakpoints.compactPane;
                  final name = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsNameLabel),
                    controller: _ctrls[1],
                    focusNode: _focus[1],
                    placeholder: l10n.t(L10nKey.automationsNamePlaceholder),
                    onSubmitted: () => unawaited(_addSchedule()),
                  );
                  final schedule = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsScheduleLabel),
                    controller: _ctrls[2],
                    focusNode: _focus[2],
                    placeholder: l10n.t(L10nKey.automationsSchedulePlaceholder),
                    errorText: _cronErrors[0] == null
                        ? null
                        : l10n.t(_cronErrors[0]!),
                    onChanged: (_) => _clearCronErr(0),
                    onSubmitted: () => unawaited(_addSchedule()),
                  );
                  final prompt = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsPromptLabel),
                    controller: _ctrls[3],
                    focusNode: _focus[3],
                    placeholder: l10n.t(L10nKey.automationsPromptPlaceholder),
                    maxLines: 3,
                    errorText: _cronErrors[1] == null
                        ? null
                        : l10n.t(_cronErrors[1]!),
                    onChanged: (_) => _clearCronErr(1),
                    onSubmitted: () => unawaited(_addSchedule()),
                  );
                  final add = EngravedButton(
                    label: l10n.t(L10nKey.automationsAddAction),
                    primary: true,
                    compact: true,
                    onPressed: () => unawaited(_addSchedule()),
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10,
                    children: [
                      if (narrow) ...[
                        name,
                        const SizedBox(height: 10),
                        schedule,
                      ] else
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 10,
                          children: [
                            Expanded(flex: 2, child: name),
                            Expanded(flex: 3, child: schedule),
                          ],
                        ),
                      prompt,
                      add.align(
                        narrow
                            ? AlignmentDirectional.centerStart
                            : AlignmentDirectional.centerEnd,
                      ),
                    ],
                  );
                },
              ),
            ),
            if (jobs.isEmpty)
              _emptyNote(theme, l10n.t(L10nKey.automationsEmpty))
            else
              for (final job in jobs)
                BistreSettingRow(
                  label: job.name,
                  description: _formatCronMeta(l10n, job, ctrl.now()),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      BistreSwitch(
                        value: job.enabled,
                        semanticsLabel: job.name,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        onChanged: (enabled) =>
                            unawaited(ctrl.toggleCronJobEnabled(job, enabled)),
                      ),
                      const SizedBox(width: 6),
                      BistreTwoPressConfirmButton.icon(
                        key: ValueKey('cron_delete_${job.id}'),
                        icon: BistreUiIcon.trash,
                        semanticsLabel: l10n.t(L10nKey.automationsDelete, {
                          'name': job.name,
                        }),
                        confirmLabel: l10n.t(L10nKey.automationsDeleteConfirm),
                        onConfirmed: () =>
                            unawaited(ctrl.deleteCronJob(job.id)),
                      ),
                    ],
                  ),
                ),
          ],
        ), // 3. Progressive-Disclosure Workspace Skills (SKILL.md)
        BistreSettingsSection(
          anchorKey: 'agent.skills',
          title: l10n.t(L10nKey.skillsTitle),
          children: [
            if (skills.isEmpty)
              (const EdgeInsetsDirectional.all(BistreSpacing.s16)).pad(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    InkText.compact(
                      l10n.t(L10nKey.skillsEmpty),
                      color: theme.inkMuted,
                    ),
                    const SizedBox(height: 10),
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
                ),
              )
            else
              for (final sk in skills)
                BistreSpacing.xy(BistreSpacing.s16, 14).pad(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        spacing: 12,
                        children: [
                          PressFeedback(
                            pressScale: kRowPressScale,
                            hoverScale: 1,
                            child: PressableArea(
                              label: joinSemanticsLabel(
                                sk.name,
                                sk.description,
                              ),
                              expanded: _expandedSkillPath == sk.path,
                              onPressed: () => unawaited(_toggleSkill(sk)),
                              child: Row(
                                children: [
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    spacing: 2,
                                    children: [
                                      InkText.label(sk.name),
                                      if (sk.description.isNotEmpty)
                                        InkText.caption(
                                          sk.description,
                                          color: theme.inkSecondary,
                                        ),
                                    ],
                                  ).exp,
                                  const SizedBox(width: 8),
                                  (_expandedSkillPath == sk.path
                                          ? BistreUiIcon.chevronUp
                                          : BistreUiIcon.chevronDown)
                                      .glyph(13, theme.inkMuted),
                                ],
                              ),
                            ),
                          ).exp,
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
                        ],
                      ),
                      DisclosureReveal(
                        open:
                            _expandedSkillPath == sk.path &&
                            _expandedSkillBody.isNotEmpty,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const SizedBox(height: 8),
                            const FolioDivider(),
                            const SizedBox(height: 8),
                            SingleChildScrollView(
                              child: InkText(
                                _expandedSkillBody,
                                role: InkTextRole.codeBlock,
                                color: theme.inkSecondary,
                              ),
                            ).constrain(maxHeight: 200),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        AppSkillsSection(controller: ctrl),
      ],
    );
    return settingsScrollPage(
      context,
      embedded: widget.embedded,
      bottom: 32,
      child: content,
    );
  }
}
