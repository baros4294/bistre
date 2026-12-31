import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/focusable_horizontal_scroller.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/bistre_selection_controls.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import 'studio_telemetry_widgets.dart';

/// Hairline-separated Tool & MCP Call inspector for the Studio Workbench.
///
/// Renders unlimited tool/MCP calls in a flat vertical list with tabular-figure latency
/// telemetry and zero-`saveLayer` [DisclosureReveal] for arguments JSON and output/diff.
class StudioToolInspectorList extends StatefulWidget {
  const StudioToolInspectorList({
    super.key,
    required this.entries,
    required this.onCopyText,
    this.reduceMotionOverride = false,
  });

  final List<ToolActivityEntry> entries;
  final Future<void> Function(String text) onCopyText;
  final bool reduceMotionOverride;

  @override
  State<StudioToolInspectorList> createState() =>
      _StudioToolInspectorListState();
}

class _StudioToolInspectorListState extends State<StudioToolInspectorList> {
  final Set<String> _expandedIds = <String>{};
  final Map<String, (String raw, String pretty)> _prettyArgsCache =
      <String, (String, String)>{};

  static (BistreStatusShape, Color) _statusMark(
    BistreThemeData theme,
    String status,
  ) => switch (status) {
    'running' || 'in_progress' => (BistreStatusShape.ring, theme.accentBrass),
    'pending' ||
    'awaiting_approval' ||
    'waiting_approval' => (BistreStatusShape.dot, theme.statusWarn),
    'completed' ||
    'confirmed_by_user' ||
    'ok' => (BistreStatusShape.filledCheck, theme.statusOk),
    'cancelled' || 'denied' => (BistreStatusShape.dash, theme.inkMuted),
    _ => (BistreStatusShape.triangle, theme.statusErr),
  };

  static String _prettyPayload(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(trimmed));
    } on FormatException {
      return trimmed;
    }
  }

  static String _displayToolName(String toolName) {
    if (!toolName.startsWith('mcp__')) return toolName;
    final parts = toolName.substring(5).split('__');
    return parts.length >= 2
        ? '${parts[0]}.${parts.sublist(1).join('.')}'
        : toolName;
  }

  void _primePrettyArgs(ToolActivityEntry entry) {
    final raw = entry.argumentsJson;
    if (_prettyArgsCache[entry.id] case (final cachedRaw, _)
        when cachedRaw == raw) {
      return;
    }
    _prettyArgsCache[entry.id] = (raw, _prettyPayload(raw));
  }

  @override
  void didUpdateWidget(covariant StudioToolInspectorList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_expandedIds.isEmpty) return;
    final liveIds = <String>{};
    for (final e in widget.entries) {
      liveIds.add(e.id);
      if (_expandedIds.contains(e.id)) _primePrettyArgs(e);
    }
    _prettyArgsCache.removeWhere((id, _) => !liveIds.contains(id));
  }

  void _toggle(ToolActivityEntry entry) {
    setState(() {
      if (!_expandedIds.remove(entry.id)) {
        _expandedIds.add(entry.id);
        _primePrettyArgs(entry);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final entries = widget.entries;
    return bistreColumn([
      for (var i = 0; i < entries.length; i++) ...[
        if (i > 0) const FolioDivider(),
        _buildEntryRow(theme, l10n, entries[i]),
      ],
    ], max: true);
  }

  Widget _buildEntryRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ToolActivityEntry entry,
  ) {
    final expanded = _expandedIds.contains(entry.id);
    final (shape, statusColor) = _statusMark(theme, entry.status);
    final duration = formatStudioDurationMs(l10n, entry.durationMs);
    final isMcp = entry.toolName.startsWith('mcp__');
    final displayName = _displayToolName(entry.toolName);
    final hasPayload =
        entry.argumentsJson.trim().isNotEmpty ||
        entry.outputText.trim().isNotEmpty ||
        (entry.diffText?.trim().isNotEmpty ?? false);

    final rowContent = Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 4, 6),
      child: bistreColumn(
        [
          bistreRow(
            [
              BistreStatusMark(shape: shape, color: statusColor, size: 9),
              InkText(
                displayName,
                role: InkTextRole.labelStrong,
                fontWeight: expanded ? FontWeight.w600 : FontWeight.w500,
                color: theme.inkPrimary,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).exp,
              if (isMcp)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 56),
                  child: StudioLtrMetricText(
                    'MCP',
                    color: BistreAccentOption.readableInk(
                      theme.accentBrass,
                      <Color>[theme.bgCanvas, theme.bgSurface],
                      theme.inkPrimary,
                      minRatio: theme.reducedEffects ? 7.0 : 4.5,
                    ),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              if (duration.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 44, maxWidth: 72),
                  child: StudioLtrMetricText(
                    duration,
                    color: theme.inkMuted,
                    textAlign: TextAlign.end,
                  ),
                ),
              if (hasPayload)
                VSyncDisclosureChevron(
                  open: expanded,
                  size: 16,
                  color: expanded ? theme.inkSecondary : theme.inkMuted,
                  reduceMotionOverride: widget.reduceMotionOverride,
                ),
            ],
            spacing: 7,
            max: true,
          ),
          if (entry.summary.trim().isNotEmpty)
            BistreSpacing.only(s: 16).pad(
              InkText.caption(
                entry.summary.trim(),
                color: theme.inkMuted,
                maxLines: expanded ? 3 : 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        spacing: 2,
        start: true,
      ),
    );

    final header = hasPayload
        ? BistreInteractive(
            key: ValueKey<String>('studio_tool_call_${entry.id}'),
            semanticsLabel: '$displayName, ${entry.status}',
            selected: expanded,
            expanded: expanded,
            onTap: () => _toggle(entry),
            builder: (_, hovered, _) => bistrePanel(
              hovered ? theme.hoverTint : null,
              radius: BistreRadius.control,
              child: rowContent,
            ),
          )
        : rowContent;

    if (!hasPayload) return header;
    return bistreColumn([
      header,
      DisclosureReveal(
        open: expanded,
        reduceMotionOverride: widget.reduceMotionOverride,
        childBuilder: (_) => _buildPayloadSlab(theme, l10n, entry),
      ),
    ], max: true);
  }

  Widget _buildPayloadSlab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ToolActivityEntry entry,
  ) {
    final prettyArgs =
        _prettyArgsCache[entry.id]?.$2 ?? entry.argumentsJson.trim();
    final rawOut = entry.outputText.trim();
    final rawDiff = entry.diffText?.trim() ?? '';

    return BistreSpacing.steb(16, 2, 2, 10).pad(
      bistreColumn(
        [
          if (prettyArgs.isNotEmpty)
            _architecturalCodeSlab(
              theme,
              text: prettyArgs,
              maxHeight: 130,
              headerLabel: l10n.t(L10nKey.studioTelemetryPayload),
              copySemanticsLabel: l10n.t(L10nKey.chatActionCopy),
              copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
              reduceMotionOverride: widget.reduceMotionOverride,
              onCopy: () => unawaited(widget.onCopyText(prettyArgs)),
            ),
          if (rawDiff.isNotEmpty)
            ToolDiffViewer(diffText: rawDiff, callId: entry.id, maxHeight: 180)
          else if (rawOut.isNotEmpty)
            _architecturalCodeSlab(
              theme,
              text: rawOut,
              maxHeight: 150,
              headerLabel: l10n.t(L10nKey.subagentEventToolResult),
              copySemanticsLabel: l10n.t(L10nKey.chatActionCopy),
              copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
              reduceMotionOverride: widget.reduceMotionOverride,
              onCopy: () => unawaited(widget.onCopyText(rawOut)),
            ),
        ],
        spacing: 6,
        max: true,
      ),
    );
  }
}

