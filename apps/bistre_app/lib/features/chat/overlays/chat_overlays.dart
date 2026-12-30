import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/usage_details_pill.dart';
import '../timeline/grounding_source_row.dart';

export 'attachment_lightbox_viewer.dart'
    show
        AttachmentViewerModal,
        LightboxZoomController,
        kMaxPreviewDecodePx,
        kMaxViewerTextBytes;
export 'pinned_replies_ledger.dart' show PinnedRepliesModal;

/// Modal displaying extracted web source citations and collapsible raw turn metadata JSON.
class TurnDetailsModal extends StatefulWidget {
  const TurnDetailsModal({
    super.key,
    required this.node,
    required this.controller,
    required this.onClose,
    this.visible = true,
    this.onExitComplete,
  });

  final EngineNode node;
  final FolioController controller;
  final VoidCallback onClose;
  final bool visible;
  final VoidCallback? onExitComplete;

  @override
  State<TurnDetailsModal> createState() => _TurnDetailsModalState();
}

class _TurnDetailsModalState extends State<TurnDetailsModal> {
  late BistreLocalizationController _l;

  /// The raw provider metadata & exchange blocks are diagnostics: folded until asked for.
  bool _showRaw = false, _requestOpen = false, _responseOpen = false;
  late String _prettyMetaCache = _formatPrettyMeta(
    widget.node.providerMetaJson,
  );

  /// What was sent and what came back, while core keeps them (replies since it started).
  late final Future<EngineRawExchange?>? _exchange =
      widget.node.role == 'assistant'
      ? widget.controller.messageMutationController.rawExchangeFor(widget.node)
      : null;

