import 'dart:async';

import 'package:flutter/services.dart';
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
import '../timeline/tool_timeline_view.dart';
import 'turn_rewind_counts.dart';

/// Tracks Esc presses on an empty composer to cancel streaming or open rewind on double-Esc.
final class EmptyComposerEscapeTracker {
  DateTime? _lastEmptyEscAt;
  void reset() => _lastEmptyEscAt = null;

  bool onKeyDown(LogicalKeyboardKey key, bool empty, FolioController ctrl) {
    if (key != LogicalKeyboardKey.escape || !empty) {
      _lastEmptyEscAt = null;
      return false;
    }
    if (ctrl.isStreaming) {
      _lastEmptyEscAt = null;
      unawaited(ctrl.composerDraftController.cancelStreaming());
      return true;
    }
    final now = DateTime.now();
    final isDouble =
        _lastEmptyEscAt != null &&
        now.difference(_lastEmptyEscAt!) <= const Duration(milliseconds: 500);
    _lastEmptyEscAt = isDouble ? null : now;
    if (isDouble) ctrl.openRewindMenu();
    return isDouble;
  }
}

typedef RewindDiag = ({String key, String? detail, String? reason});

RewindDiag rewindDiagFrom(Object error) {
  final d = FolioControllerBase.extractDiagDetail(error);
  return (
    key: FolioControllerBase.extractDiagKey(error),
    detail: d,
    reason: FolioControllerBase.extractDiagReason(d),
  );
}

Widget buildRewindErrorBanner(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController ctrl,
  String scope,
  RewindDiag diag,
  L10nKey msg, {
  required VoidCallback? onRetry,
  String? targetTag,
  VoidCallback? onDismiss,
}) {
  final raw = (diag.reason ?? diag.detail)?.trim();
  final reason = raw != null && raw.isNotEmpty
      ? (l.hasKey(raw) ? l.resolveDiagnosticText(raw) : l.isolate(raw))
      : (l.hasKey(diag.key) ? l.resolveDiagnosticText(diag.key) : null);
  return buildDiagnosticBannerSurface(
    t,
    l,
    key: ValueKey('rewind_${scope}_error'),
    dotColor: t.statusErr,
    message: l.t(msg),
    reason: reason,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    copyKey: ValueKey('rewind_${scope}_error_copy'),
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
        key: ValueKey('rewind_${scope}_retry'),
        label: l.t(L10nKey.commonRetry),
        compact: true,
        onPressed: onRetry,
      ),
    ],
  );
}

Widget buildRewindTurnRow(
  BistreThemeData t,
  BistreLocalizationController l,
  RewindTurnEntry entry,
  bool selected,
  VoidCallback? onTap, {
  int? fileCountOverride,
}) {
  final accent = selected ? t.accentBrass : t.inkMuted;
  final count = fileCountOverride ?? entry.fileCount;
  final filesLabel = count > 0
      ? l.t(L10nKey.rewindFilesCount, {'count': '$count'})
      : null;
  final selectedFill = BistreHsv.blendOver(
    t.accentBrass.withValues(alpha: t.isDark ? 0.16 : 0.09),
    t.bgElevated,
  );
  return BistreSpacing.only(b: 4).pad(
    BistreInteractive(
      onTap: onTap,
      semanticsLabel: joinSemanticsLabel(entry.summary, filesLabel),
      selected: selected,
      builder: (_, hov, _) => bistrePanel(
        selected ? selectedFill : (hov ? t.hoverTint : t.bgElevated),
        radius: BistreRadius.card,
        border: selected ? t.accentBrass : t.borderHairline,
        child: BistreSpacing.xy(10, 8).pad(
          bistreRow(
            [
              if (selected)
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: t.accentBrass,
                    borderRadius: BistreRadius.full,
                  ),
                  child: const SizedBox(width: 3, height: 16),
                ),
              BistreUiIcon.rewind.glyph(13, accent),
              InkText.compact(
                entry.summary,
                color: selected ? t.inkPrimary : t.inkSecondary,
                fontWeight: selected ? FontWeight.w600 : null,
                singleLine: true,
              ).exp,
              if (filesLabel != null)
                InkText.caption(
                  filesLabel,
                  color: accent,
                  tabularFigures: true,
                ),
            ],
            spacing: 8,
            max: true,
          ),
        ),
      ),
    ),
  );
}

Widget buildRewindFileCard(
  BistreThemeData t,
  BistreLocalizationController l,
  EngineRewindFilePreview file,
  bool overwrite,
  ValueChanged<bool> onToggle,
) {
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
  final callId = 'rewind:${file.filePath}';
  final counts = !file.isBinary && file.diffText.isNotEmpty
      ? memoizedDiffLineCounts(callId, file.diffText)
      : null;
  final hasCounts = counts != null && (counts.added > 0 || counts.removed > 0);
  return BistreSpacing.only(b: 8).pad(
    FolioSurface(
      child: bistreColumn([
        bistreRow(
          [
            bistreRow([
              BistreUiIcon.document.glyph(13, color),
              InkText.label(
                file.filePath,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).flexible,
              if (hasCounts) buildDiffLineCountsBadge(t, l, counts),
            ], spacing: 6).exp,
            bistrePanel(
              BistreHsv.blendOver(
                color.withValues(alpha: t.isDark ? 0.16 : 0.10),
                t.bgSurface,
              ),
              radius: BistreRadius.full,
              padding: BistreSpacing.xy(8, 2),
              child: InkText.caption(
                l.t(key),
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          spacing: 8,
          max: true,
        ),
        if (file.hasExternalConflict)
          bistreWrap(
            [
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
                  selected: prim,
                  inMutuallyExclusiveGroup: true,
                  onPressed: () => onToggle(add),
                ),
            ],
            spacing: 8,
            runSpacing: 6,
            center: true,
          ),
        if (file.isBinary)
          InkText.caption(l.t(L10nKey.rewindBinaryDiffNote), color: t.inkMuted)
        else if (file.diffText.isNotEmpty)
          ToolDiffViewer(
            diffText: file.diffText,
            callId: callId,
            filePath: file.filePath,
            maxHeight: 200,
            showHeader: false,
            showModeToggle: false,
          ),
      ], spacing: 8),
    ),
  );
}
