import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../chat/markdown/code_wrap_scope.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import '../../chat/timeline/turn_timeline.dart';
import '../../chat/timeline/unified_thinking_tool_drawer.dart';
import '../controller/folio_controller.dart';

/// Side-by-side Split View secondary pane on wide desktop screens:
/// displays either a full-height file diff review or a reference chat thread.
class SplitSecondaryPane extends StatefulWidget {
  const SplitSecondaryPane({
    super.key,
    required this.controller,
    this.onQuoteSelection,
  });

  final FolioController controller;
  final ValueChanged<String>? onQuoteSelection;

  @override
  State<SplitSecondaryPane> createState() => _SplitSecondaryPaneState();
}

class _SplitSecondaryPaneState extends State<SplitSecondaryPane> {
  final CodeWrapOverrides _codeWrapOverrides = CodeWrapOverrides();
  String? _loadedThreadId;
  List<EngineNode> _nodes = const [];
  int _loadGen = 0;
  bool _diffSplitMode = true;

  @override
  void initState() {
    super.initState();
    _attachListeners(widget.controller);
    _syncNodes(forceReload: true);
  }

  @override
  void didUpdateWidget(SplitSecondaryPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _detachListeners(oldWidget.controller);
      _attachListeners(widget.controller);
    }
    _syncNodes();
  }

  @override
  void dispose() {
    _detachListeners(widget.controller);
    _codeWrapOverrides.dispose();
    super.dispose();
  }

  void _attachListeners(FolioController ctrl) {
    ctrl.threadLiveRevision.addListener(_onThreadRevision);
    ctrl.addListener(_onControllerChanged);
  }

  void _detachListeners(FolioController ctrl) {
    ctrl.threadLiveRevision.removeListener(_onThreadRevision);
    ctrl.removeListener(_onControllerChanged);
  }

  void _onThreadRevision() {
    final rev = widget.controller.threadLiveRevision.value;
    final tid = widget.controller.splitSecondaryThreadId;
    if (tid == null || rev.threadId != tid) return;
    _syncNodes(forceReload: true);
    if (mounted) setState(() {});
  }

  void _onControllerChanged() {
    _syncNodes();
    if (mounted) setState(() {});
  }

  void _syncNodes({bool forceReload = false}) {
    final ctrl = widget.controller;
    if (ctrl.splitDiffTarget != null) return;
    final tid = ctrl.splitSecondaryThreadId;
    if (tid == null || !ctrl.threads.any((t) => t.id == tid)) {
      if (_loadedThreadId != null || _nodes.isNotEmpty) {
        _loadGen++;
        _loadedThreadId = null;
        _nodes = const <EngineNode>[];
      }
      return;
    }
    if (tid == ctrl.activeThread?.id) {
      final live = ctrl.visibleBranchNodes;
      if (_loadedThreadId != tid || !identical(_nodes, live)) {
        _loadGen++;
        _loadedThreadId = tid;
        _nodes = live;
      }
      return;
    }
    if (!forceReload && tid == _loadedThreadId) return;
    if (tid != _loadedThreadId) _nodes = const <EngineNode>[];
    _loadedThreadId = tid;
    final gen = ++_loadGen;
    unawaited(
      ctrl.loadThreadPreviewNodes(tid).then((list) {
        if (mounted && gen == _loadGen && _loadedThreadId == tid) {
          setState(() => _nodes = list);
        }
      }),
    );
  }

  Widget _buildDiffHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    SplitDiffTarget target,
    double maxWidth,
  ) {
    final canSplit = maxWidth / textScaleOf(context) >= kSplitDiffMinWidth;
    return BistreSpacing.steb(14, 10, 10, 10).pad(
      Row(
        spacing: 8,
        children: [
          const BistreIcon.accent(BistreUiIcon.document, size: 14),
          InkText.label(
            target.filePath,
            singleLine: true,
            isHeader: true,
            textDirection: TextDirection.ltr,
          ).exp,
          if (canSplit)
            BistreSegmentedControl<bool>(
              key: const ValueKey<String>('split_diff_mode_toggle'),
              selected: _diffSplitMode,
              onSelected: (v) => setState(() => _diffSplitMode = v),
              options: <BistreSegmentedOption<bool>>[
                BistreSegmentedOption<bool>(
                  value: true,
                  label: l10n.t(L10nKey.toolDiffSplit),
                ),
                BistreSegmentedOption<bool>(
                  value: false,
                  label: l10n.t(L10nKey.toolDiffUnified),
                ),
              ],
            ),
          if (target.checkpointId case final cpId?)
            EngravedButton(
              key: const ValueKey<String>('split_diff_rewind_btn'),
              label: l10n.t(L10nKey.toolRewind),
              compact: true,
              leading: BistreUiIcon.rewind.glyph(12, theme.inkSecondary),
              onPressed: () => ctrl.openRewindMenu(checkpointId: cpId),
            ),
          bistreCloseButton(l10n.t(L10nKey.shellClose), ctrl.toggleSplitView),
        ],
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread? thread,
  ) {
    final options = [
      for (final t in ctrl.threads)
        BistreDropdownOption(value: t.id, label: t.title),
    ];
    return BistreSpacing.steb(14, 10, 10, 10).pad(
      Row(
        children: [
          const BistreIcon.accent(BistreUiIcon.sidebar, size: 14),
          const SizedBox(width: 8),
          (options.isEmpty
                  ? InkText.label(
                      l10n.t(L10nKey.paletteSplitView),
                      singleLine: true,
                      isHeader: true,
                    )
                  : BistreDropdown(
                      options: options,
                      selected: thread?.id ?? options.first.value,
                      alignStart: true,
                      semanticsLabel: l10n.t(L10nKey.threadSelectSplitView),
                      onSelected: (id) =>
                          ctrl.toggleSplitView(secondaryThreadId: id),
                    ).align(AlignmentDirectional.centerStart))
              .exp,
          const SizedBox(width: 6),
          if (thread != null && thread.id != ctrl.activeThread?.id) ...[
            EngravedButton(
              label: l10n.t(L10nKey.chatOpenHere),
              compact: true,
              onPressed: () => unawaited(ctrl.selectThread(thread.id)),
            ),
            const SizedBox(width: 6),
          ],
          bistreCloseButton(l10n.t(L10nKey.shellClose), ctrl.toggleSplitView),
        ],
      ),
    );
  }

  void _handleSaveCode(String code, String language) {
    if (!mounted) return;
    unawaited(
      widget.controller.saveCodeBlock(
        code,
        language,
        saveTitle: BistreLocalizations.of(context).t(L10nKey.chatCodeSave),
      ),
    );
  }

  Widget _buildMarkdown(FolioController ctrl, String markdown) {
    final prefs = ctrl.uiPrefs;
    return MarkdownFolioView(
      markdown: markdown,
      onCopyCode: ctrl.copyCode,
      onSaveCode: _handleSaveCode,
      onOpenLink: ctrl.openLink,
      renderMath: prefs.renderMathFormulas,
      foldCodeBlocks: prefs.autoCollapseCodeBlocks,
    );
  }

  Widget _buildSingleNodeCard(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineNode node,
  ) {
    if (node.role == 'compaction_summary') {
      return const EdgeInsetsDirectional.only(bottom: 10).pad(
        FolioSurface(
          tone: FolioTone.elevated,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Row(
                spacing: 6,
                children: [
                  BistreUiIcon.document.glyph(13, theme.accentBrass),
                  InkText.caption(
                    l10n.t(L10nKey.chatCompactedTitle),
                    color: theme.accentBrass,
                  ).exp,
                ],
              ),
              if (node.content.trim().isNotEmpty)
                _buildMarkdown(ctrl, node.content),
            ],
          ),
        ),
      );
    }
    final isUser = node.role == 'user';
    final body = isUser && !ctrl.uiPrefs.renderUserMarkdown
        ? InkText.compact(
            node.content,
            color: theme.inkPrimary,
            textDirection: contentDirection(node.content),
          )
        : _buildMarkdown(ctrl, node.content);
    return const EdgeInsetsDirectional.only(bottom: 10).pad(
      FolioSurface(
        tone: isUser ? FolioTone.canvas : FolioTone.elevated,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            InkText.caption(
              isUser
                  ? l10n.t(L10nKey.shellRoleUser)
                  : l10n.t(L10nKey.shellRoleAssistant),
              color: isUser ? theme.accentBrass : theme.inkMuted,
            ),
            body,
          ],
        ),
      ),
    );
  }

  Widget _buildAssistantTurnCard(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    TurnGroup group,
  ) {
    final prefs = ctrl.uiPrefs;
    final hasProse = group.anchorNode.content.trim().isNotEmpty;
    return const EdgeInsetsDirectional.only(bottom: 10).pad(
      FolioSurface(
        tone: FolioTone.elevated,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            InkText.caption(
              l10n.t(L10nKey.shellRoleAssistant),
              color: theme.inkMuted,
            ),
            if (group.hasSteps)
              UnifiedThinkingToolDrawer(
                steps: group.steps,
                totalDurationMs: group.totalDurationMs,
                hasSignature: group.hasSignature,
                renderMath: prefs.renderMathFormulas,
                foldCodeBlocks: prefs.autoCollapseCodeBlocks,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onCopyCode: ctrl.copyCode,
                onOpenLink: ctrl.openLink,
              ),
            if (hasProse) _buildMarkdown(ctrl, group.anchorNode.content),
          ],
        ),
      ),
    );
  }

  List<FeedEntry> _visiblePreviewEntries(FolioController ctrl) {
    final prefs = ctrl.uiPrefs;
    final grouped = groupVisibleNodes(
      _nodes,
      isStreaming: false,
      showThinkingCards: prefs.showThinkingCards,
      showToolCards: prefs.showToolCards,
    );
    return [
      for (final entry in grouped.entries)
        switch (entry) {
          SingleNodeFeedEntry(:final node)
              when node.role == 'tool' && node.content.trim().isEmpty =>
            null,
          AssistantTurnFeedEntry(:final group)
              when !group.hasSteps && group.anchorNode.content.trim().isEmpty =>
            null,
          _ => entry,
        },
    ].whereType<FeedEntry>().toList(growable: false);
  }

  Widget _buildDiffMode(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    SplitDiffTarget target,
  ) => LayoutBuilder(
    builder: (context, constraints) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildDiffHeader(
          context,
          theme,
          l10n,
          ctrl,
          target,
          constraints.maxWidth,
        ),
        const FolioDivider(),
        ToolDiffViewer(
          diffText: target.diffText,
          callId: target.callId,
          fillHeight: true,
          splitMode: _diffSplitMode,
          showModeToggle: false,
        ).exp,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final diffTarget = ctrl.splitDiffTarget;
    if (diffTarget != null) {
      return ColoredBox(
        color: theme.bgCanvas,
        child: _buildDiffMode(context, theme, l10n, ctrl, diffTarget),
      );
    }
    final tid = ctrl.splitSecondaryThreadId;
    final thread = ctrl.threads.where((t) => t.id == tid).firstOrNull;
    final entries = _visiblePreviewEntries(ctrl);

    return ColoredBox(
      color: theme.bgCanvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(theme, l10n, ctrl, thread),
          const FolioDivider(),
          (entries.isEmpty
                  ? InkText.compact(
                      l10n.t(L10nKey.chatEmptyIntro),
                      color: theme.inkMuted,
                    ).centered
                  : LayoutBuilder(
                      builder: (context, constraints) => CodeWrapScope(
                        wrapByDefault: ctrl.codeWrapFor(
                          constraints.maxWidth,
                          textScale: textScaleOf(context),
                        ),
                        overrides: _codeWrapOverrides,
                        child: BistreSelectableRegion(
                          onQuoteSelection: widget.onQuoteSelection,
                          child: ScrollEdgeFade(
                            fadeColor: theme.bgCanvas,
                            child: ListView.builder(
                              padding: const EdgeInsetsDirectional.all(16),
                              itemCount: entries.length,
                              itemBuilder: (context, index) =>
                                  switch (entries[index]) {
                                    SingleNodeFeedEntry(:final node) =>
                                      _buildSingleNodeCard(
                                        theme,
                                        l10n,
                                        ctrl,
                                        node,
                                      ),
                                    AssistantTurnFeedEntry(:final group) =>
                                      _buildAssistantTurnCard(
                                        theme,
                                        l10n,
                                        ctrl,
                                        group,
                                      ),
                                  },
                            ),
                          ),
                        ),
                      ),
                    ))
              .exp,
        ],
      ),
    );
  }
}
