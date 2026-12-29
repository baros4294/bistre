import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;

/// Pure-core layout metrics for [ComposerAttachmentsTray].
({bool compact, double listMaxHeight}) computeAttachmentTrayMetrics({
  required Size viewportSize,
  required double bottomViewInset,
  required double verticalPadding,
  required double textScale,
  required int filteredCount,
}) {
  final compact = viewportSize.width < 720;
  final scale = math.max(1.0, textScale);
  final availH = math.max(
    120.0,
    viewportSize.height - bottomViewInset - verticalPadding,
  );
  final rowH = (compact ? 48.0 : 34.0) * scale;
  final visibleRows = filteredCount.clamp(1, 3);
  return (
    compact: compact,
    listMaxHeight: math.min(visibleRows * rowH + 6.0, availH * 0.28),
  );
}

/// Resolves a concise uppercase typographic file-type badge (e.g. `PNG`, `PDF`, `RS`)
/// without decorative pills or nested borders.
String attachmentTypeBadgeFor(String mimeType, String name) {
  final trimmed = name.trim();
  final dot = trimmed.lastIndexOf('.');
  if (dot > 0 && dot < trimmed.length - 1) {
    final ext = trimmed.substring(dot + 1).toUpperCase();
    if (ext.length <= 5 && RegExp(r'^[A-Z0-9]+$').hasMatch(ext)) {
      return ext;
    }
  }
  final mime = mimeType.trim().toLowerCase();
  if (mime.startsWith('image/')) return 'IMG';
  if (mime.startsWith('audio/')) return 'AUDIO';
  if (mime.startsWith('video/')) return 'VIDEO';
  if (mime == 'application/pdf') return 'PDF';
  if (mime.startsWith('text/')) return 'TXT';
  return 'FILE';
}

/// Hairline-separated attachment row shown inside [ComposerAttachmentsTray].
Widget buildComposerAttachmentRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  ComposerAttachment att, {
  bool compact = false,
}) {
  final icon = attachmentIconFor(att.mimeType, att.name);
  final badge = attachmentTypeBadgeFor(att.mimeType, att.name);
  final sizeText = att.sizeBytes > 0 ? l10n.fileSize(att.sizeBytes) : '';
  final showThumb =
      att.isImage && att.path.isNotEmpty && att.mimeType != 'image/svg+xml';
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final leading = showThumb
      ? DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: const BorderRadius.all(Radius.circular(4)),
            border: Border.all(color: hairline),
          ),
          child: const EdgeInsetsDirectional.all(1).pad(
            ClipRRect(
              borderRadius: const BorderRadius.all(Radius.circular(3)),
              child: SizedBox.square(
                dimension: 20,
                child: Image(
                  image: ResizeImage(
                    FileImage(File(att.path)),
                    width: 60,
                    height: 60,
                    policy: ResizeImagePolicy.fit,
                  ),
                  fit: BoxFit.cover,
                  excludeFromSemantics: true,
                  frameBuilder: (_, child, frame, wasSync) =>
                      wasSync || frame != null
                      ? child
                      : icon.glyph(14, theme.accentBrass),
                  errorBuilder: (_, _, _) => icon.glyph(14, theme.accentBrass),
                ),
              ),
            ),
          ),
        )
      : icon.glyph(14, theme.accentBrass);

  final target = compact ? 48.0 : minTapTarget;
  void openPreview() => ctrl.threadTransferController.openAttachmentPreview(
    att,
    siblings: ctrl.attachments,
  );
  return BistreActionRow(
    builder: (context, hovered, hasFocusWithin) {
      final active = hovered || hasFocusWithin;
      final stackMeta = compact && textScaleOf(context) >= 1.4;
      final nameText = Directionality(
        textDirection: TextDirection.ltr,
        child: InkText(
          middleEllipsis(att.name, max: 36),
          role: InkTextRole.codeBlock,
          color: theme.inkPrimary,
          singleLine: true,
        ),
      );
      final metaRow = Directionality(
        textDirection: TextDirection.ltr,
        child: bistreWrap([
          InkText.caption(
            badge,
            key: ValueKey<String>('composer_att_badge_${att.id}'),
            color: active ? theme.accentBrass : theme.inkMuted,
            fontWeight: FontWeight.w600,
            singleLine: true,
            tabularFigures: true,
          ),
          if (sizeText.isNotEmpty) ...[
            InkText.caption('\u00b7', color: theme.inkMuted, singleLine: true),
            InkText.caption(
              sizeText,
              color: theme.inkMuted,
              singleLine: true,
              tabularFigures: true,
            ),
          ],
        ], spacing: 6),
      );
      final actionInk = BistreAccentOption.readableInk(
        (compact || active)
            ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
            : theme.inkMuted,
        [theme.bgElevated],
        theme.inkPrimary,
      );
      return BistreSpacing.xy(4, 1).pad(
        DecoratedBox(
          key: ValueKey<String>('composer_att_row_${att.id}'),
          decoration: BoxDecoration(
            color: active ? theme.hoverTint : null,
            borderRadius: BistreRadius.control,
            border: Border.all(
              color: active ? hairline : const Color(0x00000000),
            ),
          ),
          child: bistreRow(
            [
              TapTargetExpander(
                minSize: target,
                child: PressableArea(
                  label: att.name,
                  onPressed: openPreview,
                  child:
                      BistreSpacing.steb(
                        10,
                        compact ? 4 : 5,
                        6,
                        compact ? 4 : 5,
                      ).pad(
                        bistreRow(
                          [
                            leading,
                            if (stackMeta)
                              bistreColumn([nameText, metaRow], spacing: 2).exp
                            else ...[
                              nameText.exp,
                              metaRow,
                            ],
                          ],
                          spacing: 8,
                          max: true,
                        ),
                      ),
                ),
              ).constrain(minHeight: compact ? 48.0 : 30.0).exp,
              BistreSpacing.only(e: compact ? 4 : 8).pad(
                bistreRow([
                  if (!compact)
                    BistreIconButton(
                      key: ValueKey<String>('composer_att_inspect_${att.id}'),
                      icon: BistreUiIcon.eye,
                      size: 12,
                      dimension: 24,
                      color: actionInk,
                      deferChrome: true,
                      semanticsLabel: l10n.t(L10nKey.subagentActionInspect),
                      onPressed: openPreview,
                    ),
                  TapTargetExpander(
                    minSize: target,
                    child: bistreCloseButton(
                      l10n.t(L10nKey.shellRemove),
                      () => ctrl.attachmentController.removeAttachment(att.id),
                      size: 11,
                      dimension: compact ? 48.0 : 24.0,
                    ),
                  ),
                ], spacing: 2),
              ),
            ],
            spacing: 2,
            max: true,
          ),
        ),
      );
    },
  );
}
