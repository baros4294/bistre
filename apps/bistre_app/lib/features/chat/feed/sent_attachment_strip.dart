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
import 'sent_picture_thumb.dart';

Widget _buildAttachmentLedgerRow({
  Key? interactiveKey,
  Key? activeRailKey,
  required BistreThemeData theme,
  required String semanticsLabel,
  required EdgeInsetsGeometry padding,
  required double minHeight,
  required VoidCallback onTap,
  required Widget Function(bool active) childBuilder,
}) {
  final railColor = theme.reducedEffects
      ? theme.borderControl
      : theme.accentBrass;
  return AdaptiveTapTarget(
    child: BistreInteractive(
      key: interactiveKey,
      semanticsLabel: semanticsLabel,
      focusBorderRadius: 0,
      onTap: onTap,
      builder: (_, hovered, focused) {
        final active = hovered || focused;
        return Stack(
          children: [
            ColoredBox(
              color: active ? theme.hoverTint : const Color(0x00000000),
              child: padding.pad(childBuilder(active)),
            ).constrain(minHeight: minHeight),
            if (active)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 0,
                width: 2,
                child: ColoredBox(key: activeRailKey, color: railColor),
              ),
          ],
        );
      },
    ),
  );
}

/// Folio file attachment row shown inside sent messages.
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
    final scale = textScaleOf(context);
    final stackMeta = scale >= 1.6 || (phone && scale >= 1.4);
    final icon = attachmentIconFor(mimeType, name);
    final badge = attachmentTypeBadgeFor(mimeType, name);
    final sizeText = sizeBytes > 0 ? l10n.fileSize(sizeBytes) : '';
    final nameWidget = Directionality(
      textDirection: TextDirection.ltr,
      child: InkText(
        middleEllipsis(name, max: 40),
        role: InkTextRole.codeBlock,
        color: theme.inkPrimary,
        singleLine: true,
      ),
    );
    return _buildAttachmentLedgerRow(
      activeRailKey: const ValueKey<String>('sent_att_active_rail'),
      theme: theme,
      semanticsLabel: name,
      padding: BistreSpacing.steb(12, phone ? 8 : 7, 10, phone ? 8 : 7),
      minHeight: phone ? 48.0 : 34.0,
      onTap: onOpen,
      childBuilder: (active) {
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
        return bistreRow(
          [
            icon.glyph(14, theme.accentBrass),
            if (stackMeta)
              bistreColumn([nameWidget, meta], spacing: 2, start: true).exp
            else ...[
              nameWidget.exp,
              meta,
            ],
            BistreUiIcon.eye.glyph(12, inspectInk),
          ],
          spacing: 8,
          max: true,
        );
      },
    );
  }
}

/// Multi-attachment ledger for sent messages. Composes 1, 2, 3, and 4+
/// image plates on recessed hairline frames, separates audio players, and
/// scales document rows vertically without horizontal chip overflow.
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

  Widget _photoPlate(EngineNodeAttachment a) => SentPictureThumb(
    path: attachmentPath!(a),
    name: a.name,
    reduceMotionOverride: reduceMotionOverride,
    expand: true,
    onOpen: () => onOpenAttachment(a),
  );

  Widget _photoPairRow(EngineNodeAttachment a, EngineNodeAttachment b) =>
      bistreRow([
        AspectRatio(aspectRatio: 4 / 3, child: _photoPlate(a)).exp,
        AspectRatio(aspectRatio: 4 / 3, child: _photoPlate(b)).exp,
      ], spacing: BistreSpacing.s8);

  Widget _buildPhotoGallery(
    BuildContext context,
    List<EngineNodeAttachment> photos, {
    bool hasDocumentLedger = false,
  }) {
    const gap = BistreSpacing.s8;
    final maxW = photos.length == 1
        ? (hasDocumentLedger ? 256.0 : 360.0)
        : 420.0;
    final (keyName, child) = switch (photos.length) {
      1 => (
        'sent_photo_gallery_1',
        AspectRatio(aspectRatio: 16 / 10, child: _photoPlate(photos[0])),
      ),
      2 => ('sent_photo_gallery_2', _photoPairRow(photos[0], photos[1])),
      3 => (
        'sent_photo_gallery_3',
        SizedBox(
          height: MediaQuery.sizeOf(context).width < 420 ? 168.0 : 212.0,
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
                    _photoPlate(photos[1]).exp,
                    const SizedBox(height: gap),
                    _photoPlate(photos[2]).exp,
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      _ => (
        'sent_photo_gallery_grid',
        bistreColumn([
          _photoPairRow(photos[0], photos[1]),
          _photoPairRow(photos[2], photos[3]),
        ], spacing: gap),
      ),
    };
    return KeyedSubtree(
      key: Key(keyName),
      child: child.constrain(maxWidth: maxW),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = attachments.take(kMaxInlineMessageAttachments).toList();
    final overflow = attachments.length - visible.length;
    final photos = <EngineNodeAttachment>[];
    final audios = <EngineNodeAttachment>[];
    final files = <EngineNodeAttachment>[];
    for (final a in visible) {
      (_isPhoto(a) ? photos : (_isAudio(a) ? audios : files)).add(a);
    }
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final ledgerBg = theme.bgElevated;
    final totalFileCount = files.length + overflow;

    return bistreColumn(
      [
        if (photos.isNotEmpty)
          _buildPhotoGallery(
            context,
            photos,
            hasDocumentLedger: files.isNotEmpty || overflow > 0,
          ),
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
              borderRadius: BistreRadius.card,
              border: Border.all(color: hairline),
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.all(
                Radius.circular(BistreRadius.r10 - 1),
              ),
              child: bistreColumn([
                if (totalFileCount > 1) ...[
                  BistreSpacing.steb(12, 6, 10, 5).pad(
                    InkText(
                      l10n.t(L10nKey.chatContextCatAttachments, {
                        'count': totalFileCount,
                      }),
                      role: InkTextRole.sectionEyebrow,
                      color: theme.inkMuted,
                      isHeader: true,
                      singleLine: true,
                      tabularFigures: true,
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
                  _buildOverflowRow(theme, l10n, overflow, phone),
                ],
              ], max: true),
            ),
          ),
      ],
      spacing: BistreSpacing.s8,
      start: true,
    );
  }

  Widget _buildOverflowRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int overflow,
    bool phone,
  ) {
    final raw = l10n.t(L10nKey.viewerMoreAttachments, {'count': overflow});
    final label = l10n.textDirection == TextDirection.rtl
        ? raw.replaceFirst('+$overflow', l10n.isolateLtr('+$overflow'))
        : raw;
    return _buildAttachmentLedgerRow(
      interactiveKey: const Key('sent_attachments_overflow'),
      theme: theme,
      semanticsLabel: raw,
      padding: BistreSpacing.steb(12, 7, 10, 7),
      minHeight: phone ? 48.0 : 32.0,
      onTap: () => onOpenAttachment(attachments[kMaxInlineMessageAttachments]),
      childBuilder: (_) => bistreRow(
        [
          BistreUiIcon.paperclip.glyph(12, theme.accentBrass),
          InkText.caption(
            label,
            color: theme.inkSecondary,
            fontWeight: FontWeight.w500,
            singleLine: true,
            tabularFigures: true,
          ).exp,
        ],
        spacing: 8,
        max: true,
      ),
    );
  }
}
