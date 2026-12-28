import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show isPhoneWidth, textScaleOf;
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

/// A picture sent with a message, shown as a 1 px hairline-framed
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

/// Folio file attachment row shown inside sent messages.
/// Pairs a direct file-type glyph, LTR-isolated monospace middle-ellipsized
/// filename, flat uppercase file-type badge, tabular size metadata, a flush
/// 2 px start-edge hover/focus rubric rail, and a quiet desktop hover/focus
/// inspect glyph (`>= 48 dp` direct touch target on mobile).
class SentAttachmentCard extends StatelessWidget {
  const SentAttachmentCard({
    super.key,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
    required this.onOpen,
    this.reduceMotionOverride = false,
  });

  final String name, mimeType;
  final int sizeBytes;
  final VoidCallback onOpen;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final stackMeta = phone && textScaleOf(context) >= 1.4;
    final icon = attachmentIconFor(mimeType, name);
    final badge = attachmentTypeBadgeFor(mimeType, name);
    final sizeText = sizeBytes > 0 ? l10n.fileSize(sizeBytes) : '';
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final nameWidget = Directionality(
      textDirection: TextDirection.ltr,
      child: InkText(
        middleEllipsis(name, max: 40),
        role: InkTextRole.codeBlock,
        color: theme.inkPrimary,
        singleLine: true,
      ),
    );
    return AdaptiveTapTarget(
      child: BistreInteractive(
        semanticsLabel: name,
        focusBorderRadius: 0,
        onTap: onOpen,
        builder: (_, hovered, focused) {
          final active = hovered || focused;
          final meta = Directionality(
            textDirection: TextDirection.ltr,
            child: bistreWrap([
              InkText.caption(
                badge,
                color: active ? theme.accentBrass : theme.inkMuted,
                fontWeight: FontWeight.w600,
                singleLine: true,
                tabularFigures: true,
              ),
              if (sizeText.isNotEmpty) ...[
                InkText.caption(
                  '\u00b7',
                  color: theme.inkMuted,
                  singleLine: true,
                ),
                InkText.caption(
                  sizeText,
                  color: theme.inkMuted,
                  singleLine: true,
                  tabularFigures: true,
                ),
              ],
            ], spacing: 6),
          );
          final inspectInk = BistreAccentOption.readableInk(
            active
                ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
                : theme.inkMuted,
            <Color>[theme.bgSurface],
            theme.inkPrimary,
          );
          final inspectGlyph = BistreUiIcon.eye.glyph(12, inspectInk);
          return Stack(
            children: [
              ColoredBox(
                color: active ? theme.hoverTint : const Color(0x00000000),
                child: BistreSpacing.steb(12, phone ? 8 : 7, 10, phone ? 8 : 7)
                    .pad(
                      bistreRow(
                        [
                          icon.glyph(14, theme.accentBrass),
                          if (stackMeta)
                            bistreColumn(
                              [nameWidget, meta],
                              spacing: 2,
                              start: true,
                            ).exp
                          else ...[
                            nameWidget.exp,
                            meta,
                          ],
                          inspectGlyph,
                        ],
                        spacing: 8,
                        max: true,
                      ),
                    ),
              ).constrain(minHeight: phone ? 48.0 : 34.0),
              if (active)
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  width: 2,
                  child: ColoredBox(
                    key: const ValueKey<String>('sent_att_active_rail'),
                    color: railColor,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// Multi-attachment ledger for sent messages. Composes 1, 2, 3, and 4+
/// image plates with disciplined aspect-ratio rhythm on recessed hairline frames,
/// separates audio players from a hairline-ruled vertical document ledger that
/// scales cleanly to unlimited attachments without horizontal chip overflow.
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
    List<EngineNodeAttachment> photos, {
    bool hasDocumentLedger = false,
  }) {
    final compact = MediaQuery.sizeOf(context).width < 420;
    const gap = BistreSpacing.s8;
    if (photos.length == 1) {
      return ConstrainedBox(
        key: const Key('sent_photo_gallery_1'),
        constraints: BoxConstraints(maxWidth: hasDocumentLedger ? 256 : 360),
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
    final phone = isPhoneWidth(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final ledgerBg = theme.bgSurface.withValues(
      alpha: theme.isDark ? 0.36 : 0.42,
    );
    final totalFileCount = files.length + overflow;

    return bistreColumn(
      [
        if (photos.isNotEmpty)
          _buildPhotoGallery(
            context,
            photos,
            hasDocumentLedger: files.isNotEmpty || overflow > 0,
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
          DecoratedBox(
            key: const ValueKey<String>('sent_attachments_ledger'),
            decoration: BoxDecoration(
              color: ledgerBg,
              border: Border(
                top: BorderSide(color: hairline),
                bottom: BorderSide(color: hairline),
              ),
            ),
            child: bistreColumn([
              if (totalFileCount > 1) ...[
                BistreSpacing.steb(12, 6, 10, 5).pad(
                  bistreRow(
                    [
                      InkText(
                        l10n.t(L10nKey.chatContextCatAttachments, {
                          'count': totalFileCount,
                        }),
                        role: InkTextRole.sectionEyebrow,
                        color: theme.inkMuted,
                        isHeader: true,
                        singleLine: true,
                        tabularFigures: true,
                      ).exp,
                    ],
                    spacing: 8,
                    max: true,
                  ),
                ),
                const FolioDivider(),
              ],
              for (var i = 0; i < files.length; i++) ...[
                if (i > 0) const FolioDivider(),
                SentAttachmentCard(
                  name: files[i].name,
                  mimeType: files[i].mimeType,
                  sizeBytes: files[i].sizeBytes,
                  reduceMotionOverride: reduceMotionOverride,
                  onOpen: () => onOpenAttachment(files[i]),
                ),
              ],
              if (overflow > 0) ...[
                if (files.isNotEmpty) const FolioDivider(),
                AdaptiveTapTarget(
                  child: BistreInteractive(
                    key: const Key('sent_attachments_overflow'),
                    focusBorderRadius: 0,
                    semanticsLabel: l10n.t(L10nKey.viewerMoreAttachments, {
                      'count': overflow,
                    }),
                    onTap: () => onOpenAttachment(
                      attachments[kMaxInlineMessageAttachments],
                    ),
                    builder: (_, hovered, focused) {
                      final active = hovered || focused;
                      final railColor = theme.reducedEffects
                          ? theme.borderControl
                          : theme.accentBrass;
                      return Stack(
                        children: [
                          ColoredBox(
                            color: active
                                ? theme.hoverTint
                                : const Color(0x00000000),
                            child: BistreSpacing.steb(12, 7, 10, 7)
                                .pad(
                                  bistreRow(
                                    [
                                      BistreUiIcon.paperclip.glyph(
                                        12,
                                        theme.accentBrass,
                                      ),
                                      InkText.caption(
                                        () {
                                          final raw = l10n.t(
                                            L10nKey.viewerMoreAttachments,
                                            {'count': overflow},
                                          );
                                          return l10n.textDirection ==
                                                  TextDirection.rtl
                                              ? raw.replaceFirst(
                                                  '+$overflow',
                                                  l10n.isolateLtr('+$overflow'),
                                                )
                                              : raw;
                                        }(),
                                        color: theme.inkSecondary,
                                        fontWeight: FontWeight.w500,
                                        singleLine: true,
                                        tabularFigures: true,
                                      ).exp,
                                    ],
                                    spacing: 8,
                                    max: true,
                                  ),
                                )
                                .constrain(minHeight: phone ? 48.0 : 32.0),
                          ),
                          if (active)
                            PositionedDirectional(
                              start: 0,
                              top: 0,
                              bottom: 0,
                              width: 2,
                              child: ColoredBox(color: railColor),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ], max: true),
          ),
      ],
      spacing: BistreSpacing.s8,
      start: true,
    );
  }
}
