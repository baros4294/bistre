import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/focusable_horizontal_scroller.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/bistre_selection_controls.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'studio_telemetry_widgets.dart';

typedef _PromptPayloadSummary = ({
  String prettyJson,
  int byteLength,
  int messageCount,
  int toolCount,
});

const _PromptPayloadSummary _kEmptyPayloadSummary = (
  prettyJson: '{}',
  byteLength: 2,
  messageCount: 0,
  toolCount: 0,
);

_PromptPayloadSummary _analyzeRequestBody(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return _kEmptyPayloadSummary;
  final byteLength = utf8.encode(trimmed).length;
  try {
    final decoded = jsonDecode(trimmed);
    var msgCount = 0;
    var toolCount = 0;
    if (decoded is Map<String, Object?>) {
      if (decoded['messages'] case final List<Object?> msgs) {
        msgCount = msgs.length;
      } else if (decoded['input'] case final List<Object?> input) {
        msgCount = input.length;
      }
      if (decoded['tools'] case final List<Object?> tools) {
        toolCount = tools.length;
      }
    }
    return (
      prettyJson: const JsonEncoder.withIndent('  ').convert(decoded),
      byteLength: byteLength,
      messageCount: msgCount,
      toolCount: toolCount,
    );
  } on FormatException {
    return (
      prettyJson: raw,
      byteLength: byteLength,
      messageCount: 0,
      toolCount: 0,
    );
  }
}

/// Prompt Inspector for `RunsDockPanel`: structured request telemetry,
/// collapsible headers disclosure, and selectable JSON body slab with JSON
/// pretty-printing cached off `build()`.
class StudioPromptInspector extends StatefulWidget {
  const StudioPromptInspector({
    super.key,
    required this.controller,
    this.reduceMotionOverride = false,
  });

  final FolioController controller;
  final bool reduceMotionOverride;

  @override
  State<StudioPromptInspector> createState() => _StudioPromptInspectorState();
}

class _StudioPromptInspectorState extends State<StudioPromptInspector> {
  bool _headersOpen = false;
  String? _cachedRaw;
  _PromptPayloadSummary _summary = _kEmptyPayloadSummary;

  @override
  void initState() {
    super.initState();
    widget.controller.threadStore.addListener(_onThreadChanged);
    _syncPayload();
  }

