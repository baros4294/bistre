import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart' show FolioFadeSlide;
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;

/// Hairline-separated vertical attachment tray above the composer text field.
/// Scales to unlimited attachments with a collapsible summary header, virtualized
/// [ListView.separated], tabular file sizes, and `>= 48 dp` touch targets on phone.
class ComposerAttachmentsTray extends StatefulWidget {
  const ComposerAttachmentsTray({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ComposerAttachmentsTray> createState() =>
      _ComposerAttachmentsTrayState();
}

class _ComposerAttachmentsTrayState extends State<ComposerAttachmentsTray> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final items = ctrl.attachments;
    if (items.isEmpty) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final mediaSize = MediaQuery.sizeOf(context);
    final compact = mediaSize.width < 720;
    final scale = math.max(1.0, textScaleOf(context));
    final availH = math.max(
      120.0,
      mediaSize.height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final rowH = (compact ? 48.0 : 34.0) * scale;
    final visibleRows = items.length.clamp(1, 3);
    final listMaxH = math.min(visibleRows * rowH + 6.0, availH * 0.28);
    final totalBytes = items.fold<int>(0, (sum, a) => sum + a.sizeBytes);
    final totalSize = totalBytes > 0 ? l10n.fileSize(totalBytes) : '';
    final showHeader = items.length > 1;
    final trayBg = theme.bgSurface.withValues(
      alpha: theme.isDark ? 0.36 : 0.42,
    );

    final listBody = ScrollEdgeFade(
      fadeColor: theme.bgElevated,
      child: ListView.separated(
        key: const Key('composer_att_list'),
        shrinkWrap: items.length <= 3,
        padding: EdgeInsetsDirectional.zero,
        itemCount: items.length,
        separatorBuilder: (_, _) => const FolioDivider(),
        itemBuilder: (_, index) {
          final att = items[index];
          return FolioFadeSlide(
            key: ValueKey<String>('composer_att_${att.id}'),
            beginOffset: const Offset(0, 0.06),
            fade: true,
            duration: BistreMotion.micro,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: buildComposerAttachmentRow(
              theme,
              l10n,
              ctrl,
              att,
              compact: compact,
            ),
          );
        },
      ),
    ).constrain(maxHeight: listMaxH);

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 2, 0),
      child: ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
        child: ColoredBox(
          color: trayBg,
          child: bistreColumn([
            if (showHeader) ...[
              _buildTrayHeader(
                theme,
                l10n,
                count: items.length,
                totalSize: totalSize,
                compact: compact,
              ),
              if (_expanded) const FolioDivider(),
            ],
            if (showHeader)
              DisclosureReveal(open: _expanded, child: listBody)
            else
              listBody,
            const FolioDivider(),
          ]),
        ),
      ),
    );
  }

  Widget _buildTrayHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int count,
    required String totalSize,
    required bool compact,
  }) {
    final label = totalSize.isEmpty
        ? '${l10n.t(L10nKey.composerAttachFile)}: $count'
        : '${l10n.t(L10nKey.composerAttachFile)}: $count ($totalSize)';
    final target = compact ? 48.0 : minTapTarget;
    return TapTargetExpander(
      minSize: target,
      child: BistreInteractive(
        key: const Key('composer_att_drawer_toggle'),
        onTap: () => setState(() => _expanded = !_expanded),
        expanded: _expanded,
        semanticsLabel: label,
        builder: (_, hovered, _) => ColoredBox(
          color: hovered ? theme.hoverTint : const Color(0x00000000),
          child: BistreSpacing.steb(14, 6, 10, 6).pad(
            bistreRow(
              [
                BistreUiIcon.paperclip.glyph(12, theme.accentBrass),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: bistreRow([
                    InkText.caption(
                      '$count',
                      key: const Key('composer_att_count'),
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                    if (totalSize.isNotEmpty) ...[
                      InkText.caption(
                        '\u00b7',
                        color: theme.inkMuted,
                        singleLine: true,
                      ),
                      InkText.caption(
                        totalSize,
                        key: const Key('composer_att_total_size'),
                        color: theme.inkMuted,
                        singleLine: true,
                        tabularFigures: true,
                      ),
                    ],
                  ], spacing: 5),
                ).exp,
                (_expanded ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                    .glyph(12, theme.inkMuted),
              ],
              spacing: 8,
              max: true,
            ),
          ),
        ).constrain(minHeight: compact ? 48.0 : 32.0),
      ),
    );
  }
}

/// Editorial hairline-separated attachment row shown inside [ComposerAttachmentsTray].
/// Pairs a micro-thumbnail (for local images) or file-type glyph, middle-ellipsized
/// filename, tabular file size metadata, and a quiet remove control.
Widget buildComposerAttachmentRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  ComposerAttachment att, {
  bool compact = false,
}) {
  final icon = attachmentIconFor(att.mimeType, att.name);
  final sizeText = att.sizeBytes > 0 ? l10n.fileSize(att.sizeBytes) : '';
  final showThumb =
      att.isImage && att.path.isNotEmpty && att.mimeType != 'image/svg+xml';
  final leading = showThumb
      ? ClipRRect(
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
        )
      : icon.glyph(14, theme.accentBrass);

  final target = compact ? 48.0 : minTapTarget;
  return BistreSpacing.steb(
    14,
    compact ? 0 : 4,
    compact ? 4 : 8,
    compact ? 0 : 4,
  ).pad(
    bistreRow(
      [
        TapTargetExpander(
          minSize: target,
          child: PressableArea(
            label: att.name,
            onPressed: () => ctrl.threadTransferController
                .openAttachmentPreview(att, siblings: ctrl.attachments),
            child: BistreSpacing.steb(0, 3, 6, 3).pad(
              bistreRow(
                [
                  leading,
                  OwnDirection(
                    text: att.name,
                    child: InkText.caption(
                      middleEllipsis(att.name, max: 36),
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w500,
                      singleLine: true,
                    ),
                  ).exp,
                  if (sizeText.isNotEmpty)
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: InkText.caption(
                        sizeText,
                        color: theme.inkMuted,
                        singleLine: true,
                        tabularFigures: true,
                      ),
                    ),
                ],
                spacing: 8,
                max: true,
              ),
            ),
          ).constrain(minHeight: compact ? 48.0 : 24.0),
        ).exp,
        TapTargetExpander(
          minSize: target,
          child: bistreCloseButton(
            l10n.t(L10nKey.shellRemove),
            () => ctrl.attachmentController.removeAttachment(att.id),
            size: 11,
            dimension: compact ? 48.0 : 24.0,
          ),
        ),
      ],
      spacing: 4,
      max: true,
    ),
  );
}
