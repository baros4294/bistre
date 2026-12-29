import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart';
import 'tool_timeline_view.dart';

/// Closed risk classification for pending tool approval previews and banners.
enum ToolApprovalRiskLevel { destructive, workspaceWrite, standard }

/// Pure risk classifier shared by main-chat and subagent approval surfaces.
ToolApprovalRiskLevel classifyToolApprovalRisk(ToolActivityEntry entry) {
  final lower = entry.toolName.toLowerCase();
  if (entry.riskTier == 'tier2_destructive' ||
      lower == 'fs_delete' ||
      isShellTool(lower)) {
    return ToolApprovalRiskLevel.destructive;
  }
  if (entry.riskTier == 'tier1_workspace_write' || isEditTool(lower)) {
    return ToolApprovalRiskLevel.workspaceWrite;
  }
  return ToolApprovalRiskLevel.standard;
}

/// Resolves the raw semantic risk accent (before High Contrast promotion).
Color resolveToolApprovalRiskAccent(
  BistreThemeData theme,
  ToolActivityEntry entry, {
  Color? standardColor,
}) => switch (classifyToolApprovalRisk(entry)) {
  ToolApprovalRiskLevel.destructive => theme.statusErr,
  ToolApprovalRiskLevel.workspaceWrite => theme.statusWarn,
  ToolApprovalRiskLevel.standard => standardColor ?? theme.accentBrass,
};

/// Resolves the directional start-edge rail color for a pending tool approval.
Color resolveToolApprovalRiskRailColor(
  BistreThemeData theme,
  ToolActivityEntry entry, {
  Color? standardColor,
}) => theme.reducedEffects
    ? theme.borderControl
    : resolveToolApprovalRiskAccent(theme, entry, standardColor: standardColor);

/// Resolves decoded args, effective diff, and shell command for a tool entry.
({Map<String, Object?> args, String? diff, String shellCmd})
resolveToolPreviewData(
  ToolActivityEntry e,
  BistreLocalizationController l, {
  bool synthesizeDiff = true,
}) {
  final raw = e.argumentsJson.trim().isNotEmpty
      ? e.argumentsJson
      : (synthesizeDiff ? e.outputText : '');
  final args = memoizedDecodeToolArgs(e.id, raw);
  final rawDiff = e.diffText?.trim() ?? '';
  final diff = rawDiff.isNotEmpty
      ? rawDiff
      : (synthesizeDiff
            ? synthesizePendingEditDiff(e.toolName, args, l)
            : null);
  final cmd = isShellTool(e.toolName.toLowerCase())
      ? (args['command'] as String? ?? args['cmd'] as String? ?? '').trim()
      : '';
  return (args: args, diff: diff, shellCmd: cmd);
}

/// Shared bounded payload preview for pending main-chat and subagent tool approvals.
class ToolApprovalPreview extends StatelessWidget {
  const ToolApprovalPreview({
    super.key,
    required this.entry,
    this.compact = false,
    this.frameless = false,
    this.reduceMotionOverride = false,
  });

  final ToolActivityEntry entry;
  final bool compact, frameless, reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final d = resolveToolPreviewData(entry, l);
    final riskRail = resolveToolApprovalRiskRailColor(t, entry);
    final riskInk = BistreAccentOption.readableInk(
      riskRail,
      <Color>[t.bgCanvas, t.bgSurface],
      t.inkPrimary,
      minRatio: t.reducedEffects ? 7.0 : 4.5,
    );
    if (d.diff case final diff? when diff.isNotEmpty) {
      final path = (d.args['path'] ?? d.args['from'] ?? '').toString().trim();
      return ToolDiffViewer(
        diffText: diff,
        callId: entry.id,
        filePath: path.isNotEmpty ? path : null,
        maxHeight: compact ? 140 : 210,
        frameless: frameless,
      );
    }
    if (d.shellCmd.isNotEmpty) {
      return toolShellCommandBox(
        t,
        l,
        d.shellCmd,
        maxHeight: compact ? 96 : 110,
        frameless: frameless,
        reduceMotionOverride: reduceMotionOverride,
        startRailColor: riskRail,
        headerColor: riskInk,
      );
    }
    final fb = d.args.isNotEmpty
        ? clipText(const JsonEncoder.withIndent('  ').convert(d.args), 1200)
        : clipText(entry.outputText.trim(), 1200);
    return fb.isNotEmpty
        ? toolMonoScrollBox(
            t,
            fb,
            maxHeight: compact ? 110 : 132,
            frameless: frameless,
            headerLabel: l.t(L10nKey.studioTelemetryPayload),
            headerColor: riskInk,
            copySemanticsLabel: l.t(L10nKey.chatCodeCopy),
            copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
            reduceMotionOverride: reduceMotionOverride,
            startRailColor: riskRail,
            onCopy: () {
              BistreHaptics.confirm();
              unawaited(Clipboard.setData(ClipboardData(text: fb)));
            },
          )
        : const SizedBox.shrink();
  }
}

