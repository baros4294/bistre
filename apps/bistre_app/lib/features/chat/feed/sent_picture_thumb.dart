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
import '../composer/composer_attachments_tray.dart' show attachmentTypeBadgeFor;
import 'folio_message_cards.dart' show attachmentIconFor, middleEllipsis;

/// Side of a sent picture's standalone thumbnail, in logical pixels.
const double kSentThumbSide = 96;

/// Longest side a thumbnail is decoded at, in pixels (three times its side, for 3x screens),
/// so a large photo never decodes in full for a tile.
const int kSentThumbDecodePx = 288;

/// Maximum inline attachments rendered directly in a message before collapsing
/// the remainder into a tabular overflow trigger.
const int kMaxInlineMessageAttachments = 4;

/// A picture sent with a message, shown as an editorial 1 px hairline-framed
/// recessed plate that opens its lightbox; an unreadable file shows its fallback glyph.
class SentPictureThumb extends StatefulWidget {
  const SentPictureThumb({
    super.key,
    required this.path,
    required this.name,
    required this.onOpen,
    this.reduceMotionOverride = false,
    this.expand = false,
  });

  final String path, name;
  final VoidCallback onOpen;
  final bool reduceMotionOverride;
  final bool expand;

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
    final plateFill = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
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
                scale: hovered && _exists == true ? 1.02 : 1.0,
                duration: BistreMotion.micro,
                curve: BistreMotion.easeOut,
                child: body,
              );
        final content = ColoredBox(
          color: plateFill,
          child: SizedBox.expand(child: scaledBody),
        );
        return bistrePanel(
          plateFill,
          radius: BistreRadius.card,
          border: border,
          child: ClipRRect(
            borderRadius: const BorderRadius.all(
              Radius.circular(BistreRadius.r10 - 1),
            ),
            child: widget.expand
                ? content
                : SizedBox.square(dimension: kSentThumbSide, child: content),
          ),
        );
      },
    );
  }
}

/// Editorial folio file attachment plate shown inside sent messages.
/// Pairs an `InkTextRole.sectionEyebrow` file type + LTR-pinned tabular size,
/// single-line LTR ellipsis filename/path truncation, quiet hover/focus Open
/// affordance, and `>= 48 dp` mobile touch ergonomics on a 1 px recessed plate.
class SentAttachmentCard extends StatefulWidget {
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
  State<SentAttachmentCard> createState() => _SentAttachmentCardState();
}

class _SentAttachmentCardState extends State<SentAttachmentCard> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final icon = attachmentIconFor(widget.mimeType, widget.name);
    final typeBadge = attachmentTypeBadgeFor(widget.mimeType, widget.name);
    final sizeText = widget.sizeBytes > 0
        ? l10n.fileSize(widget.sizeBytes)
        : '';
    final maxW = (MediaQuery.sizeOf(context).width - 48).clamp(180.0, 310.0);
    final baseFill = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
    final eyebrowText = sizeText.isNotEmpty
        ? '$typeBadge \u00b7 $sizeText'
        : typeBadge;

    return AdaptiveTapTarget(
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (focused) {
          if (_focused != focused) setState(() => _focused = focused);
        },
        child: BistreInteractive(
          semanticsLabel: widget.name,
          onTap: widget.onOpen,
          builder: (_, hovered, _) {
            final active = hovered || _focused;
            final fill = hovered
                ? BistreHsv.blendOver(theme.hoverTint, baseFill)
                : baseFill;
            final border = theme.reducedEffects
                ? theme.borderControl
                : active
                ? theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.56 : 0.44,
                  )
                : theme.borderHairline;
            final accentColor = theme.reducedEffects
                ? theme.borderControl
                : theme.accentBrass;
            return ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW),
              child: bistrePanel(
                fill,
                radius: BistreRadius.chip,
                border: border,
                padding: BistreSpacing.steb(11, 8, 11, 8),
                child: bistreRow([
                  icon.glyph(14, accentColor),
                  bistreColumn(
                    [
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: InkText(
                          eyebrowText,
                          role: InkTextRole.sectionEyebrow,
                          color: theme.inkMuted,
                          singleLine: true,
                          tabularFigures: true,
                        ),
                      ),
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: InkText.caption(
                          middleEllipsis(widget.name, max: 34),
                          color: theme.inkPrimary,
                          fontWeight: FontWeight.w500,
                          singleLine: true,
                        ),
                      ),
                    ],
                    spacing: 2,
                    start: true,
                  ).flexible,
                  if (active)
                    BistreUiIcon.eye.glyph(
                      12,
                      theme.reducedEffects
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                    ),
                ], spacing: 9),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Editorial multi-attachment strip for sent messages. Composes 1, 2, 3, and 4+