Widget _architecturalCodeSlab(
  BistreThemeData theme, {
  required String text,
  required double maxHeight,
  required String headerLabel,
  required String copySemanticsLabel,
  required String copiedSemanticsLabel,
  required bool reduceMotionOverride,
  required VoidCallback onCopy,
}) {
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final body = ScrollEdgeFade.singleChild(
    fadeColor: theme.codeCardSurface,
    padding: const EdgeInsetsDirectional.all(8),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: FocusableHorizontalScroller(
        fadeColor: theme.codeCardSurface,
        child: BistreSelectableRegion(
          child: InkText(
            text,
            role: InkTextRole.codeBlock,
            color: theme.inkSecondary,
            textDirection: TextDirection.ltr,
          ),
        ),
      ),
    ),
  ).constrain(maxHeight: maxHeight);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: theme.codeCardSurface,
      borderRadius: BistreRadius.chip,
      border: Border.all(color: hairline),
    ),
    child: BistreActionRow(
      builder: (_, hovered, focused) => bistreColumn([
        BistreSpacing.steb(8, 3, 4, 3).pad(
          bistreRow([
            InkText(
              headerLabel,
              role: InkTextRole.sectionEyebrow,
              color: theme.inkMuted,
              singleLine: true,
            ).exp,
            RestAccessibleActions(
              visible: hovered || focused,
              reduceMotionOverride: reduceMotionOverride,
              child: BistreCopyIconButton(
                size: 12,
                dimension: 24,
                semanticsLabel: copySemanticsLabel,
                copiedSemanticsLabel: copiedSemanticsLabel,
                onCopy: onCopy,
              ),
            ),
          ], max: true).constrain(minHeight: 24),
        ),
        FolioDivider(color: hairline),
        body,
      ], max: true),
    ),
  );
}
