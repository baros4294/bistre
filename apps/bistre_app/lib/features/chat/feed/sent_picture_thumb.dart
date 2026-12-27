import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import 'folio_message_cards.dart' show attachmentIconFor, middleEllipsis;

/// Side of a sent picture's thumbnail, in logical pixels.
const double kSentThumbSide = 96;

/// Longest side a thumbnail is decoded at, in pixels (three times its side, for 3x screens),
/// so a large photo never decodes in full for a 96 dp tile.
const int kSentThumbDecodePx = 288;

/// A picture sent with a message, shown as an editorial hairline-framed thumbnail that
/// opens its preview; a file that cannot be read shows its type icon instead.
class SentPictureThumb extends StatefulWidget {
  const SentPictureThumb({
    super.key,
    required this.path,
    required this.name,
    required this.onOpen,
  });

  final String path, name;
  final VoidCallback onOpen;

  @override
  State<SentPictureThumb> createState() => _SentPictureThumbState();
}

class _SentPictureThumbState extends State<SentPictureThumb> {
  bool? _exists;

  @override
  void initState() {
    super.initState();
    _syncPath();
  }

  @override
  void didUpdateWidget(covariant SentPictureThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _syncPath();
  }

  void _syncPath() {
    final p = widget.path.trim();
    _exists = p.isEmpty ? false : null;
    if (p.isNotEmpty) unawaited(_probe(p));
  }

  Future<void> _probe(String p) async {
    final ok = (await FileStat.stat(p)).type == FileSystemEntityType.file;
    if (mounted && widget.path.trim() == p && _exists != ok) {
      setState(() => _exists = ok);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    Widget loading() => BistreUiIcon.eye.glyph(20, theme.inkMuted).centered;
    Widget fallback() => BistreUiIcon.eyeOff.glyph(20, theme.inkMuted).centered;
    final Widget body = switch (_exists) {
      false => fallback(),
      null => loading(),
      true => Image(
        image: ResizeImage(
          FileImage(File(widget.path)),
          width: kSentThumbDecodePx,
          height: kSentThumbDecodePx,
          policy: ResizeImagePolicy.fit,
        ),
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        frameBuilder: (_, child, frame, wasSynchronouslyLoaded) =>
            wasSynchronouslyLoaded || frame != null ? child : loading(),
        errorBuilder: (_, _, _) => fallback(),
      ),
    };
    return BistreInteractive(
      semanticsLabel: widget.name,
      focusBorderRadius: BistreRadius.r10,
      onTap: widget.onOpen,
      builder: (_, hovered, _) {
        final border = theme.reducedEffects
            ? theme.borderControl
            : hovered
            ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.55 : 0.45)
            : theme.borderHairline;
        return bistrePanel(
          theme.bgElevated,
          radius: BistreRadius.card,
          border: border,
          child: ClipRRect(
            borderRadius: const BorderRadius.all(
              Radius.circular(BistreRadius.r10 - 1),
            ),
            child: SizedBox.square(
              dimension: kSentThumbSide,
              child: ColoredBox(color: theme.bgElevated, child: body),
            ),
          ),
        );
      },
    );
  }
}

/// Editorial folio file attachment tile shown inside sent messages.
/// Pairs a direct file-type glyph, middle-ellipsized filename, and tabular size
/// metadata on a quiet borderless tonal surface (1 px border in High Contrast).
class SentAttachmentCard extends StatelessWidget {
  const SentAttachmentCard({
    super.key,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
    required this.onOpen,
  });

  final String name, mimeType;
  final int sizeBytes;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final icon = attachmentIconFor(mimeType, name);
    final sizeText = sizeBytes > 0 ? l10n.fileSize(sizeBytes) : '';
    final maxW = (MediaQuery.sizeOf(context).width - 64).clamp(160.0, 290.0);
    return BistreInteractive(
      semanticsLabel: name,
      onTap: onOpen,
      builder: (_, hovered, _) {
        final fill = hovered
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
            : theme.bgSurface;
        final border = theme.reducedEffects
            ? theme.borderControl
            : hovered
            ? theme.borderHairline
            : null;
        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxW),
          child: bistrePanel(
            fill,
            radius: BistreRadius.chip,
            border: border,
            padding: BistreSpacing.steb(10, 7, 10, 7),
            child: bistreRow([
              icon.glyph(14, theme.accentBrass),
              bistreColumn(
                [
                  InkText.caption(
                    middleEllipsis(name),
                    color: theme.inkPrimary,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ),
                  if (sizeText.isNotEmpty)
                    InkText.caption(
                      sizeText,
                      color: theme.inkMuted,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                ],
                spacing: 1,
                start: true,
              ).flexible,
              if (hovered) BistreUiIcon.eye.glyph(12, theme.inkMuted),
            ], spacing: 8),
          ),
        );
      },
    );
  }
}
