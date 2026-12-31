import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/sent_picture_thumb.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_rows.dart' show ToolTimelineRow;
import 'inline_sources_drawer.dart' show ActivityRowTap;
import 'tool_timeline_view.dart';

/// Collapsed `Thought <duration>` disclosure row inside a tool turn (zero `#N` numbering).
class CollapsibleThoughtRow extends StatefulWidget {
  const CollapsibleThoughtRow({
    super.key,
    required this.text,
    required this.durationMs,
    this.streamRope,
    this.streamId,
    this.streamVersion = 0,
    this.isStreaming = false,
    this.initiallyOpen = false,
    required this.renderMath,
    required this.foldCodeBlocks,
    this.reduceMotionOverride = false,
    required this.onCopyCode,
    this.onQuote,
    this.onOpenLink,
  });

  final String text;
  final LiveTextRope? streamRope;
  final Object? streamId;
  final int durationMs, streamVersion;
  final bool isStreaming,
      initiallyOpen,
      renderMath,
      foldCodeBlocks,
      reduceMotionOverride;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuote, onOpenLink;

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
        ? l10n.t(L10nKey.chatThinkingDuration, {
            'duration': l10n.formatDuration(
              widget.durationMs < 1000 ? 1000 : widget.durationMs,
            ),
          })
        : l10n.t(L10nKey.chatThinkingLabel);

    return _disclosureActivityRow(
      context,
      theme,
      label: label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkMuted,
      reduceMotionOverride: widget.reduceMotionOverride,
      childBuilder: (_) => bistreColumn([
        MarkdownFolioView(
          markdown: widget.streamRope != null ? '' : widget.text,
          streamRope: widget.streamRope,
          streamId: widget.streamId,
          streamVersion: widget.streamVersion,
          onCopyCode: widget.onCopyCode,
          onOpenLink: widget.onOpenLink,
          renderMath: widget.renderMath,
          foldCodeBlocks: widget.foldCodeBlocks,
          compact: true,
          isStreaming: widget.isStreaming,
        ),
        if (widget.onQuote != null)
          BistreIconButton(
            icon: BistreUiIcon.reply,
            size: 12,
            dimension: 24,
            semanticsLabel: l10n.t(L10nKey.chatActionReply),
            onPressed: () =>
                widget.onQuote!(widget.streamRope?.text.trim() ?? widget.text),
          ).align(AlignmentDirectional.centerEnd),
      ]),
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
    this.reduceMotionOverride = false,
    this.onOpenLink,
    this.onRewindCheckpoint,
  });

  final BistreUiIcon icon;
  final String label;
  final List<ToolActivityEntry> entries;
  final bool reduceMotionOverride;
  final ValueChanged<String>? onOpenLink, onRewindCheckpoint;

  @override
  State<GroupedActionRow> createState() => GroupedActionRowState();
}

class GroupedActionRowState extends State<GroupedActionRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return _disclosureActivityRow(
      context,
      theme,
      label: widget.label,
      open: _open,
      onToggle: () => setState(() => _open = !_open),
      color: theme.inkSecondary,
      leadingIcon: widget.icon,
      reduceMotionOverride: widget.reduceMotionOverride,
      childBuilder: (_) => bistreColumn([
        for (final entry in widget.entries)
          ToolTimelineRow(
            key: ValueKey(entry.id),
            entry: entry,
            reduceMotionOverride: widget.reduceMotionOverride,
            onOpenLink: widget.onOpenLink,
            onRewindCheckpoint: widget.onRewindCheckpoint,
          ),
      ], spacing: 4),
    );
  }
}

Widget _disclosureActivityRow(
  BuildContext context,
  BistreThemeData theme, {
  required String label,
  required bool open,
  required VoidCallback onToggle,
  required Color color,
  required WidgetBuilder childBuilder,
  BistreUiIcon? leadingIcon,
  bool reduceMotionOverride = false,
}) {
  final chevron = VSyncDisclosureChevron(
    open: open,
    size: 11,
    color: open ? theme.inkPrimary : theme.inkMuted,
    reduceMotionOverride: reduceMotionOverride,
  );
  final guideColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  return bistreColumn([
    ActivityRowTap(
      semanticsLabel: label,
      expanded: open,
      onPressed: onToggle,
      child: BistreSpacing.symV(3).pad(
        bistreRow(
          [
            if (leadingIcon != null)
              leadingIcon.glyph(12, open ? theme.inkSecondary : theme.inkMuted),
            InkText.caption(
              label,
              color: open ? theme.inkPrimary : color,
              fontWeight: open ? FontWeight.w500 : FontWeight.w400,
              singleLine: true,
              tabularFigures: true,
            ).exp,
            chevron,
          ],
          spacing: 6,
          max: true,
        ),
      ),
    ),
    DisclosureReveal(
      open: open,
      reduceMotionOverride: reduceMotionOverride,
      childBuilder: (ctx) => BistreSpacing.only(s: 6, t: 4).pad(
        DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(start: BorderSide(color: guideColor)),
          ),
          child: BistreSpacing.only(s: 10).pad(childBuilder(ctx)),
        ),
      ),
    ),
  ]);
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
  Widget build(BuildContext context) => bistreWrap([
    for (final img in images)
      SentPictureThumb(
        path: pathResolver != null ? pathResolver!(img) : img.blobRelPath,
        name: img.name,
        onOpen: () => onOpen?.call(img),
      ),
  ], spacing: BistreSpacing.s8);
}
