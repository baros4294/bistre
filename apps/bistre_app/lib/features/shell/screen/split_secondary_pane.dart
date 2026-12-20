import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../chat/markdown/code_wrap_scope.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import '../controller/folio_controller.dart';

/// Side-by-side Split View secondary reference pane on wide desktop screens:
/// lets the user compare another chat thread beside the active workspace.
class SplitSecondaryPane extends StatefulWidget {
  const SplitSecondaryPane({super.key, required this.controller});

  final FolioController controller;

  @override
  State<SplitSecondaryPane> createState() => _SplitSecondaryPaneState();
}

class _SplitSecondaryPaneState extends State<SplitSecondaryPane> {
  final CodeWrapOverrides _codeWrapOverrides = CodeWrapOverrides();
  final BistreSelectionControls _selectionControls = BistreSelectionControls();
  String? _loadedThreadId;
  List<EngineNode> _nodes = const <EngineNode>[];
  int _loadGen = 0;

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
  }

  void _onControllerChanged() {
    final updated = _syncNodes();
    if (!updated && mounted) setState(() {});
  }

  bool _syncNodes({bool forceReload = false}) {
    final ctrl = widget.controller;
    final tid = ctrl.splitSecondaryThreadId;
    if (tid == null || !ctrl.threads.any((t) => t.id == tid)) {
      if (_loadedThreadId != null || _nodes.isNotEmpty) {
        _loadGen++;
        _loadedThreadId = null;
        _nodes = const <EngineNode>[];
        if (mounted) {
          setState(() {});
          return true;
        }
      }
      return false;
    }
    if (tid == ctrl.activeThread?.id) {
      final live = ctrl.visibleBranchNodes;
      if (_loadedThreadId != tid || !identical(_nodes, live)) {
        _loadGen++;
        _loadedThreadId = tid;
        _nodes = live;
        if (mounted) {
          setState(() {});
          return true;
        }
      }
      return false;
    }
    if (!forceReload && tid == _loadedThreadId) return false;
    final switched = tid != _loadedThreadId;
    _loadedThreadId = tid;
    if (switched) _nodes = const <EngineNode>[];
    final gen = ++_loadGen;
    unawaited(
      ctrl.loadThreadPreviewNodes(tid).then((list) {
        if (mounted && gen == _loadGen && _loadedThreadId == tid) {
          setState(() => _nodes = list);
        }
      }),
    );
    if (switched && mounted) {
      setState(() {});
      return true;
    }
    return false;
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread? thread,
  ) {
    final threads = ctrl.threads;
    final options = <BistreDropdownOption<String>>[
      for (final t in threads)
        BistreDropdownOption<String>(value: t.id, label: t.title),
    ];
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 10, 10),
      child: Row(
        children: [
          BistreIcon(BistreUiIcon.sidebar, size: 14, color: theme.accentBrass),
          const SizedBox(width: 8),
          Expanded(
            child: options.isEmpty
                ? InkText(
                    l10n.t(L10nKey.paletteSplitView),
                    role: InkTextRole.labelStrong,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  )
                : Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: BistreDropdown<String>(
                      options: options,
                      selected: thread?.id ?? options.first.value,
                      alignStart: true,
                      semanticsLabel: l10n.t(L10nKey.threadSelectSplitView),
                      onSelected: ctrl.setSplitSecondaryThread,
                    ),
                  ),
          ),
          const SizedBox(width: 6),
          if (thread != null && thread.id != ctrl.activeThread?.id) ...[
            EngravedButton(
              label: l10n.t(L10nKey.chatOpenHere),
              compact: true,
              onPressed: () => unawaited(ctrl.selectThread(thread.id)),
            ),
            const SizedBox(width: 6),
          ],
          BistreIconButton(
            icon: BistreUiIcon.close,
            size: 13,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.shellClose),
            onPressed: ctrl.toggleSplitView,
          ),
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

  Widget _buildMessageCard(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineNode node,
  ) {
    final isUser = node.role == 'user';
    final prefs = ctrl.uiPrefs;
    final Widget body;
    if (isUser && !prefs.renderUserMarkdown) {
      body = Directionality(
        textDirection:
            contentDirection(node.content) ?? Directionality.of(context),
        child: InkText(
          node.content,
          role: InkTextRole.bodyCompact,
          color: theme.inkPrimary,
        ),
      );
    } else if (!isUser && node.content.trim().isEmpty) {
      body = const SizedBox.shrink();
    } else {
      body = MarkdownFolioView(
        markdown: node.content,
        onCopyCode: ctrl.copyCode,
        onSaveCode: _handleSaveCode,
        onOpenLink: ctrl.openLink,
        renderMath: prefs.renderMathFormulas,
        foldCodeBlocks: prefs.autoCollapseCodeBlocks,
      );
    }

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 10),
      child: FolioSurface(
        tone: isUser ? FolioTone.canvas : FolioTone.elevated,
        borderRadius: 10,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkText(
              isUser
                  ? l10n.t(L10nKey.shellRoleUser)
                  : l10n.t(L10nKey.shellRoleAssistant),
              role: InkTextRole.captionMeta,
              color: isUser ? theme.accentBrass : theme.inkMuted,
            ),
            const SizedBox(height: 4),
            body,
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final tid = ctrl.splitSecondaryThreadId;
    final thread = ctrl.threads.where((t) => t.id == tid).firstOrNull;

    return ColoredBox(
      color: theme.bgCanvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(theme, l10n, ctrl, thread),
          const FolioDivider(),
          Expanded(
            child: _nodes.isEmpty
                ? Center(
                    child: InkText(
                      l10n.t(L10nKey.chatEmptyIntro),
                      role: InkTextRole.bodyCompact,
                      color: theme.inkMuted,
                    ),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) => CodeWrapScope(
                      wrapByDefault: ctrl.codeWrapFor(constraints.maxWidth),
                      overrides: _codeWrapOverrides,
                      child: SelectableRegion(
                        selectionControls: _selectionControls,
                        contextMenuBuilder: buildBistreSelectableContextMenu,
                        child: ScrollEdgeFade(
                          fadeColor: theme.bgCanvas,
                          child: ListView.builder(
                            padding: const EdgeInsetsDirectional.all(16),
                            itemCount: _nodes.length,
                            itemBuilder: (context, index) => _buildMessageCard(
                              context,
                              theme,
                              l10n,
                              ctrl,
                              _nodes[index],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
