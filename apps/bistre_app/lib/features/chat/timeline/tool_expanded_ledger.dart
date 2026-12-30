import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/layout/plain_preview.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'activity_timeline_helpers.dart';
import 'tool_approval_controls.dart';
import 'tool_timeline_view.dart';

/// Record returned by [resolveToolPreviewData].
typedef ToolPreviewRecord = ({
  Map<String, Object?> args,
  String? diff,
  String shellCmd,
});

/// Expanded inspection ledger rendered beneath a [ToolTimelineRow]: either a
/// clickable web-search hit list or shell command / args / diff / output cards.
class ToolExpandedLedger extends StatefulWidget {
  const ToolExpandedLedger({
    super.key,
    required this.entry,
    required this.preview,
    required this.cleanOutput,
    required this.searchHits,
    required this.reduceMotionOverride,
    this.onOpenLink,
  });

  final ToolActivityEntry entry;
  final ToolPreviewRecord preview;
  final String cleanOutput;
  final List<ParsedWebSearchHit> searchHits;
  final bool reduceMotionOverride;
  final ValueChanged<String>? onOpenLink;

  @override
  State<ToolExpandedLedger> createState() => _ToolExpandedLedgerState();
}

class _ToolExpandedLedgerState extends State<ToolExpandedLedger> {
  bool _showAllSearchHits = false;

  void _copyText(String text) {
    BistreHaptics.confirm();
    unawaited(Clipboard.setData(ClipboardData(text: text)));
  }

  Widget _withGuideRail(BistreThemeData theme, Widget child) {
    final railColor = switch (widget.entry.status) {
      'failed' => theme.statusErr,
      'running' => theme.accentBrass,
      _ => theme.reducedEffects ? theme.borderControl : theme.borderHairline,
    };
    return Stack(
      children: [
        PositionedDirectional(
          start: 7.25,
          top: 2,
          bottom: 4,
          width: 1.5,
          child: DecoratedBox(
            key: const Key('tool_ledger_guide_rail'),
            decoration: BoxDecoration(
              color: railColor,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ),
        BistreSpacing.only(s: 22, t: 4, b: 2).pad(child),
      ],
    );
  }

  Widget _buildWebSearchDropdown(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final hits = widget.searchHits;
    final shown = _showAllSearchHits || hits.length <= 10
        ? hits
        : hits.sublist(0, 10);
    final remaining = hits.length - shown.length;
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return _withGuideRail(
      theme,
      bistreColumn([
        ClipRRect(
          borderRadius: BistreRadius.chip,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BistreRadius.chip,
              border: Border.all(color: border),
            ),
            child: bistreColumn([
              for (var i = 0; i < shown.length; i++) ...[
                if (i > 0) const FolioDivider(),
                if (widget.onOpenLink case final openLink?)
                  PressableArea(
                    label: joinSemanticsLabel(shown[i].title, shown[i].host),
                    onPressed: () => openLink(shown[i].url),
                    child: _buildSearchHitRow(theme, shown[i]),
                  )
                else
                  _buildSearchHitRow(theme, shown[i]),
              ],
            ]),
          ),
        ),
        if (remaining > 0)
          EngravedButton(
            label: l10n.t(L10nKey.chatActivityShowMore, {'count': remaining}),
            compact: true,
            borderless: true,
            onPressed: () => setState(() => _showAllSearchHits = true),
          ).align(AlignmentDirectional.centerStart),
      ], spacing: 4),
    );
  }

  Widget _buildSearchHitRow(BistreThemeData theme, ParsedWebSearchHit hit) =>
      BistreSpacing.xy(10, 6).pad(
        bistreRow(
          [
            BistreUiIcon.globe.glyph(11, theme.inkMuted),
            OwnDirection(
              text: hit.title,
              child: InkText.caption(
                hit.title,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w500,
                singleLine: true,
              ),
            ).exp,
            InkText.caption(
              hit.host,
              color: theme.inkMuted,
              singleLine: true,
              textDirection: TextDirection.ltr,
            ),
          ],
          spacing: 8,
          max: true,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final e = widget.entry, preview = widget.preview;
    if (e.toolName.toLowerCase() == 'web_search' &&
        widget.searchHits.isNotEmpty) {
      return _buildWebSearchDropdown(theme, l10n);
    }
    final hasDiff = preview.diff != null && preview.diff!.isNotEmpty;
    final fullShellCmd = preview.shellCmd;
    final prettyArgs =
        !hasDiff && fullShellCmd.isEmpty && preview.args.isNotEmpty
        ? clipText(
            const JsonEncoder.withIndent('  ').convert(preview.args),
            1600,
          )
        : '';
    final clippedOut = !hasDiff && widget.cleanOutput.isNotEmpty
        ? clipText(widget.cleanOutput, 2400)
        : '';

    Widget monoBox(
      String text,
      L10nKey headerKey,
      Color rail,
      String copyPayload, {
      double maxHeight = 200,
    }) => toolMonoScrollBox(
      theme,
      text,
      maxHeight: maxHeight,
      headerLabel: l10n.t(headerKey),
      copySemanticsLabel: l10n.t(L10nKey.chatCodeCopy),
      copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
      reduceMotionOverride: widget.reduceMotionOverride,
      startRailColor: rail,
      onCopy: () => _copyText(copyPayload),
    );

    return _withGuideRail(
      theme,
      bistreColumn([
        if (fullShellCmd.isNotEmpty)
          toolShellCommandBox(
            theme,
            l10n,
            fullShellCmd,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        if (prettyArgs.isNotEmpty)
          monoBox(
            prettyArgs,
            L10nKey.studioTelemetryPayload,
            theme.accentBrass,
            prettyArgs,
            maxHeight: 132,
          ),
        if (hasDiff)
          ToolDiffViewer(
            diffText: preview.diff!,
            callId: e.id,
            maxHeight: 220,
            frameless: true,
          )
        else if (clippedOut.isNotEmpty)
          monoBox(
            clippedOut,
            L10nKey.subagentEventToolResult,
            e.status == 'failed' ? theme.statusErr : theme.borderControl,
            widget.cleanOutput,
          ),
      ], spacing: 6),
    );
  }
}