  static String _formatPrettyMeta(String? rawJson) {
    final raw = rawJson?.trim() ?? '';
    if (raw.isEmpty) return '{}';
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } on FormatException {
      return raw;
    }
  }

  @override
  void didUpdateWidget(covariant TurnDetailsModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.node.providerMetaJson != widget.node.providerMetaJson) {
      _prettyMetaCache = _formatPrettyMeta(widget.node.providerMetaJson);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final c = widget.controller;
    // The sources core parsed from the provider's response, not URLs scraped from text.
    final sources = c.threadBranchController.groundingFor(widget.node.id),
        pretty = _prettyMetaCache,
        media = MediaQuery.sizeOf(context);
    final createdStamp = widget.node.createdAtMs > 0
        ? _l.formatIsoDateTime(
            DateTime.fromMillisecondsSinceEpoch(widget.node.createdAtMs),
          )
        : '';
    return BistreModalDialog(
      icon: BistreUiIcon.info,
      title: _l.t(L10nKey.chatTurnDetails),
      singleLineTitle: false,
      headerTrailing: EngravedButton(
        label: _l.t(L10nKey.chatActionCopy),
        compact: true,
        onPressed: () => unawaited(c.copyText(pretty)),
      ),
      closeLabel: _l.t(L10nKey.shellClose),
      onClose: widget.onClose,
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      showDivider: true,
      reduceMotionOverride: c.reduceMotionOverride,
      maxWidth: (media.width * 0.92).clamp(280.0, 620.0),
      maxHeight: media.height * 0.78,
      closeIconSize: 15,
      child: ScrollEdgeFade.singleChild(
        fadeColor: theme.bgElevated,
        child: bistreColumn([
          // The plain summary first: model, timestamp, tokens, time, cost.
          if (widget.node.usageMeta case final usage?) ...[
            bistreColumn([
              bistreWrap(
                [
                  InkText(
                    usage.providerName.isEmpty
                        ? _l.isolate(usage.modelId)
                        : _l.t(L10nKey.shellModelOnProvider, {
                            'model': _l.isolate(usage.modelId),
                            'provider': _l.isolate(usage.providerName),
                          }),
                    role: InkTextRole.labelStrong,
                    isHeader: true,
                  ),
                  if (createdStamp.isNotEmpty)
                    InkText.caption(
                      createdStamp,
                      color: theme.inkMuted,
                      tabularFigures: true,
                    ),
                ],
                spacing: BistreSpacing.s8,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
              buildUsageBreakdownRows(context, usage),
            ], spacing: BistreSpacing.s8),
            const FolioDivider(),
          ] else if (createdStamp.isNotEmpty) ...[
            InkText.caption(
              createdStamp,
              color: theme.inkMuted,
              tabularFigures: true,
            ),
            const FolioDivider(),
          ],
          if (sources.isNotEmpty) ...[
            InkText.label(
              _l.t(L10nKey.chatTurnSources, {'count': sources.length}),
              color: theme.accentBrass,
              isHeader: true,
            ),
            for (final source in sources)
              buildGroundingSourceRow(
                theme,
                _l,
                source: source,
                onOpenLink: () => c.openLink(source.url),
                onCopyLink: () => unawaited(c.copyText(source.url)),
              ),
          ],
          _foldableCodeBlock(
            L10nKey.chatTurnRawMetadata,
            pretty,
            _showRaw,
            () => setState(() => _showRaw = !_showRaw),
          ),
          if (_exchange case final exchange?)
            FutureBuilder<EngineRawExchange?>(
              future: exchange,
              builder: (context, snap) => _buildRawExchange(
                snap.connectionState != ConnectionState.done,
                snap.data,
              ),
            ),
        ], spacing: BistreSpacing.s8),
      ),
    );
  }

  Widget _buildRawExchange(bool loading, EngineRawExchange? exchange) {
    if (loading) return const SizedBox.shrink();
    void copy(String text) => unawaited(widget.controller.copyText(text));
    return BistreSpacing.only(t: 12).pad(
      exchange == null
          ? InkText.caption(_l.t(L10nKey.chatTurnRawGone))
          : bistreColumn([
              _foldableCodeBlock(
                L10nKey.chatTurnRawRequest,
                '${exchange.url}\n\n${exchange.requestBody}',
                _requestOpen,
                () => setState(() => _requestOpen = !_requestOpen),
                onCopy: copy,
              ),
              _foldableCodeBlock(
                L10nKey.chatTurnRawResponse,
                exchange.response,
                _responseOpen,
                () => setState(() => _responseOpen = !_responseOpen),
                onCopy: copy,
              ),
              if (exchange.truncated)
                InkText.caption(_l.t(L10nKey.chatTurnRawTruncated)),
            ], spacing: 8),
    );
  }

  Widget _foldableCodeBlock(
    L10nKey title,
    String text,
    bool open,
    VoidCallback onToggle, {
    ValueChanged<String>? onCopy,
  }) => bistreColumn([
    BistrePanelHeader(
      title: _l.t(title),
      badge: onCopy == null
          ? null
          : BistreIconButton(
              icon: BistreUiIcon.copy,
              size: 13,
              semanticsLabel: _l.t(L10nKey.chatActionCopy),
              onPressed: () => onCopy(text),
            ),
      trailing: BistreIconButton(
        iconBuilder: (color) => VSyncDisclosureChevron(
          open: open,
          vertical: true,
          size: 14,
          color: color,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        ),
        dimension: 28,
        expanded: open,
        semanticsLabel: _l.t(title),
        onPressed: onToggle,
      ),
    ),
    DisclosureReveal(
      open: open,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      child: BistreSpacing.only(t: BistreSpacing.s8).pad(
        Builder(
          builder: (context) {
            final theme = BistreTheme.of(context);
            return DecoratedBox(
              decoration: BoxDecoration(
                color: theme.codeCardSurface,
                borderRadius: BistreRadius.circular(BistreRadius.r10),
                border: Border.all(
                  color: theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline,
                ),
              ),
              child: const EdgeInsetsDirectional.all(BistreSpacing.s12)
                  .pad(InkText(text, role: InkTextRole.codeBlock)),
            );
          },
        ),
      ),
    ),
  ]);
}
