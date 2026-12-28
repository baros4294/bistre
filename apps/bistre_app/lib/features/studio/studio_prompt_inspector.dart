import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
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

_PromptPayloadSummary _analyzeRequestBody(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return (prettyJson: '{}', byteLength: 2, messageCount: 0, toolCount: 0);
  }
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

/// Editorial Prompt Inspector for `RunsDockPanel`: structured request telemetry,
/// collapsible headers disclosure, and flat architectural JSON body slab.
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
  _PromptPayloadSummary? _cachedSummary;

  _PromptPayloadSummary _summaryFor(String raw) {
    if (_cachedRaw == raw && _cachedSummary != null) return _cachedSummary!;
    _cachedRaw = raw;
    return _cachedSummary = _analyzeRequestBody(raw);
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

    final summary = _summaryFor(req.bodyJson);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final payloadMetrics = <String>[
      if (req.dialect.trim().isNotEmpty) req.dialect.trim(),
      l10n.fileSize(summary.byteLength),
      if (summary.messageCount > 0)
        l10n.t(L10nKey.chatContextCatMessages, {'count': summary.messageCount}),
      if (summary.toolCount > 0)
        '${summary.toolCount} ${l10n.t(L10nKey.chatToolsTitle)}',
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
            border: BorderDirectional(
              start: BorderSide(
                color: theme.reducedEffects
                    ? theme.borderControl
                    : theme.accentBrass.withValues(alpha: 0.65),
                width: kStudioRubricWidth,
              ),
              top: BorderSide(color: hairline),
              bottom: BorderSide(color: hairline),
            ),
          ),
          child: ScrollEdgeFade.singleChild(
            fadeColor: theme.codeCardSurface,
            padding: const EdgeInsetsDirectional.all(10),
            child: InkText(
              summary.prettyJson,
              role: InkTextRole.codeBlock,
              color: theme.inkSecondary,
              textDirection: TextDirection.ltr,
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
                size: 11,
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
