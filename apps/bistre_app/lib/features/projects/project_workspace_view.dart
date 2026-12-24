import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../settings/shell/settings_helpers.dart';
import '../shell/controller/folio_controller.dart';
import 'shared_memory_section.dart';
import 'shared_project_config.dart';
import 'shared_schedule_section.dart';

/// Single top bar rendered when a Project Workspace hub is open.
class ProjectWorkspaceHeader extends StatelessWidget {
  const ProjectWorkspaceHeader({
    super.key,
    required this.project,
    required this.controller,
    required this.sidebarButton,
  });

  final EngineProject project;
  final FolioController controller;
  final Widget sidebarButton;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context), folder = project.folderPath.trim();
    return BistreSpacing.xy(
          phone ? BistreSpacing.s12 : BistreSpacing.s16,
          BistreSpacing.s8,
        )
        .pad(
          bistreRow(
            [
              sidebarButton,
              BistreUiIcon.folder.glyph(17, t.inkSecondary),
              bistreRow(
                [
                  InkText.title(
                    project.name,
                    color: t.inkPrimary,
                    singleLine: true,
                    isHeader: false,
                  ).flexible,
                  if (!phone && folder.isNotEmpty)
                    InkText.compact(
                      bidiIsolateLtr(folder),
                      color: t.inkMuted,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ).flexible,
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ).exp,
              EngravedButton(
                label: l.t(L10nKey.sidebarNewFolio),
                icon: BistreUiIcon.plus,
                primary: true,
                compact: phone,
                onPressed: () =>
                    unawaited(controller.createChatInProject(project.id)),
              ),
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
        )
        .constrain(minHeight: 56);
  }
}

/// Dedicated Project Workspace hub rendered in the main canvas when a project is selected.
class ProjectWorkspaceView extends StatefulWidget {
  const ProjectWorkspaceView({
    super.key,
    required this.controller,
    required this.project,
  });

  final FolioController controller;
  final EngineProject project;

  @override
  State<ProjectWorkspaceView> createState() => _ProjectWorkspaceViewState();
}

class _ProjectWorkspaceViewState extends State<ProjectWorkspaceView> {
  final SettingsTextFields _fields = SettingsTextFields(2);
  String _folderPath = '';
  bool _settingsExpanded = false, _nameRequiredError = false;
  EngineWorkspaceHooksStatus? _hooks;

  @override
  void initState() {
    super.initState();
    _loadProject(widget.project);
  }

  @override
  void didUpdateWidget(covariant ProjectWorkspaceView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.project;
    if (oldWidget.project.id != next.id) {
      _settingsExpanded = false;
      _loadProject(next);
    } else if (oldWidget.project != next &&
        !isImeComposing(_fields.ctrls[0].value) &&
        !isImeComposing(_fields.ctrls[1].value)) {
      _loadProject(next);
    }
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _loadProject(EngineProject p) {
    _fields.ctrls[0].text = p.name;
    _fields.ctrls[1].text = p.instructions;
    _folderPath = p.folderPath;
    _nameRequiredError = false;
    _hooks = null;
    unawaited(_loadHooks(p.id, p.folderPath));
  }

  Future<void> _loadHooks(String projectId, String folder) async {
    final hooks = await widget.controller.projectHooks(folder);
    if (mounted && widget.project.id == projectId)
      setState(() => _hooks = hooks);
  }

  Future<void> _saveConfig() async {
    if (_fields.ctrls[0].text.trim().isEmpty) {
      setState(() => _nameRequiredError = true);
      _fields.focus[0].requestFocus();
      return;
    }
    final p = widget.project;
    final saved = await widget.controller.saveProject(
      EngineProject(
        id: p.id,
        name: _fields.ctrls[0].text,
        folderPath: _folderPath,
        instructions: _fields.ctrls[1].text,
        createdAtMs: p.createdAtMs,
      ),
    );
    if (saved != null && mounted) _loadProject(saved);
  }

  Future<void> _pickFolder(BistreLocalizationController l) async {
    final picked = await BistreDesktopHost.pickLocalFolder(
      title: l.t(L10nKey.settingsProjectsFolder),
    );
    if (picked == null || !mounted) return;
    setState(() => _folderPath = picked);
    unawaited(_loadHooks(widget.project.id, picked));
  }

  Future<void> _approveHooks() async {
    final h = _hooks;
    if (h == null) return;
    await widget.controller.approveProjectHooks(
      widget.project.folderPath,
      h.digest,
    );
    await _loadHooks(widget.project.id, widget.project.folderPath);
  }

  Widget _section(
    BistreThemeData t,
    String title,
    List<Widget> body, {
    String? trailing,
  }) => bistreColumn([
    BistreSpacing.only(b: BistreSpacing.s8).pad(
      bistreRow(
        [
          InkText.title(title, color: t.inkPrimary).exp,
          if (trailing != null) InkText.caption(trailing, color: t.inkMuted),
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
    ),
    const FolioDivider(),
    ...body,
  ]);

  Widget _chatRow(BistreThemeData t, EngineThread th) => BistreInteractive(
    semanticsLabel: th.title,
    onTap: () => unawaited(widget.controller.selectThread(th.id)),
    builder: (_, hovered, _) => bistrePanel(
      hovered ? t.hoverTint : null,
      radius: BistreRadius.control,
      padding: BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s12),
      child: bistreRow(
        [
          BistreUiIcon.chat.glyph(15, t.inkMuted),
          InkText.compact(
            th.title,
            color: t.inkPrimary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ).exp,
          BistreUiIcon.chevronEnd.glyph(14, t.inkMuted),
        ],
        spacing: BistreSpacing.s12,
        max: true,
      ),
    ).constrain(minHeight: minTapTarget),
  );

  Widget _buildConfigHeader(BistreThemeData t, BistreLocalizationController l) {
    final folder = widget.project.folderPath.trim(), hooks = _hooks;
    Widget badge(String label) => bistrePanel(
      t.bgSurface,
      radius: BistreRadius.chip,
      border: t.borderHairline,
      padding: BistreSpacing.xy(BistreSpacing.s8, 2),
      child: InkText.caption(label, color: t.inkSecondary),
    );
    return BistreInteractive(
      semanticsLabel: l.t(L10nKey.projectWorkspaceSettings),
      expanded: _settingsExpanded,
      onTap: () => setState(() => _settingsExpanded = !_settingsExpanded),
      builder: (_, hovered, _) => bistrePanel(
        hovered ? t.hoverTint : null,
        radius: BistreRadius.control,
        padding: BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s12),
        child: bistreRow(
          [
            bistreWrap(
              [
                InkText.title(
                  l.t(L10nKey.projectWorkspaceSettings),
                  color: t.inkPrimary,
                  isHeader: false,
                ),
                if (folder.isNotEmpty)
                  InkText.compact(bidiIsolateLtr(folder), color: t.inkMuted),
                if (widget.project.instructions.trim().isNotEmpty)
                  badge(l.t(L10nKey.projectWorkspaceInstructionsSet)),
                if (hooks != null)
                  badge(
                    l.t(
                      hooks.approved
                          ? L10nKey.settingsAgentHooksAllowed
                          : L10nKey.settingsAgentHooksPending,
                    ),
                  ),
              ],
              spacing: BistreSpacing.s8,
              runSpacing: BistreSpacing.s4,
              center: true,
            ).exp,
            (_settingsExpanded
                    ? BistreUiIcon.chevronUp
                    : BistreUiIcon.chevronDown)
                .glyph(15, t.inkMuted),
          ],
          spacing: BistreSpacing.s8,
          max: true,
        ),
      ).constrain(minHeight: minTapTarget),
    );
  }

  Widget _buildConfigBody(
    BuildContext context,
    BistreLocalizationController l,
  ) => BistreSpacing.only(t: BistreSpacing.s12, b: BistreSpacing.s16).pad(
    bistreColumn([
      buildProjectConfigFields(
        context,
        fields: _fields,
        folderPath: _folderPath,
        nameRequiredError: _nameRequiredError,
        hooks: _hooks,
        onNameChanged: (_) {
          if (_nameRequiredError && _fields.ctrls[0].text.trim().isNotEmpty) {
            setState(() => _nameRequiredError = false);
          }
        },
        onInstructionsChanged: (_) {},
        onSubmitName: () => unawaited(_saveConfig()),
        onChooseFolder: () => unawaited(_pickFolder(l)),
        onClearFolder: () => setState(() => _folderPath = ''),
        onAllowHooks: () => unawaited(_approveHooks()),
      ),
      BistreActionBar(
        primary: EngravedButton(
          label: l.t(L10nKey.settingsAssistantsSaveAction),
          primary: true,
          onPressed: () => unawaited(_saveConfig()),
        ),
      ),
    ], spacing: BistreSpacing.s12),
  );

  Widget _buildChatsSection(
    BistreThemeData t,
    BistreLocalizationController l,
    List<EngineThread> chats,
  ) => _section(
    t,
    l.t(L10nKey.projectWorkspaceChats),
    chats.isEmpty
        ? [
            BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s16).pad(
              bistreColumn(
                [
                  InkText.compact(
                    l.t(L10nKey.projectWorkspaceChatsEmpty),
                    color: t.inkMuted,
                  ),
                  EngravedButton(
                    label: l.t(L10nKey.sidebarProjectNewChat),
                    icon: BistreUiIcon.plus,
                    compact: true,
                    onPressed: () => unawaited(
                      widget.controller.createChatInProject(widget.project.id),
                    ),
                  ),
                ],
                spacing: BistreSpacing.s12,
                start: true,
              ),
            ),
          ]
        : [
            for (var i = 0; i < chats.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _chatRow(t, chats[i]),
            ],
          ],
    trailing: l.t(L10nKey.projectWorkspaceThreadCount, {'count': chats.length}),
  );

  Widget _buildConfigSection(
    BuildContext context,
    BistreThemeData t,
    BistreLocalizationController l,
  ) => bistreColumn([
    const FolioDivider(),
    _buildConfigHeader(t, l),
    DisclosureReveal(
      open: _settingsExpanded,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      child: _buildConfigBody(context, l),
    ),
    const FolioDivider(),
  ]);

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final ctrl = widget.controller, p = widget.project;
    final chats = [
      for (final th in ctrl.threads)
        if (th.workspaceId == p.id) th,
    ];
    final memories = [
      for (final m in ctrl.memoryEntries)
        if (m.scope == 'project' && m.scopeId == p.id) m,
    ];
    final jobs = [
      for (final j in ctrl.cronJobs)
        if (j.workspaceId == p.id) j,
    ];
    final gutter = isPhoneWidth(context)
        ? BistreSpacing.s16
        : BistreSpacing.s32;
    final rowPad = BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s12);
    return ScrollEdgeFade.singleChild(
      fadeColor: t.bgCanvas,
      padding: BistreSpacing.only(
        s: gutter,
        t: BistreSpacing.s24,
        e: gutter,
        b: BistreSpacing.s32,
      ),
      child: Align(
        alignment: AlignmentDirectional.topCenter,
        child: bistreColumn([
          _buildChatsSection(t, l, chats),
          _section(
            t,
            l.t(L10nKey.projectWorkspaceMemories),
            [
              SharedMemoryList(
                controller: ctrl,
                entries: memories,
                scope: 'project',
                scopeId: p.id,
                placeholder: l.t(L10nKey.projectWorkspaceMemoryPlaceholder, {
                  'name': p.name,
                }),
                emptyMessage: l.t(L10nKey.projectWorkspaceMemoriesEmpty),
                inputPadding: BistreSpacing.only(
                  t: BistreSpacing.s12,
                  b: BistreSpacing.s8,
                ),
                rowPadding: rowPad,
                withDividers: true,
              ),
            ],
            trailing: l.t(L10nKey.projectWorkspaceMemoryCount, {
              'count': memories.length,
            }),
          ),
          _section(t, l.t(L10nKey.automationsTitle), [
            SharedScheduleList(
              controller: ctrl,
              jobs: jobs,
              workspaceId: p.id,
              collapsibleForm: true,
              rowPadding: rowPad,
              formPadding: BistreSpacing.only(
                s: BistreSpacing.s8,
                e: BistreSpacing.s8,
                t: BistreSpacing.s8,
                b: BistreSpacing.s12,
              ),
              withDividers: true,
            ),
          ]),
          _buildConfigSection(context, t, l),
        ], spacing: BistreSpacing.s32).constrain(maxWidth: 720),
      ),
    );
  }
}