/// Compact monospace shell command preview with a copy-to-clipboard action.
Widget toolShellCommandBox(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String command, {
  double maxHeight = 110,
  bool frameless = false,
  bool reduceMotionOverride = false,
  Color? startRailColor,
  Color? headerColor,
}) => toolMonoScrollBox(
  theme,
  command,
  maxHeight: maxHeight,
  frameless: frameless,
  color: theme.inkPrimary,
  headerLabel: l10n.t(L10nKey.toolNameShell),
  headerColor: headerColor,
  copySemanticsLabel: l10n.t(L10nKey.chatCodeCopy),
  copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
  reduceMotionOverride: reduceMotionOverride,
  startRailColor: startRailColor ?? theme.accentBrass,
  onCopy: () {
    BistreHaptics.confirm();
    unawaited(Clipboard.setData(ClipboardData(text: command)));
  },
);

/// Bounded scrollable monospace code box for shell commands, payloads, and tool output.
Widget toolMonoScrollBox(
  BistreThemeData theme,
  String text, {
  double maxHeight = 132,
  bool frameless = false,
  Color? color,
  EdgeInsetsDirectional padding = const EdgeInsetsDirectional.all(8),
  Widget? trailing,
  String? headerLabel,
  Color? headerColor,
  String? copySemanticsLabel,
  String? copiedSemanticsLabel,
  VoidCallback? onCopy,
  bool reduceMotionOverride = false,
  Color? startRailColor,
}) {
  final div = theme.reducedEffects ? theme.borderControl : theme.borderHairline;
  final bg = frameless
      ? theme.surfaceWash(theme.bgCanvas, darkAlpha: 0.65, lightAlpha: 0.55)
      : theme.surfaceWash(theme.bgSurface, darkAlpha: 0.50, lightAlpha: 0.45);
  Color resolveInk(Color? c, Color fallback) => theme.reducedEffects
      ? BistreAccentOption.readableInk(
          c ?? theme.inkPrimary,
          <Color>[bg],
          theme.inkPrimary,
          minRatio: 7.0,
        )
      : (c ?? fallback);
  final mono = Directionality(
    textDirection: TextDirection.ltr,
    child: FocusableHorizontalScroller(
      fadeColor: bg,
      child: InkText(
        text,
        role: InkTextRole.codeBlock,
        color: resolveInk(color, theme.inkSecondary),
        textDirection: TextDirection.ltr,
      ),
    ),
  );
  final body = padding.pad(
    ScrollEdgeFade.singleChild(
      fadeColor: bg,
      child: mono,
    ).constrain(maxHeight: maxHeight),
  );
  final headerBg = theme.reducedEffects
      ? theme.bgSurface
      : theme.recessedSurfaceOn(bg);
  final Widget content;
  if (headerLabel == null && onCopy == null) {
    content = trailing == null
        ? body
        : bistreRow(
            [body.exp, trailing],
            max: true,
            crossAxisAlignment: CrossAxisAlignment.start,
          );
  } else {
    final resolvedHeader = theme.reducedEffects
        ? resolveInk(headerColor, theme.inkPrimary)
        : headerColor;
    content = BistreActionRow(
      builder: (ctx, hovered, focused) => bistreColumn([
        ColoredBox(
          color: headerBg,
          child: BistreSpacing.steb(10, 4, 4, 4).pad(
            bistreRow([
              if (startRailColor != null) ...[
                bistreDot(startRailColor, 6),
                const SizedBox(width: 6),
              ],
              InkText(
                headerLabel ?? '',
                role: InkTextRole.sectionEyebrow,
                color: resolvedHeader ?? theme.inkMuted,
                singleLine: true,
              ).exp,
              if (onCopy != null)
                RestAccessibleActions(
                  visible: hovered || focused || isTouchViewport(ctx),
                  reduceMotionOverride: reduceMotionOverride,
                  child: AdaptiveTapTarget(
                    compact: true,
                    child: BistreCopyIconButton(
                      size: 12,
                      dimension: 26,
                      semanticsLabel: copySemanticsLabel ?? '',
                      copiedSemanticsLabel: copiedSemanticsLabel,
                      onCopy: onCopy,
                    ),
                  ),
                ),
            ], max: true).constrain(minHeight: 26),
          ),
        ),
        FolioDivider(color: div),
        body,
      ], max: true),
    );
  }
  final stroke = startRailColor != null && !theme.reducedEffects
      ? BistreHsv.blendOver(
          startRailColor.withValues(alpha: theme.isDark ? 0.38 : 0.28),
          div,
        )
      : div;
  return ClipRRect(
    borderRadius: BistreRadius.chip,
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BistreRadius.chip,
        border: Border.all(color: stroke),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(color: bg, borderRadius: BistreRadius.chip),
        child: startRailColor == null
            ? content
            : Stack(
                children: [
                  BistreSpacing.only(s: 2).pad(content),
                  PositionedDirectional(
                    start: 0,
                    top: 0,
                    bottom: 0,
                    width: 2.5,
                    child: ColoredBox(
                      color: theme.reducedEffects
                          ? startRailColor
                          : startRailColor.withValues(
                              alpha: theme.isDark ? 0.85 : 0.72,
                            ),
                    ),
                  ),
                ],
              ),
      ),
    ),
  );
}

