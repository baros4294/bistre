import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../studio/runs_dock_panel.dart';
import '../feed/content_direction.dart';
import '../feed/usage_details_pill.dart';

export 'attachment_lightbox_viewer.dart'
    show
        AttachmentViewerModal,
        LightboxZoomController,
        kMaxPreviewDecodePx,
        kMaxViewerTextBytes;

/// Modal listing all pinned messages in the active conversation.
class PinnedRepliesModal extends StatelessWidget {
  const PinnedRepliesModal({
    super.key,
    required this.controller,
    required this.onClose,
  });

  final FolioController controller;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final pinned = controller.pinnedNodes, media = MediaQuery.sizeOf(context);
    return BistreModalDialog(
      icon: BistreUiIcon.pin,
      title: l10n.t(L10nKey.chatPinnedTitle, {'count': pinned.length}),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: onClose,
      showDivider: true,
      maxWidth: (media.width * 0.92).clamp(280.0, 560.0),
      maxHeight: media.height * 0.76,
      reduceMotionOverride: controller.reduceMotionOverride,
      child: pinned.isEmpty
          ? FolioEmptyState(
              key: const Key('pinned_replies_empty_state'),
              icon: BistreUiIcon.pin,
              title: l10n.t(L10nKey.chatPinnedEmpty),
              cue: l10n.t(L10nKey.chatPinnedEmptyHint),
              padding: BistreSpacing.xy(BistreSpacing.s16, 20),
            )
          : ScrollEdgeFade(
              fadeColor: t.bgElevated,
              child: ListView.separated(
                shrinkWrap: pinned.length <= 6,
                itemCount: pinned.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(height: BistreSpacing.s8),
                itemBuilder: (_, i) => _pinnedCard(t, l10n, pinned[i]),
              ),
            ),
    );
  }

  Widget _pinnedCard(
    BistreThemeData t,
    BistreLocalizationController l10n,
    EngineNode node,
  ) => FolioSurface(
    child: bistreColumn([
      bistreWrap(
        [
          InkText.label(
            l10n.t(
              node.role == 'user'
                  ? L10nKey.shellRoleUser
                  : L10nKey.shellRoleAssistant,
            ),
            color: t.accentBrass,
          ),
          bistreWrap([
            for (final (k, fn) in [
              (
                L10nKey.chatPinnedShow,
                () {
                  onClose();
                  unawaited(controller.revealNode(node.threadId, node.id));
                },
              ),
              (
                L10nKey.chatActionCopy,
                () => unawaited(controller.copyText(node.content)),
              ),
              (
                L10nKey.chatUnpinReply,
                () => unawaited(
                  controller.threadBranchController.togglePinNode(node.id),
                ),
              ),
            ])
              EngravedButton(label: l10n.t(k), compact: true, onPressed: fn),
          ], spacing: BistreSpacing.s4),
        ],
        spacing: BistreSpacing.s4,
        alignment: WrapAlignment.spaceBetween,
        center: true,
      ),
      OwnDirection(
        text: node.content.trim(),
        child: InkText.compact(
          node.content.trim(),
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ], spacing: BistreSpacing.s4),
  );
}

/// Modal displaying extracted web source citations and collapsible raw turn metadata JSON.
class TurnDetailsModal extends StatefulWidget {
  const TurnDetailsModal({
    super.key,
    required this.node,
    required this.controller,
    required this.onClose,
  });

  final EngineNode node;
  final FolioController controller;
  final VoidCallback onClose;

  @override
  State<TurnDetailsModal> createState() => _TurnDetailsModalState();
}

class _TurnDetailsModalState extends State<TurnDetailsModal> {
  late BistreLocalizationController _l;

  /// The raw provider metadata & exchange blocks are diagnostics: folded until asked for.
  bool _showRaw = false, _requestOpen = false, _responseOpen = false;

  /// What was sent and what came back, while core keeps them (replies since it started).
  late final Future<EngineRawExchange?>? _exchange =
      widget.node.role == 'assistant'
      ? widget.controller.messageMutationController.rawExchangeFor(widget.node)
      : null;

  String _prettyMeta() {
    final raw = widget.node.providerMetaJson?.trim() ?? '';
    if (raw.isEmpty) return '{}';
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } on FormatException {
      return raw;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final c = widget.controller;
    // The sources core parsed from the provider's response, not URLs scraped from text.
    final sources = c.threadBranchController.groundingFor(widget.node.id),
        pretty = _prettyMeta(),
        media = MediaQuery.sizeOf(context);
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
      showDivider: true,
      reduceMotionOverride: c.reduceMotionOverride,
      maxWidth: (media.width * 0.92).clamp(280.0, 620.0),
      maxHeight: media.height * 0.78,
      closeIconSize: 15,
      child: ScrollEdgeFade.singleChild(
        fadeColor: theme.bgElevated,
        child: bistreColumn([
          // The plain summary first: model, tokens, time, cost.
          if (widget.node.usageMeta case final usage?)
            FolioSurface(
              child: bistreColumn([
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
                buildUsageBreakdownRows(context, usage),
              ], spacing: BistreSpacing.s8),
            ),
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
        icon: open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
        size: 14,
        expanded: open,
        semanticsLabel: _l.t(title),
        onPressed: onToggle,
      ),
    ),
    DisclosureReveal(
      open: open,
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
