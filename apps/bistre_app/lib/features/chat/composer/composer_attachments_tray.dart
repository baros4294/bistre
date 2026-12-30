import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart' show FolioFadeSlide;
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_attachment_row.dart';

export 'composer_attachment_row.dart'
    show
        attachmentTypeBadgeFor,
        buildComposerAttachmentRow,
        computeAttachmentTrayMetrics;

/// Minimum staged attachment count before the inline fuzzy filter appears.
const int kComposerAttachmentSearchThreshold = 4;

/// Hairline-separated vertical attachment tray above the composer text field.
class ComposerAttachmentsTray extends StatefulWidget {
  const ComposerAttachmentsTray({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ComposerAttachmentsTray> createState() =>
      _ComposerAttachmentsTrayState();
}

class _ComposerAttachmentsTrayState extends State<ComposerAttachmentsTray> {
  TextEditingController? _searchCtrl;
  FocusNode? _searchFocus;
  bool _expanded = true;
  String _cachedIndexSig = '';
  FuzzySearchIndex<ComposerAttachment>? _cachedIndex;

  void _ensureSearchControllers() {
    _searchCtrl ??= TextEditingController();
    _searchFocus ??= FocusNode(debugLabel: 'composer_att_search');
  }

  void _clearSearchCache() {
    _cachedIndex = null;
    _cachedIndexSig = '';
    if (_searchCtrl?.text.isNotEmpty ?? false) _searchCtrl!.clear();
  }

  @override
  void dispose() {
    _searchCtrl?.dispose();
    _searchFocus?.dispose();
    _cachedIndex = null;
    super.dispose();
  }

  List<ComposerAttachment> _filterItems(
    List<ComposerAttachment> items,
    String query,
  ) {
    if (query.isEmpty || items.length < kComposerAttachmentSearchThreshold) {
      return items;
    }
    final sig = items.map((a) => '${a.id}:${a.name}').join('\u0000');
    if (_cachedIndex == null || _cachedIndexSig != sig) {
      _cachedIndexSig = sig;
      _cachedIndex = FuzzySearchIndex<ComposerAttachment>(
        items,
        fieldsOf: (a) => <String>[
          a.name,
          a.mimeType,
          attachmentTypeBadgeFor(a.mimeType, a.name),
        ],
      );
    }
    return _cachedIndex!.search(query);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final items = ctrl.attachments;
    if (items.isEmpty) {
      _clearSearchCache();
      return const SizedBox.shrink();
    }
    final showSearch = items.length >= kComposerAttachmentSearchThreshold;
    if (!showSearch) {
      _clearSearchCache();
    } else {
      _ensureSearchControllers();
    }
    final query = showSearch ? (_searchCtrl?.text.trim() ?? '') : '';
    final filtered = _filterItems(items, query);

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final metrics = computeAttachmentTrayMetrics(
      viewportSize: MediaQuery.sizeOf(context),
      bottomViewInset: MediaQuery.viewInsetsOf(context).bottom,
      verticalPadding: MediaQuery.paddingOf(context).vertical,
      textScale: textScaleOf(context),
      filteredCount: filtered.length,
    );
    final compact = metrics.compact;
    final totalBytes = items.fold<int>(0, (sum, a) => sum + a.sizeBytes);
    final totalSize = totalBytes > 0 ? l10n.fileSize(totalBytes) : '';
    final showHeader = items.length > 1;
    final trayBg = theme.bgSurface.withValues(
      alpha: theme.isDark ? 0.36 : 0.42,
    );

    Widget buildDrawerContent() {
      final Widget listBody = filtered.isEmpty
          ? FolioEmptyState.compact(
              icon: BistreUiIcon.search,
              title: l10n.t(L10nKey.commonNoMatches),
              padding: BistreSpacing.xy(14, 10),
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
            ).constrain(maxHeight: metrics.listMaxHeight);
      return bistreColumn([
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
    }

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
                childBuilder: (_) => buildDrawerContent(),
              )
            else
              buildDrawerContent(),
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
  }) => BistreSpacing.steb(12, 6, 8, 6).pad(
    bistreRow(
      [
        QuillInput(
          key: const Key('composer_att_search'),
          controller: _searchCtrl!,
          focusNode: _searchFocus!,
          placeholder: l10n.t(L10nKey.viewerIndexSearch),
          semanticsLabel: l10n.t(L10nKey.viewerIndexSearch),
          maxLines: 1,
          compact: true,
          submitOnEnter: false,
          leading: BistreUiIcon.search.glyph(12, theme.inkMuted),
          trailing: query.isEmpty
              ? null
              : BistreSpacing.only(e: 4).pad(
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: InkText.caption(
                      '${filtered.length} / $total',
                      key: const Key('composer_att_match_count'),
                      color: theme.inkMuted,
                      tabularFigures: true,
                      singleLine: true,
                    ),
                  ),
                ),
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
            minSize: compact ? 48.0 : minTapTarget,
            child: bistreCloseButton(
              l10n.t(L10nKey.settingsClearSearch),
              () => setState(() => _searchCtrl?.clear()),
              size: 11,
              dimension: compact ? 48.0 : 24.0,
            ),
          ),
      ],
      spacing: 4,
      max: true,
    ),
  );

  Widget _buildTrayHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int count,
    required String totalSize,
    required bool compact,
    required bool reduceMotionOverride,
  }) => TapTargetExpander(
    minSize: compact ? 48.0 : minTapTarget,
    child: BistreInteractive(
      key: const Key('composer_att_drawer_toggle'),
      onTap: () => setState(() => _expanded = !_expanded),
      expanded: _expanded,
      semanticsLabel:
          '${l10n.t(L10nKey.composerAttachFile)}: $count${totalSize.isEmpty ? '' : ' ($totalSize)'}',
      builder: (_, hovered, _) => ColoredBox(
        color: hovered ? theme.hoverTint : const Color(0x00000000),
        child: BistreSpacing.steb(14, 6, 10, 6).pad(
          bistreRow(
            [
              bistreRow([
                BistreUiIcon.paperclip.glyph(12, theme.accentBrass),
                InkText(
                  l10n.t(L10nKey.settingsStorageFootprintAttachments),
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkMuted,
                  isHeader: true,
                  singleLine: true,
                ).flexible,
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
                      SizedBox(
                        width: 1,
                        height: 10,
                        child: ColoredBox(
                          color: theme.reducedEffects
                              ? theme.borderControl
                              : theme.borderHairline,
                        ),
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
                ),
              ], spacing: 8).exp,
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