/// Synthesizes a clean unified diff preview for a pending `awaiting_approval` edit or write
/// tool call when core has not emitted `diffText` yet.
String? synthesizePendingEditDiff(
  String toolName,
  Map<String, Object?> args,
  BistreLocalizationController l10n,
) {
  if (!isEditTool(toolName.toLowerCase())) return null;
  final path = (args['path'] as String? ?? '').trim();
  final buf = StringBuffer();
  if (path.isNotEmpty) buf.writeln('--- $path\n+++ $path');
  void emit(String p, String s) {
    final lines = s.split('\n');
    for (final line in lines.take(80)) buf.writeln('$p$line');
    if (lines.length > 80) {
      buf.writeln(
        l10n.t(L10nKey.chatActivityDiffMoreLines, {'count': lines.length - 80}),
      );
    }
  }

  bool writePair(Map<String, Object?> m, {bool content = false}) {
    final oldStr = '${m['old_string'] ?? m['old_text'] ?? m['old'] ?? ''}';
    final newStr =
        '${m['new_string'] ?? m['new_text'] ?? m['new'] ?? (content ? m['content'] : null) ?? ''}';
    if (oldStr.isNotEmpty) emit('-', oldStr);
    if (newStr.isNotEmpty) emit('+', newStr);
    return oldStr.isNotEmpty || newStr.isNotEmpty;
  }

  if (args['edits'] case final List<Object?> edits when edits.isNotEmpty) {
    for (var i = 0; i < edits.length; i++) {
      if (edits[i] case final Map<String, Object?> item) {
        buf.writeln('@@ edit ${i + 1} @@');
        writePair(item);
      }
    }
    return buf.toString().trimRight();
  }
  return writePair(args, content: true) ? buf.toString().trimRight() : null;
}
