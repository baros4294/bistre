import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;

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

/// Flush top bar inside the diff stage when the selected file has an external conflict.
Widget buildRewindConflictBar(
  BistreThemeData t,
  BistreLocalizationController l, {
  required bool overwrite,
  required ValueChanged<bool> onToggle,
}) => ColoredBox(
  key: const ValueKey<String>('rewind_conflict_bar'),
  color: BistreHsv.blendOver(
    t.statusErr.withValues(alpha: t.isDark ? 0.14 : 0.07),
    t.bgCanvas,
  ),
  child: BistreSpacing.xy(14, 8).pad(
    bistreWrap(
      [
        bistreRow([
          bistreDot(t.statusErr, 7),
          InkText.caption(
            l.t(L10nKey.rewindConflictWarning),
            color: t.statusErr,
            fontWeight: FontWeight.w600,
          ).flexible,
        ], spacing: 6),
        bistreRow([
          for (final (lbl, sel, add) in [
            (L10nKey.rewindConflictSkip, !overwrite, false),
            (L10nKey.rewindConflictOverwrite, overwrite, true),
          ])
            EngravedButton(
              label: l.t(lbl),
              compact: true,
              primary: sel,
              selected: sel,
              inMutuallyExclusiveGroup: true,
              onPressed: () => onToggle(add),
            ),
        ], spacing: 6),
      ],
      spacing: 10,
      runSpacing: 6,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    ),
  ),
);

/// Visual blast-radius scope selector paired with a single primary confirm action.
Widget buildRewindBlastRadiusFooter(
  BistreThemeData t,
  BistreLocalizationController l, {
  required EngineRewindMode selectedMode,
  required ValueChanged<EngineRewindMode> onSelectMode,
  required int turnsAffected,
  required int filesAffected,
  required int conflictCount,
  required int overwriteCount,
  required bool hasFiles,
  required bool canAct,
  required VoidCallback onConfirm,
}) {
  final effectiveTurns = selectedMode == EngineRewindMode.codeOnly
      ? 0
      : turnsAffected;
  final effectiveFiles = selectedMode == EngineRewindMode.conversationOnly
      ? 0
      : filesAffected;
  final confirmLabelKey = switch (selectedMode) {
    EngineRewindMode.conversationOnly => L10nKey.rewindRestoreConversation,
    EngineRewindMode.codeOnly => L10nKey.rewindRestoreCode,
    EngineRewindMode.codeAndConversation => L10nKey.rewindRestoreBoth,
  };
  final chips = <(EngineRewindMode, String, L10nKey, bool)>[
    (
      EngineRewindMode.conversationOnly,
      'rewind_scope_conversation',
      L10nKey.rewindRestoreConversation,
      true,
    ),
    (
      EngineRewindMode.codeOnly,
      'rewind_scope_code',
      L10nKey.rewindRestoreCode,
      hasFiles,
    ),
    (
      EngineRewindMode.codeAndConversation,
      'rewind_scope_both',
      L10nKey.rewindRestoreBoth,
      true,
    ),
  ];

  final radiusParts = <String>[
    if (effectiveTurns > 0)
      l.t(L10nKey.chatBranchCompareTurns, {'count': '$effectiveTurns'}),
    if (effectiveFiles > 0)
      l.t(L10nKey.rewindFilesCount, {'count': '$effectiveFiles'}),
  ];
  final conflictNote = effectiveFiles > 0 && conflictCount > 0
      ? '$overwriteCount/$conflictCount ${l.t(L10nKey.rewindConflictOverwrite).toLowerCase()}'
      : null;

  Widget buildScopeToggle(
    EngineRewindMode mode,
    String key,
    L10nKey lbl,
    bool enabled,
  ) {
    final active = selectedMode == mode;
    return EngravedButton(
      key: ValueKey<String>(key),
      label: l.t(lbl),
      compact: true,
      tonal: !active,
      primary: active,
      selected: active,
      inMutuallyExclusiveGroup: true,
      onPressed: enabled ? () => onSelectMode(mode) : null,
    );
  }

  return bistreWrap(
    [
      bistreWrap(
        [
          bistrePanel(
            t.reducedEffects
                ? t.bgSurface
                : BistreHsv.blendOver(
                    t.bgSurface.withValues(alpha: t.isDark ? 0.65 : 0.72),
                    t.bgElevated,
                  ),
            radius: BistreRadius.control,
            border: t.reducedEffects ? t.borderControl : t.borderHairline,
            padding: const EdgeInsetsDirectional.all(3),
            child: bistreWrap(
              [
                for (final (mode, key, lbl, enabled) in chips)
                  buildScopeToggle(mode, key, lbl, enabled),
              ],
              spacing: 2,
              runSpacing: 2,
              center: true,
            ),
          ),
          if (radiusParts.isNotEmpty)
            bistreRow([
              bistreDot(overwriteCount > 0 ? t.statusErr : t.accentBrass, 6),
              InkText.caption(
                l.joinMeta([...radiusParts, ?conflictNote]),
                color: t.inkSecondary,
                singleLine: true,
                tabularFigures: true,
              ).flexible,
            ], spacing: 6),
        ],
        spacing: 10,
        runSpacing: 6,
        center: true,
      ),
      EngravedButton(
        key: const ValueKey<String>('rewind_confirm_action'),
        label: l.t(confirmLabelKey),
        compact: true,
        primary: true,
        onPressed: canAct ? onConfirm : null,
      ),
    ],
    spacing: 12,
    runSpacing: 8,
    alignment: WrapAlignment.spaceBetween,
    center: true,
  );
}
