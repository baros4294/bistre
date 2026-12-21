import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/sent_picture_thumb.dart';
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_rows.dart' show ToolTimelineRow;
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_timeline_view.dart';
import 'turn_timeline.dart' show ToolTimelineStep, TurnTimelineStep;

/// Collapsed `Thought <duration>` disclosure row inside a tool turn (zero `#N` numbering).
class CollapsibleThoughtRow extends StatefulWidget {
  const CollapsibleThoughtRow({
    super.key,
    required this.text,
    required this.durationMs,
    this.initiallyOpen = false,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    this.onQuote,
    this.onOpenLink,
  });

  final String text;
  final int durationMs;
  final bool initiallyOpen;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuote;
  final ValueChanged<String>? onOpenLink;

  @override
  State<CollapsibleThoughtRow> createState() => CollapsibleThoughtRowState();
}

class CollapsibleThoughtRowState extends State<CollapsibleThoughtRow> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = widget.durationMs > 0
        ? l10n.t(L10nKey.chatThinkingDuration, <String, Object?>{
            'duration': l10n.formatDuration(
              widget.durationMs < 1000 ? 1000 : widget.durationMs,
            ),
          })
        : l10n.t(L10nKey.chatThinkingLabel);

    return _DisclosureActivityRow(
      label: label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkMuted,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MarkdownFolioView(
            markdown: widget.text,
            onCopyCode: widget.onCopyCode,
            onOpenLink: widget.onOpenLink,
            renderMath: widget.renderMath,
            foldCodeBlocks: widget.foldCodeBlocks,
            compact: true,
          ),
          if (widget.onQuote != null)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: BistreIconButton(
                icon: BistreUiIcon.reply,
                size: 12,
                dimension: 24,
                semanticsLabel: l10n.t(L10nKey.chatActionReply),
                onPressed: () => widget.onQuote!(widget.text),
              ),
            ),
        ],
      ),
    );
  }
}

/// Borderless grouped row for consecutive completed reads or skill loads.
class GroupedActionRow extends StatefulWidget {
  const GroupedActionRow({
    super.key,
    required this.icon,
    required this.label,
    required this.entries,
    this.onOpenLink,
    this.onRewindCheckpoint,
  });

  final BistreUiIcon icon;
  final String label;
  final List<ToolActivityEntry> entries;
  final ValueChanged<String>? onOpenLink;
  final ValueChanged<String>? onRewindCheckpoint;

  @override
  State<GroupedActionRow> createState() => GroupedActionRowState();
}

class GroupedActionRowState extends State<GroupedActionRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return _DisclosureActivityRow(
      label: widget.label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkSecondary,
      leadingIcon: widget.icon,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < widget.entries.length; i++) ...[
            if (i > 0) const SizedBox(height: 4),
            ToolTimelineRow(
              key: ValueKey<String>(widget.entries[i].id),
              entry: widget.entries[i],
              onOpenLink: widget.onOpenLink,
              onRewindCheckpoint: widget.onRewindCheckpoint,
            ),
          ],
        ],
      ),
    );
  }
}

class _DisclosureActivityRow extends StatelessWidget {
  const _DisclosureActivityRow({
    required this.label,
    required this.open,
    required this.onToggle,
    required this.color,
    required this.child,
    this.leadingIcon,
  });

  final String label;
  final bool open;
  final VoidCallback onToggle;
  final Color color;
  final Widget child;
  final BistreUiIcon? leadingIcon;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final chevron = BistreIcon(
      open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
      size: 11,
      color: theme.inkMuted,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ActivityRowTap(
          semanticsLabel: label,
          expanded: open,
          onPressed: onToggle,
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 2),
            child: Row(
              children: [
                if (leadingIcon case final icon?)
                  BistreIcon(icon, size: 12, color: theme.inkMuted)
                else
                  chevron,
                const SizedBox(width: 6),
                Expanded(
                  child: InkText(
                    label,
                    role: InkTextRole.captionMeta,
                    color: color,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (leadingIcon != null) chevron,
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 16, top: 4),
            child: child,
          ),
        ),
      ],
    );
  }
}

/// Zero-`saveLayer` top gradient fade over the live Markdown peek viewport.
class TopPeekFadePainter extends CustomPainter {
  const TopPeekFadePainter(this.baseColor);

  final Color baseColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    final fadeHeight = size.height < 28 ? size.height * 0.4 : 24.0;
    final rect = Rect.fromLTWH(0, 0, size.width, fadeHeight);
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[baseColor, baseColor.withValues(alpha: 0)],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(TopPeekFadePainter oldDelegate) =>
      oldDelegate.baseColor != baseColor;
}

/// Clickable strip of images returned by tool calls (e.g. `read` on a workspace image).
class ToolResultImages extends StatelessWidget {
  const ToolResultImages({
    super.key,
    required this.images,
    this.pathResolver,
    this.onOpen,
  });

  final List<EngineNodeAttachment> images;
  final String Function(EngineNodeAttachment)? pathResolver;
  final ValueChanged<EngineNodeAttachment>? onOpen;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      children: [
        for (final img in images)
          SentPictureThumb(
            path: pathResolver != null ? pathResolver!(img) : img.blobRelPath,
            name: img.name,
            onOpen: () => onOpen?.call(img),
          ),
      ],
    );
  }
}

/// Collects consecutive completed tool steps starting at [start] whose tool names satisfy [match].
List<ToolActivityEntry> takeCompletedToolGroup(
  List<TurnTimelineStep> steps,
  int start,
  bool Function(String toolName) match,
) {
  final group = <ToolActivityEntry>[];
  for (var j = start; j < steps.length; j++) {
    final candidate = steps[j];
    if (candidate is! ToolTimelineStep) break;
    final entry = candidate.entry;
    if (entry.status != 'completed' || !match(entry.toolName)) break;
    group.add(entry);
  }
  return group;
}
