import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/hover_hint.dart';
import '../../design/ink_primitives.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';

/// Floating bottom-center control pill for OS dictation and Live Voice sessions.
/// Stacks cleanly above the composer alongside the icon-only Jump to latest button inside one
/// bottom-center column so the two floating controls can never overlap.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.dictatingActive ||
      ctrl.dictationPaused ||
      ctrl.liveVoiceActive ||
      ctrl.liveVoiceError != null;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    if (!shows(ctrl)) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isLive = ctrl.liveVoiceActive || ctrl.liveVoiceError != null;
    final hasError = ctrl.liveVoiceError != null;

    final String statusText;
    if (hasError) {
      statusText = l10n.tRawKey(ctrl.liveVoiceError!);
    } else if (isLive) {
      if (ctrl.liveVoiceTranscript.isNotEmpty) {
        statusText = l10n.t(L10nKey.composerLiveVoiceLine, <String, Object?>{
          'speaker': ctrl.liveVoiceTranscriptIsUser
              ? l10n.t(L10nKey.shellRoleUser)
              : l10n.t(L10nKey.shellRoleAssistant),
          'text': l10n.isolate(ctrl.liveVoiceTranscript),
        });
      } else {
        statusText = l10n.t(
          ctrl.liveVoiceState == 'connecting'
              ? L10nKey.composerLiveVoiceConnecting
              : L10nKey.voicePillListening,
        );
      }
    } else {
      statusText = l10n.t(
        ctrl.dictationPaused
            ? L10nKey.voicePillPaused
            : L10nKey.voicePillListening,
      );
    }

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (MediaQuery.sizeOf(context).width - 32).clamp(240.0, 620.0),
      ),
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: 999,
        padding: const EdgeInsetsDirectional.fromSTEB(14, 7, 10, 7),
        boxShadow: theme.floatingShadow,
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: 7,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: hasError
                          ? theme.statusErr
                          : ctrl.dictationPaused
                          ? theme.inkMuted
                          : theme.accentWax,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 220),
                  child: InkText(
                    statusText,
                    role: InkTextRole.captionMeta,
                    color: hasError ? theme.statusErr : theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            if (isLive && ctrl.liveVoiceHandsFree)
              WaxSealBadge(label: l10n.t(L10nKey.voicePillHandsFreeMode)),
            if (!isLive) ...[
              EngravedButton(
                label: l10n.t(
                  ctrl.dictationPaused
                      ? L10nKey.voicePillResumeMic
                      : L10nKey.voicePillPauseMic,
                ),
                compact: true,
                onPressed: () => unawaited(
                  ctrl.dictationPaused
                      ? ctrl.resumeDictation()
                      : ctrl.pauseDictation(),
                ),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.voicePillContinue),
                compact: true,
                onPressed: () =>
                    unawaited(ctrl.continueDictationIntoComposer()),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.voicePillStop),
                compact: true,
                onPressed: () => unawaited(ctrl.stopDictation()),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.voicePillStartLive),
                primary: true,
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.audioLines,
                  size: 12,
                  color: theme.onAccentWax,
                ),
                onPressed: () => unawaited(ctrl.escalateDictationToLiveVoice()),
              ),
            ] else ...[
              if (ctrl.liveVoiceHandsFree && !hasError)
                EngravedButton(
                  label: l10n.t(L10nKey.voicePillContinue),
                  compact: true,
                  onPressed: () => unawaited(ctrl.runHandsFreeVoiceTurn()),
                ),
              EngravedButton(
                label: l10n.t(L10nKey.voicePillEndLive),
                compact: true,
                onPressed: () => unawaited(ctrl.stopLiveVoice()),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Compact circular icon-only down-arrow pill (`Jump to latest`) with vsync spring enter
/// and exit so it never obscures the feed or overlaps the floating voice pill.
class JumpToLatestPill extends StatelessWidget {
  const JumpToLatestPill({
    super.key,
    required this.visible,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible;
  final bool reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    final dur = BistreMotion.overlayDuration(
      context,
      reduceMotionOverride: reduceMotionOverride,
    );

    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1.0 : 0.0,
        duration: dur,
        child: AnimatedScale(
          scale: visible ? 1.0 : 0.85,
          duration: dur,
          curve: BistreMotion.easeOut,
          child: HoverHint(
            message: label,
            child: Semantics(
              button: true,
              label: label,
              child: FolioSurface(
                tone: FolioTone.elevated,
                borderRadius: 999,
                padding: EdgeInsetsDirectional.zero,
                boxShadow: theme.floatingShadow,
                child: BistreIconButton(
                  icon: BistreUiIcon.chevronDown,
                  size: 16,
                  dimension: 36,
                  color: theme.inkPrimary,
                  semanticsLabel: label,
                  onPressed: onPressed,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
