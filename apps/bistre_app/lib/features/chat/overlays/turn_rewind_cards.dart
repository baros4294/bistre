import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
import '../feed/plain_preview.dart';
import '../timeline/tool_timeline_view.dart';

typedef RewindDiag = ({String key, String? detail, String? reason});

RewindDiag rewindDiagFrom(Object error) {
  final d = FolioControllerBase.extractDiagDetail(error);
  return (
    key: FolioControllerBase.extractDiagKey(error),
    detail: d,
    reason: FolioControllerBase.extractDiagReason(d),
  );
}

String? formatRewindDiag(BistreLocalizationController l, RewindDiag diag) {
  final raw = (diag.reason ?? diag.detail)?.trim();
  if (raw != null && raw.isNotEmpty) {
    return l.hasKey(raw) ? l.resolveDiagnosticText(raw) : l.isolate(raw);
  }
  return l.hasKey(diag.key) ? l.resolveDiagnosticText(diag.key) : null;
}

int countFilesForTurn(String turnNodeId, FolioController ctrl) {
  if (ctrl.checkpoints.isEmpty) return 0;
  final children = <String, List<String>>{};
  int? targetMs;
  for (final n in ctrl.allThreadNodes) {
    if (n.id == turnNodeId) targetMs = n.createdAtMs;
    if (n.parentId case final p?) (children[p] ??= []).add(n.id);
  }
  final desc = <String>{};
  for (final stack = [turnNodeId]; stack.isNotEmpty;) {
    final id = stack.removeLast();
    if (desc.add(id)) stack.addAll(children[id] ?? const []);
  }
  return {
    for (final cp in ctrl.checkpoints)
      if ((cp.nodeId != null && desc.contains(cp.nodeId)) ||
          (cp.nodeId == null && targetMs != null && cp.createdAtMs >= targetMs))
        cp.filePath,
  }.length;
}

Widget buildRewindErrorBanner(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController ctrl, {
  required String scope,
  required RewindDiag diag,
  required L10nKey msg,
  required VoidCallback? onRetry,
  String? targetTag,
  VoidCallback? onDismiss,
}) => DiagnosticBannerSurface(
  key: ValueKey<String>('rewind_${scope}_error'),
  dotColor: t.statusErr,
  message: l.t(msg),
  reason: formatRewindDiag(l, diag),
  reduceMotionOverride: ctrl.reduceMotionOverride,
  copyKey: ValueKey<String>('rewind_${scope}_error_copy'),
  onCopyDetails: () => unawaited(
    copyRedactedDiagnostic(
      ctrl,
      diag.key,
      extra: ['scope=rewind.$scope', ?targetTag],
      detail: diag.detail,
      reason: diag.reason,
    ),
  ),
  onDismiss: onDismiss,
  actions: [
    EngravedButton(
      key: ValueKey<String>('rewind_${scope}_retry'),
      label: l.t(L10nKey.commonRetry),
      compact: true,
      onPressed: onRetry,
    ),
  ],
);

Widget buildRewindTurnRow(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController ctrl,
  EngineNode turn, {
  required bool selected,
  required VoidCallback? onTap,
}) {
  final summary = plainPreview(turn.content);
  final count = countFilesForTurn(turn.id, ctrl);
  final accent = selected ? t.accentBrass : t.inkMuted;
  return BistreSpacing.only(b: 4).pad(
    BistreInteractive(
      onTap: onTap,
      semanticsLabel: summary,
      selected: selected,
      builder: (_, hovered, _) => Container(
        padding: BistreSpacing.xy(10, 8),
        decoration: BoxDecoration(
          color: selected
              ? t.accentBrass.withValues(alpha: 0.14)
              : (hovered ? t.bgElevated : t.bgSurface),
          borderRadius: BistreRadius.control,
          border: Border.all(
            color: selected ? t.accentBrass : t.borderHairline,
          ),
        ),
        child: Row(
          spacing: 8,
          children: [
            BistreUiIcon.rewind.glyph(13, accent),
            InkText.compact(
              summary,
              color: selected ? t.inkPrimary : t.inkSecondary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ).exp,
            if (count > 0)
              InkText.caption(
                l.t(L10nKey.rewindFilesCount, {'count': '$count'}),
                color: accent,
              ),
          ],
        ),
      ),
    ),
  );
}

Widget buildRewindFileCard(
  BistreThemeData t,
  BistreLocalizationController l,
  EngineRewindFilePreview file, {
  required bool overwrite,
  required ValueChanged<bool> onToggle,
}) {
  final (key, color) = switch (file.action) {
    EngineRewindFileAction.restore => (
      L10nKey.rewindActionRestore,
      t.accentBrass,
    ),
    EngineRewindFileAction.delete => (L10nKey.rewindActionDelete, t.statusErr),
    EngineRewindFileAction.recreate => (
      L10nKey.rewindActionRecreate,
      t.statusOk,
    ),
  };
  return BistreSpacing.only(b: 8).pad(
    FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Row(
            spacing: 6,
            children: [
              BistreUiIcon.document.glyph(13, color),
              InkText.label(file.filePath, singleLine: true).exp,
              InkText.caption(l.t(key), color: color),
            ],
          ),
          if (file.hasExternalConflict)
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                InkText.caption(
                  l.t(L10nKey.rewindConflictWarning),
                  color: t.statusErr,
                ),
                for (final (lbl, prim, add) in [
                  (L10nKey.rewindConflictSkip, !overwrite, false),
                  (L10nKey.rewindConflictOverwrite, overwrite, true),
                ])
                  EngravedButton(
                    label: l.t(lbl),
                    compact: true,
                    primary: prim,
                    onPressed: () => onToggle(add),
                  ),
              ],
            ),
          if (file.isBinary)
            InkText.caption(
              l.t(L10nKey.rewindBinaryDiffNote),
              color: t.inkMuted,
            )
          else if (file.diffText.isNotEmpty)
            ToolDiffViewer(
              diffText: file.diffText,
              callId: 'rewind:${file.filePath}',
              maxHeight: 200,
            ),
        ],
      ),
    ),
  );
}