/// image plates with disciplined aspect-ratio rhythm on recessed hairline frames,
/// separates audio players and document plates, and caps inline items with a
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

  Widget _photoPlate(EngineNodeAttachment a, {bool expand = true}) =>
      SentPictureThumb(
        path: attachmentPath!(a),
        name: a.name,
        reduceMotionOverride: reduceMotionOverride,
        expand: expand,
        onOpen: () => onOpenAttachment(a),
      );

  Widget _buildPhotoGallery(
    BuildContext context,
    List<EngineNodeAttachment> photos,
  ) {
    final compact = MediaQuery.sizeOf(context).width < 420;
    const gap = BistreSpacing.s8;
    if (photos.length == 1) {
      return ConstrainedBox(
        key: const Key('sent_photo_gallery_1'),
        constraints: const BoxConstraints(maxWidth: 360),
        child: AspectRatio(aspectRatio: 16 / 10, child: _photoPlate(photos[0])),
      );
    }
    if (photos.length == 2) {
      return ConstrainedBox(
        key: const Key('sent_photo_gallery_2'),
        constraints: const BoxConstraints(maxWidth: 420),
        child: Row(
          children: [
            Expanded(
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: _photoPlate(photos[0]),
              ),
            ),
            const SizedBox(width: gap),
            Expanded(
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: _photoPlate(photos[1]),
              ),
            ),
          ],
        ),
      );
    }
    if (photos.length == 3) {
      final h = compact ? 168.0 : 212.0;
      return ConstrainedBox(
        key: const Key('sent_photo_gallery_3'),
        constraints: const BoxConstraints(maxWidth: 420),
        child: SizedBox(
          height: h,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(flex: 3, child: _photoPlate(photos[0])),
              const SizedBox(width: gap),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _photoPlate(photos[1])),
                    const SizedBox(height: gap),
                    Expanded(child: _photoPlate(photos[2])),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return ConstrainedBox(
      key: const Key('sent_photo_gallery_grid'),
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: _photoPlate(photos[0]),
                ),
              ),
              const SizedBox(width: gap),
              Expanded(
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: _photoPlate(photos[1]),
                ),
              ),
            ],
          ),
          const SizedBox(height: gap),
          Row(
            children: [
              Expanded(
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: _photoPlate(photos[2]),
                ),
              ),
              const SizedBox(width: gap),
              Expanded(
                child: AspectRatio(
                  aspectRatio: 4 / 3,
                  child: _photoPlate(photos[3]),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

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
    final overflowBase = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);

    return bistreColumn(
      [
        if (photos.isNotEmpty) _buildPhotoGallery(context, photos),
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
                AdaptiveTapTarget(
                  child: BistreInteractive(
                    key: const Key('sent_attachments_overflow'),
                    semanticsLabel: l10n.t(L10nKey.viewerMoreAttachments, {
                      'count': overflow,
                    }),
                    onTap: () => onOpenAttachment(
                      attachments[kMaxInlineMessageAttachments],
                    ),
                    builder: (_, hovered, _) => bistrePanel(
                      hovered
                          ? BistreHsv.blendOver(theme.hoverTint, overflowBase)
                          : overflowBase,
                      radius: BistreRadius.chip,
                      border: theme.reducedEffects
                          ? theme.borderControl
                          : theme.borderHairline,
                      padding: BistreSpacing.steb(11, 8, 11, 8),
                      child: Directionality(
                        textDirection: TextDirection.ltr,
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
