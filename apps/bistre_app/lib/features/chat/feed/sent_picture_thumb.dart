import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../audio/audio_playback_card.dart';
import 'folio_message_cards.dart' show attachmentIconFor, middleEllipsis;

/// Side of a sent picture's thumbnail, in logical pixels.
const double kSentThumbSide = 96;

/// Longest side a thumbnail is decoded at, in pixels (three times its side, for 3x screens),
/// so a large photo never decodes in full for a 96 dp tile.
const int kSentThumbDecodePx = 288;

/// Maximum inline attachments rendered directly in a message before collapsing
/// the remainder into a tabular overflow trigger.
const int kMaxInlineMessageAttachments = 4;

/// A picture sent with a message, shown as an editorial hairline-framed plate that
/// opens its lightbox; a file that cannot be read shows its type icon instead.
class SentPictureThumb extends StatefulWidget {
  const SentPictureThumb({
    super.key,
    required this.path,
    required this.name,
    required this.onOpen,
    this.reduceMotionOverride = false,
  });

  final String path, name;
  final VoidCallback onOpen;
  final bool reduceMotionOverride;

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
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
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
            ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.60 : 0.48)
            : theme.borderHairline;
        final scaledBody = reduce
            ? body
            : AnimatedScale(
                scale: hovered && _exists == true ? 1.03 : 1.0,
                duration: BistreMotion.micro,
                curve: BistreMotion.easeOut,
                child: body,
              );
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
              child: ColoredBox(
                color: theme.bgElevated,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    scaledBody,
                    if (hovered && _exists == true)
                      PositionedDirectional(
                        end: 6,
                        bottom: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: theme.bgElevated.withValues(alpha: 0.88),
                            borderRadius: BistreRadius.control,
                          ),
                          child: const Padding(
                            padding: EdgeInsetsDirectional.all(4),
                            child: BistreIcon(BistreUiIcon.eye, size: 12),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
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

/// Editorial multi-attachment strip for sent messages. Separates image plates
/// from document cards for clean visual rhythm and caps inline items with a
/// tabular `+N more` trigger that opens the full multi-attachment lightbox.
class SentAttachmentStrip extends StatelessWidget {
  const SentAttachmentStrip({
    super.key,
    required this.attachments,
    required this.onOpenAttachment,
    this.attachmentPath,
    this.reduceMotionOverride = false,
  });

  final List<EngineNodeAttachment> attachments;
  final String Function(EngineNodeAttachment)? attachmentPath;
  final ValueChanged<EngineNodeAttachment> onOpenAttachment;
  final bool reduceMotionOverride;

  bool _isPhoto(EngineNodeAttachment a) =>
      attachmentPath != null &&
      a.mimeType.startsWith('image/') &&
      a.mimeType != 'image/svg+xml';

  bool _isAudio(EngineNodeAttachment a) =>
      a.mimeType.toLowerCase().startsWith('audio/');

  @override
  Widget build(BuildContext context) {
    final visible = attachments.take(kMaxInlineMessageAttachments).toList();
    final overflow = attachments.length - visible.length;
    final photos = <EngineNodeAttachment>[
      for (final a in visible)
        if (_isPhoto(a)) a,
    ];
    final audios = <EngineNodeAttachment>[
      for (final a in visible)
        if (_isAudio(a)) a,
    ];
    final files = <EngineNodeAttachment>[
      for (final a in visible)
        if (!_isPhoto(a) && !_isAudio(a)) a,
    ];
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    return bistreColumn(
      [
        if (photos.isNotEmpty)
          bistreWrap(
            [
              for (final a in photos)
                SentPictureThumb(
                  path: attachmentPath!(a),
                  name: a.name,
                  reduceMotionOverride: reduceMotionOverride,
                  onOpen: () => onOpenAttachment(a),
                ),
            ],
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
          ),
        if (audios.isNotEmpty)
          for (final a in audios)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: AudioPlaybackCard(
                title: a.name,
                sizeBytes: a.sizeBytes,
                reduceMotionOverride: reduceMotionOverride,
                onOpenViewer: () => onOpenAttachment(a),
              ),
            ),
        if (files.isNotEmpty || overflow > 0)
          bistreWrap(
            [
              for (final a in files)
                SentAttachmentCard(
                  name: a.name,
                  mimeType: a.mimeType,
                  sizeBytes: a.sizeBytes,
                  onOpen: () => onOpenAttachment(a),
                ),
              if (overflow > 0)
                BistreInteractive(
                  key: const Key('sent_attachments_overflow'),
                  semanticsLabel: l10n.t(L10nKey.viewerMoreAttachments, {
                    'count': overflow,
                  }),
                  onTap: () => onOpenAttachment(
                    attachments[kMaxInlineMessageAttachments],
                  ),
                  builder: (_, hovered, _) => bistrePanel(
                    hovered
                        ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                        : theme.bgSurface,
                    radius: BistreRadius.chip,
                    border: theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline,
                    padding: BistreSpacing.steb(10, 7, 10, 7),
                    child: InkText.caption(
                      l10n.t(L10nKey.viewerMoreAttachments, {
                        'count': overflow,
                      }),
                      color: theme.inkSecondary,
                      fontWeight: FontWeight.w500,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                  ),
                ),
            ],
            spacing: BistreSpacing.s8,
            runSpacing: 6,
            center: true,
          ),
      ],
      spacing: BistreSpacing.s8,
      start: true,
    );
  }
}