  @override
  void didUpdateWidget(covariant StudioPromptInspector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.threadStore.removeListener(_onThreadChanged);
      widget.controller.threadStore.addListener(_onThreadChanged);
    }
    _syncPayload();
  }

  @override
  void dispose() {
    widget.controller.threadStore.removeListener(_onThreadChanged);
    super.dispose();
  }

  void _onThreadChanged() {
    if (_syncPayload() && mounted) setState(() {});
  }

  bool _syncPayload() {
    final raw =
        widget.controller.threadWorkspaceController.inspectedRequest?.bodyJson;
    if (raw == _cachedRaw) return false;
    _cachedRaw = raw;
    _summary = raw == null ? _kEmptyPayloadSummary : _analyzeRequestBody(raw);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final req = ctrl.threadWorkspaceController.inspectedRequest;
    final err = ctrl.threadWorkspaceController.inspectedRequestError;

    if (err != null) {
      return BistreLiveStatus.text(l10n.tRawKey(err), color: theme.statusErr);
    }
    if (req == null) {
      return FolioEmptyState.compact(
        icon: BistreUiIcon.code,
        title: l10n.t(L10nKey.studioTabPrompt),
        actionLabel: l10n.t(L10nKey.chatTurnRawRequest),
        onAction: () =>
            unawaited(ctrl.threadWorkspaceController.refreshPromptInspector()),
        padding: BistreSpacing.symV(4),
      );
    }

    final summary = _summary;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final payloadMetrics = <String>[
      if (req.dialect.trim().isNotEmpty) req.dialect.trim(),
      l10n.fileSize(summary.byteLength),
      if (summary.messageCount > 0)
        l10n.t(L10nKey.chatContextCatMessages, {'count': summary.messageCount}),
      if (summary.toolCount > 0)
        l10n.t(L10nKey.studioPromptToolCount, {'count': summary.toolCount}),
    ];

    return bistreColumn(
      [
        _buildHeaderBar(theme, l10n, req, summary.prettyJson, ctrl),
        InkText.caption(
          req.url,
          color: theme.inkMuted,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textDirection: TextDirection.ltr,
        ),
        if (payloadMetrics.isNotEmpty)
          StudioTelemetryRow(
            label: l10n.t(L10nKey.studioTelemetryPayload),
            value: l10n.joinMeta(payloadMetrics),
            valueColor: theme.inkSecondary,
            valueWeight: FontWeight.w400,
          ),
        if (req.headers.isNotEmpty)
          _buildHeadersDisclosure(theme, l10n, req.headers),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.codeCardSurface,
            borderRadius: BistreRadius.card,
            border: Border.all(color: hairline),
          ),
          child: ScrollEdgeFade.singleChild(
            fadeColor: theme.codeCardSurface,
            padding: const EdgeInsetsDirectional.all(10),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: FocusableHorizontalScroller(
                fadeColor: theme.codeCardSurface,
                child: BistreSelectableRegion(
                  child: InkText(
                    summary.prettyJson,
                    role: InkTextRole.codeBlock,
                    color: theme.inkSecondary,
                    textDirection: TextDirection.ltr,
                  ),
                ),
              ),
            ),
          ),
        ).constrain(maxHeight: 240),
      ],
      spacing: 6,
      max: true,
    );
  }

  Widget _buildHeaderBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineInspectedRequest req,
    String prettyBody,
    FolioController ctrl,
  ) => BistreActionRow(
    builder: (ctx, hovered, hasFocusWithin) {
      final isDesktop = isStudioDesktopWidth(ctx);
      final showActions = !isDesktop || hovered || hasFocusWithin;
      return bistreRow([
        InkText(
          req.method,
          role: InkTextRole.codeBlock,
          color: theme.accentBrass,
          fontWeight: FontWeight.w600,
          singleLine: true,
          textDirection: TextDirection.ltr,
        ),
        const SizedBox(width: 6),
        InkText.caption(
          req.model,
          color: theme.inkPrimary,
          fontWeight: FontWeight.w500,
          singleLine: true,
          textDirection: TextDirection.ltr,
        ).exp,
        RestAccessibleActions(
          visible: showActions,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: BistreSpacing.only(s: 6).pad(
            bistreRow([
              BistreIconButton(
                icon: BistreUiIcon.copy,
                size: 13,
                dimension: isDesktop ? 28 : 36,
                semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                onPressed: () => unawaited(ctrl.copyText(prettyBody)),
              ),
              BistreIconButton(
                icon: BistreUiIcon.refresh,
                size: 13,
                dimension: isDesktop ? 28 : 36,
                semanticsLabel: l10n.t(L10nKey.studioTabPrompt),
                onPressed: () => unawaited(
                  ctrl.threadWorkspaceController.refreshPromptInspector(),
                ),
              ),
            ]),
          ),
        ),
      ], max: true).constrain(minHeight: isDesktop ? 28 : 36);
    },
  );

  Widget _buildHeadersDisclosure(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<(String, String)> headers,
  ) {
    final headersLabel = l10n.t(L10nKey.providerHeadersLabel);
    return bistreColumn([
      BistreInteractive(
        key: const ValueKey<String>('studio_prompt_headers_toggle'),
        semanticsLabel: '$headersLabel (${headers.length})',
        expanded: _headersOpen,
        selected: _headersOpen,
        onTap: () => setState(() => _headersOpen = !_headersOpen),
        builder: (_, hovered, _) => bistrePanel(
          hovered ? theme.hoverTint : null,
          radius: BistreRadius.control,
          padding: BistreSpacing.xy(4, 5),
          child: bistreRow(
            [
              InkText.caption(
                headersLabel,
                color: theme.inkSecondary,
                fontWeight: FontWeight.w500,
                singleLine: true,
              ).exp,
              StudioLtrMetricText('${headers.length}', color: theme.inkMuted),
              VSyncDisclosureChevron(
                open: _headersOpen,
                size: 16,
                color: _headersOpen ? theme.inkSecondary : theme.inkMuted,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ],
            spacing: 6,
            max: true,
          ),
        ),
      ),
      DisclosureReveal(
        open: _headersOpen,
        reduceMotionOverride: widget.reduceMotionOverride,
        child: BistreSpacing.steb(14, 2, 2, 4).pad(
          bistreColumn([
            for (var i = 0; i < headers.length; i++) ...[
              if (i > 0) const FolioDivider(),
              BistreSpacing.symV(4).pad(
                bistreRow(
                  [
                    InkText.caption(
                      headers[i].$1,
                      color: theme.inkSecondary,
                      fontWeight: FontWeight.w500,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ).flexible,
                    InkText.caption(
                      headers[i].$2,
                      color: theme.inkMuted,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ).exp,
                  ],
                  spacing: 8,
                  max: true,
                ),
              ),
            ],
          ], max: true),
        ),
      ),
    ], max: true);
  }
}
