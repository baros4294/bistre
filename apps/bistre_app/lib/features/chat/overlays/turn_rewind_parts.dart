import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../timeline/tool_timeline_view.dart';

/// Counts distinct workspace file paths modified at or after [turnNodeId].
int countFilesForTurn(
  String turnNodeId,
  List<EngineNode> allNodes,
  List<EngineCheckpoint> checkpoints,
) {
  if (checkpoints.isEmpty) return 0;
  final children = <String, List<String>>{};
  int? targetCreatedMs;
  for (final n in allNodes) {
    if (n.id == turnNodeId) targetCreatedMs = n.createdAtMs;
    if (n.parentId case final p?) {
      children.putIfAbsent(p, () => <String>[]).add(n.id);
    }
  }
  final descendants = <String>{};
  final stack = <String>[turnNodeId];
  while (stack.isNotEmpty) {
    final id = stack.removeLast();
    if (descendants.add(id)) {
      final kids = children[id];
      if (kids != null) stack.addAll(kids);
    }
  }
  final paths = <String>{};
  for (final cp in checkpoints) {
    final matchesNode = cp.nodeId != null && descendants.contains(cp.nodeId);
    final matchesTime =
        cp.nodeId == null &&
        targetCreatedMs != null &&
        cp.createdAtMs >= targetCreatedMs;
    if (matchesNode || matchesTime) {
      paths.add(cp.filePath);
    }
  }
  return paths.length;
}

/// Selectable prompt turn row inside the Turn Rewind Menu.
class RewindTurnRow extends StatelessWidget {
  const RewindTurnRow({
    super.key,
    required this.summary,
    required this.fileCount,
    required this.selected,
    required this.onSelect,
  });

  final String summary;
  final int fileCount;
  final bool selected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: BistreInteractive(
        onTap: onSelect,
        semanticsLabel: summary,
        selected: selected,
        builder: (context, hovered, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.accentBrass.withValues(alpha: 0.14)
                : hovered
                ? theme.bgElevated
                : theme.bgSurface,
            borderRadius: BistreRadius.control,
            border: Border.all(
              color: selected ? theme.accentBrass : theme.borderHairline,
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 8,
            ),
            child: Row(
              children: [
                BistreIcon(
                  BistreUiIcon.rewind,
                  size: 13,
                  color: selected ? theme.accentBrass : theme.inkMuted,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: InkText(
                    summary,
                    role: InkTextRole.bodyCompact,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (fileCount > 0) ...[
                  const SizedBox(width: 8),
                  InkText(
                    l10n.t(L10nKey.rewindFilesCount, {'count': '$fileCount'}),
                    role: InkTextRole.captionMeta,
                    color: selected ? theme.accentBrass : theme.inkMuted,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders one file's rewind action, conflict controls, and unified/split diff preview.
class RewindFilePreviewCard extends StatelessWidget {
  const RewindFilePreviewCard({
    super.key,
    required this.file,
    required this.overwriteConfirmed,
    required this.onSetOverwrite,
  });

  final EngineRewindFilePreview file;
  final bool overwriteConfirmed;
  final ValueChanged<bool> onSetOverwrite;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
      child: FolioSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(theme, l10n),
            if (file.hasExternalConflict) _buildConflictBar(theme, l10n),
            const SizedBox(height: 8),
            _buildDiffBody(theme, l10n),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final (actionLabel, actionColor) = switch (file.action) {
      EngineRewindFileAction.restore => (
        l10n.t(L10nKey.rewindActionRestore),
        theme.accentBrass,
      ),
      EngineRewindFileAction.delete => (
        l10n.t(L10nKey.rewindActionDelete),
        theme.statusErr,
      ),
      EngineRewindFileAction.recreate => (
        l10n.t(L10nKey.rewindActionRecreate),
        theme.statusOk,
      ),
    };
    return Row(
      children: [
        BistreIcon(BistreUiIcon.document, size: 13, color: actionColor),
        const SizedBox(width: 6),
        Expanded(
          child: InkText(
            file.filePath,
            role: InkTextRole.labelStrong,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 8),
        InkText(actionLabel, role: InkTextRole.captionMeta, color: actionColor),
      ],
    );
  }

  Widget _buildConflictBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Padding(
    padding: const EdgeInsetsDirectional.only(top: 6),
    child: Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        InkText(
          l10n.t(L10nKey.rewindConflictWarning),
          role: InkTextRole.captionMeta,
          color: theme.statusErr,
        ),
        EngravedButton(
          label: l10n.t(L10nKey.rewindConflictSkip),
          compact: true,
          primary: !overwriteConfirmed,
          onPressed: () => onSetOverwrite(false),
        ),
        EngravedButton(
          label: l10n.t(L10nKey.rewindConflictOverwrite),
          compact: true,
          primary: overwriteConfirmed,
          onPressed: () => onSetOverwrite(true),
        ),
      ],
    ),
  );

  Widget _buildDiffBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    if (file.isBinary) {
      return InkText(
        l10n.t(L10nKey.rewindBinaryDiffNote),
        role: InkTextRole.captionMeta,
        color: theme.inkMuted,
      );
    }
    if (file.diffText.isEmpty) return const SizedBox.shrink();
    return ToolDiffViewer(
      diffText: file.diffText,
      callId: 'rewind:${file.filePath}',
      maxHeight: 200,
    );
  }
}

/// Tracks Esc presses on an empty composer to cancel streaming or open the rewind menu on double-Esc.
final class EmptyComposerEscapeTracker {
  DateTime? _lastEmptyEscAt;
  static const Duration _window = Duration(milliseconds: 500);

  void reset() => _lastEmptyEscAt = null;

  bool onKeyDown(
    LogicalKeyboardKey key,
    bool emptyNoTrigger,
    FolioController ctrl,
  ) {
    if (key != LogicalKeyboardKey.escape || !emptyNoTrigger) {
      reset();
      return false;
    }
    if (ctrl.isStreaming) {
      _lastEmptyEscAt = null;
      unawaited(ctrl.cancelStreaming());
      return true;
    }
    final now = DateTime.now();
    final last = _lastEmptyEscAt;
    if (last != null && now.difference(last) <= _window) {
      _lastEmptyEscAt = null;
      ctrl.openRewindMenu();
      return true;
    }
    _lastEmptyEscAt = now;
    return false;
  }
}
