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
  final TextEditingController _memContentCtrl = TextEditingController();
  final FocusNode _memContentFocus = FocusNode();
  final TextEditingController _cronNameCtrl = TextEditingController();
  final FocusNode _cronNameFocus = FocusNode();
  final TextEditingController _cronExprCtrl = TextEditingController();
  final FocusNode _cronExprFocus = FocusNode();
  final TextEditingController _cronPromptCtrl = TextEditingController();
  final FocusNode _cronPromptFocus = FocusNode();

  String? _expandedSkillPath;
  String _expandedSkillBody = '';
  L10nKey? _cronError;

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
    disposeNotifiers(<ChangeNotifier>[
      _memContentCtrl,
      _cronNameCtrl,
      _cronExprCtrl,
      _cronPromptCtrl,
      _memContentFocus,
      _cronNameFocus,
      _cronExprFocus,
      _cronPromptFocus,
    ]);
    super.dispose();
  }

  Future<void> _saveMemory() async {
    final text = _memContentCtrl.text.trim();
    if (text.isEmpty) return;
    widget.controller.clearDiagnostic();
    await widget.controller.addMemoryEntry(content: text);
    if (mounted && widget.controller.lastDiagnosticKey == null) {
      _memContentCtrl.clear();
    }
  }

  Future<void> _addSchedule() async {
    final expr = _cronExprCtrl.text.trim();
    final prompt = _cronPromptCtrl.text.trim();
    if (expr.isEmpty || prompt.isEmpty) {
      setState(() => _cronError = L10nKey.diagValidationInvalidInput);
      return;
    }
    final ctrl = widget.controller;
    final name = _cronNameCtrl.text.trim().isEmpty
        ? prompt.split('\n').first
        : _cronNameCtrl.text.trim();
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
      setState(() => _cronError = null);
      _cronNameCtrl.clear();
      _cronExprCtrl.clear();
      _cronPromptCtrl.clear();
    } else {
      setState(() => _cronError = L10nKey.automationsInvalidSchedule);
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

  static Widget _emptyNote(BistreThemeData theme, String text) => Padding(
    padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
    child: InkText(text, role: InkTextRole.bodyCompact, color: theme.inkMuted),
  );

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
      children: [
        // 1. Cross-Chat Saved Memory: creation form cleanly separated from saved rows
        // by a 1px divider (zero nested card cages).
        BistreSettingsSection(
          anchorKey: 'agent.memory',
          title: l10n.t(L10nKey.memoryTitle),
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: SettingsInputActionBar(
                controller: _memContentCtrl,
                focusNode: _memContentFocus,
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
                        child: InkText(
                          mem.content,
                          role: InkTextRole.bodyCompact,
                          color: theme.inkPrimary,
                        ),
                      ),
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
                        ),
                        onPressed: () =>
                            unawaited(ctrl.toggleMemoryPinned(mem)),
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.trash,
                        size: 14,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.memoryDelete),
                        onPressed: () =>
                            unawaited(ctrl.deleteMemoryEntry(mem.id)),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 2. Scheduled Tasks (Automations)
        BistreSettingsSection(
          anchorKey: 'agent.automations',
          title: l10n.t(L10nKey.automationsTitle),
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: LayoutBuilder(
                builder: (context, box) {
                  final narrow = box.maxWidth < BistreBreakpoints.compactPane;
                  void clearCronErr(String _) {
                    if (_cronError != null) setState(() => _cronError = null);
                  }

                  final name = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsNameLabel),
                    controller: _cronNameCtrl,
                    focusNode: _cronNameFocus,
                    placeholder: l10n.t(L10nKey.automationsNamePlaceholder),
                    onChanged: clearCronErr,
                    onSubmitted: () => unawaited(_addSchedule()),
                  );
                  final schedule = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsScheduleLabel),
                    controller: _cronExprCtrl,
                    focusNode: _cronExprFocus,
                    placeholder: l10n.t(L10nKey.automationsSchedulePlaceholder),
                    onChanged: clearCronErr,
                    onSubmitted: () => unawaited(_addSchedule()),
                  );
                  final prompt = SettingsLabeledInput(
                    label: l10n.t(L10nKey.automationsPromptLabel),
                    controller: _cronPromptCtrl,
                    focusNode: _cronPromptFocus,
                    placeholder: l10n.t(L10nKey.automationsPromptPlaceholder),
                    maxLines: 3,
                    onChanged: clearCronErr,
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
                    children: [
                      if (narrow) ...[
                        name,
                        const SizedBox(height: 10),
                        schedule,
                      ] else
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 2, child: name),
                            const SizedBox(width: 10),
                            Expanded(flex: 3, child: schedule),
                          ],
                        ),
                      const SizedBox(height: 10),
                      prompt,
                      if (_cronError case final err?)
                        SettingsInlineError(message: l10n.t(err)),
                      const SizedBox(height: 10),
                      Align(
                        alignment: narrow
                            ? AlignmentDirectional.centerStart
                            : AlignmentDirectional.centerEnd,
                        child: add,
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
                      BistreIconButton(
                        icon: BistreUiIcon.trash,
                        size: 14,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.automationsDelete),
                        onPressed: () => unawaited(ctrl.deleteCronJob(job.id)),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 3. Progressive-Disclosure Workspace Skills (SKILL.md)
        BistreSettingsSection(
          anchorKey: 'agent.skills',
          title: l10n.t(L10nKey.skillsTitle),
          children: [
            if (skills.isEmpty)
              Padding(
                padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    InkText(
                      l10n.t(L10nKey.skillsEmpty),
                      role: InkTextRole.bodyCompact,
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
                Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: BistreSpacing.s16,
                    vertical: 14,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      PressFeedback(
                        pressScale: kRowPressScale,
                        hoverScale: 1,
                        child: PressableArea(
                          label: sk.name,
                          expanded: _expandedSkillPath == sk.path,
                          onPressed: () => unawaited(_toggleSkill(sk)),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    InkText(
                                      sk.name,
                                      role: InkTextRole.labelStrong,
                                    ),
                                    if (sk.description.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      InkText(
                                        sk.description,
                                        role: InkTextRole.captionMeta,
                                        color: theme.inkSecondary,
                                      ),
                                    ],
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
                                        ctrl.catalog
                                            .skillStateFor(sk.name)
                                            ?.slug ??
                                        sk.name,
                                    enabled: enabled,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              BistreIcon(
                                _expandedSkillPath == sk.path
                                    ? BistreUiIcon.chevronUp
                                    : BistreUiIcon.chevronDown,
                                size: 13,
                                color: theme.inkMuted,
                              ),
                            ],
                          ),
                        ),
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
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 200),
                              child: SingleChildScrollView(
                                child: InkText(
                                  _expandedSkillBody,
                                  role: InkTextRole.codeBlock,
                                  color: theme.inkSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),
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
