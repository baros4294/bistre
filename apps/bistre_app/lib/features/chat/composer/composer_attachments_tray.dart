import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart' show FolioFadeSlide;
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;

/// Minimum staged attachment count before the inline fuzzy filter appears.
const int kComposerAttachmentSearchThreshold = 4;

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

/// Hairline-separated vertical attachment tray above the composer text field.
/// Scales to unlimited attachments with a collapsible summary header, built-in
/// fuzzy filter for large batches, virtualized [ListView.separated], flat
/// typographic file-type badges, aligned tabular file sizes, and `>= 48 dp`
/// touch targets on phone.
class ComposerAttachmentsTray extends StatefulWidget {
  const ComposerAttachmentsTray({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ComposerAttachmentsTray> createState() =>
      _ComposerAttachmentsTrayState();
}

class _ComposerAttachmentsTrayState extends State<ComposerAttachmentsTray> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'composer_att_search');
  bool _expanded = true;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<ComposerAttachment> _filterItems(
    List<ComposerAttachment> items,
    String query,
  ) {
    if (query.isEmpty || items.length < kComposerAttachmentSearchThreshold) {
      return items;
    }
    return FuzzySearchIndex<ComposerAttachment>(
      items,
      fieldsOf: (a) => <String>[
        a.name,
        a.mimeType,
        attachmentTypeBadgeFor(a.mimeType, a.name),
      ],
    ).search(query);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final items = ctrl.attachments;
    if (items.isEmpty) {
      if (_searchCtrl.text.isNotEmpty) _searchCtrl.clear();
      return const SizedBox.shrink();
    }
    final showSearch = items.length >= kComposerAttachmentSearchThreshold;
    if (!showSearch && _searchCtrl.text.isNotEmpty) {
      _searchCtrl.clear();
    }
    final query = showSearch ? _searchCtrl.text.trim() : '';
    final filtered = _filterItems(items, query);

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
    final visibleRows = filtered.length.clamp(1, 3);
    final listMaxH = math.min(visibleRows * rowH + 6.0, availH * 0.28);
    final totalBytes = items.fold<int>(0, (sum, a) => sum + a.sizeBytes);
    final totalSize = totalBytes > 0 ? l10n.fileSize(totalBytes) : '';
    final showHeader = items.length > 1;
    final trayBg = theme.bgSurface.withValues(
      alpha: theme.isDark ? 0.36 : 0.42,
    );

    final Widget listBody = filtered.isEmpty
        ? BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            padding: BistreSpacing.xy(14, 10),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        : ScrollEdgeFade(
            fadeColor: theme.bgElevated,
            child: ListView.separated(
              key: const Key('composer_att_list'),
              shrinkWrap: filtered.length <= 3,
              padding: EdgeInsetsDirectional.zero,
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const FolioDivider(),
              itemBuilder: (_, index) {
                final att = filtered[index];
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

    final Widget drawerContent = bistreColumn([
      if (showSearch) ...[
        _buildSearchBar(
          theme,
          l10n,
          ctrl: ctrl,
          filtered: filtered,
          total: items.length,
          query: query,
          compact: compact,
        ),
        const FolioDivider(),
      ],
      listBody,
    ]);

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
                reduceMotionOverride: ctrl.reduceMotionOverride,
              ),
              if (_expanded) const FolioDivider(),
            ],
            if (showHeader)
              DisclosureReveal(
                open: _expanded,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: drawerContent,
              )
            else
              drawerContent,
            const FolioDivider(),
          ]),
        ),
      ),
    );
  }

  Widget _buildSearchBar(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required FolioController ctrl,
    required List<ComposerAttachment> filtered,
    required int total,
    required String query,
    required bool compact,
  }) {
    final target = compact ? 48.0 : minTapTarget;
    final matched = filtered.length;
    return BistreSpacing.steb(12, 6, 8, 6).pad(
      bistreRow(
        [
          QuillInput(
            key: const Key('composer_att_search'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: l10n.t(L10nKey.viewerIndexSearch),
            semanticsLabel: l10n.t(L10nKey.viewerIndexSearch),
            maxLines: 1,
            compact: true,
            submitOnEnter: false,
            leading: BistreUiIcon.search.glyph(12, theme.inkMuted),
            trailing: query.isNotEmpty
                ? Padding(
                    padding: BistreSpacing.only(e: 4),
                    child: Directionality(
                      textDirection: TextDirection.ltr,
                      child: InkText.caption(
                        '$matched / $total',
                        key: const Key('composer_att_match_count'),
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                    ),
                  )
                : null,
            onChanged: (_) => setState(() {}),
            onSubmitted: () {
              if (filtered.isNotEmpty) {
                ctrl.threadTransferController.openAttachmentPreview(
                  filtered.first,
                  siblings: ctrl.attachments,
                );
              }
            },
          ).exp,
          if (query.isNotEmpty)
            TapTargetExpander(
              minSize: target,
              child: bistreCloseButton(
                l10n.t(L10nKey.settingsClearSearch),
                () => setState(_searchCtrl.clear),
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

  Widget _buildTrayHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int count,
    required String totalSize,
    required bool compact,
    required bool reduceMotionOverride,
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
                VSyncDisclosureChevron(
                  open: _expanded,
                  vertical: true,
                  size: 12,
                  color: theme.inkMuted,
                  reduceMotionOverride: reduceMotionOverride,
                ),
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
/// Pairs a 1 px hairline-framed micro-thumbnail (for local images) or file-type glyph,
/// middle-ellipsized filename, flat typographic file-type badge, aligned tabular file
/// size metadata, directional hover/focus rubric bar, and a quiet remove control.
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
  final thumbBorder = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final leading = showThumb
      ? DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: const BorderRadius.all(Radius.circular(4)),
            border: Border.all(color: thumbBorder),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.all(1),
            child: ClipRRect(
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
  final rubricColor = theme.reducedEffects
      ? theme.borderControl
      : theme.accentBrass;
  final metaRow = Directionality(
    textDirection: TextDirection.ltr,
    child: bistreWrap(
      [
        InkText.caption(
          badge,
          key: ValueKey<String>('composer_att_badge_${att.id}'),
          color: theme.inkMuted,
          fontWeight: FontWeight.w600,
          singleLine: true,
          tabularFigures: true,
        ),
        if (sizeText.isNotEmpty)
          InkText.caption(
            sizeText,
            color: theme.inkMuted,
            singleLine: true,
            tabularFigures: true,
          ),
      ],
      spacing: 6,
      runSpacing: 2,
    ),
  );
  return bistreRow(
    [
      _AttachmentRowButton(
        theme: theme,
        att: att,
        leading: leading,
        badge: badge,
        sizeText: sizeText,
        metaRow: metaRow,
        rubricColor: rubricColor,
        compact: compact,
        target: target,
        onPreview: () => ctrl.threadTransferController.openAttachmentPreview(
          att,
          siblings: ctrl.attachments,
        ),
      ).exp,
      Padding(
        padding: BistreSpacing.only(e: compact ? 4 : 8),
        child: TapTargetExpander(
          minSize: target,
          child: bistreCloseButton(
            l10n.t(L10nKey.shellRemove),
            () => ctrl.attachmentController.removeAttachment(att.id),
            size: 11,
            dimension: compact ? 48.0 : 24.0,
          ),
        ),
      ),
    ],
    spacing: 2,
    max: true,
  );
}

class _AttachmentRowButton extends StatefulWidget {
  const _AttachmentRowButton({
    required this.theme,
    required this.att,
    required this.leading,
    required this.badge,
    required this.sizeText,
    required this.metaRow,
    required this.rubricColor,
    required this.compact,
    required this.target,
    required this.onPreview,
  });

  final BistreThemeData theme;
  final ComposerAttachment att;
  final Widget leading, metaRow;
  final String badge, sizeText;
  final Color rubricColor;
  final bool compact;
  final double target;
  final VoidCallback onPreview;

  @override
  State<_AttachmentRowButton> createState() => _AttachmentRowButtonState();
}

class _AttachmentRowButtonState extends State<_AttachmentRowButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final att = widget.att;
    final stackMeta = widget.compact && textScaleOf(context) >= 1.4;
    final nameText = OwnDirection(
      text: att.name,
      child: InkText.caption(
        middleEllipsis(att.name, max: 36),
        color: theme.inkPrimary,
        fontWeight: FontWeight.w500,
        singleLine: true,
      ),
    );
    final inlineMeta = Directionality(
      textDirection: TextDirection.ltr,
      child: bistreWrap([
        InkText.caption(
          widget.badge,
          key: ValueKey<String>('composer_att_badge_${att.id}'),
          color: _hovered ? theme.accentBrass : theme.inkMuted,
          fontWeight: FontWeight.w600,
          singleLine: true,
          tabularFigures: true,
        ),
        if (widget.sizeText.isNotEmpty) ...[
          InkText.caption('\u00b7', color: theme.inkMuted, singleLine: true),
          InkText.caption(
            widget.sizeText,
            color: theme.inkMuted,
            singleLine: true,
            tabularFigures: true,
          ),
        ],
      ], spacing: 6),
    );
    return MouseRegion(
      opaque: false,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: TapTargetExpander(
        minSize: widget.target,
        child: PressableArea(
          label: att.name,
          onPressed: widget.onPreview,
          child: Stack(
            children: [
              ColoredBox(
                color: _hovered ? theme.hoverTint : const Color(0x00000000),
                child:
                    BistreSpacing.steb(
                      14,
                      widget.compact ? 4 : 5,
                      6,
                      widget.compact ? 4 : 5,
                    ).pad(
                      bistreRow(
                        [
                          widget.leading,
                          if (stackMeta)
                            bistreColumn([
                              nameText,
                              widget.metaRow,
                            ], spacing: 2).exp
                          else ...[
                            nameText.exp,
                            inlineMeta,
                          ],
                        ],
                        spacing: 8,
                        max: true,
                      ),
                    ),
              ).constrain(minHeight: widget.compact ? 48.0 : 28.0),
              if (_hovered)
                PositionedDirectional(
                  start: 0,
                  top: 4,
                  bottom: 4,
                  width: 2,
                  child: ColoredBox(color: widget.rubricColor),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
