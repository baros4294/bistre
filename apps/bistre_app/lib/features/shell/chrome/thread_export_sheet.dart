import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'chat_header_actions.dart' show ChatExportFormat;

/// Compact modal sheet for exporting the active conversation with format,
/// branch scope, and thinking/tool output filters.
class ThreadExportSheet extends StatefulWidget {
  const ThreadExportSheet({
    super.key,
    required this.controller,
    required this.onClose,
  });

  final FolioController controller;
  final VoidCallback onClose;

  @override
  State<ThreadExportSheet> createState() => _ThreadExportSheetState();
}

class _ThreadExportSheetState extends State<ThreadExportSheet> {
  ChatExportFormat _format = ChatExportFormat.markdown;
  String _branchScope = 'active_branch';
  bool _includeThinking = true, _includeTools = true;

  Widget _tile(
    BistreThemeData t,
    ChatExportFormat fmt,
    String title,
    String sub,
  ) {
    final sel = _format == fmt;
    return BistreInteractive(
      key: ValueKey('export_format_${fmt.name}'),
      onTap: () => setState(() => _format = fmt),
      selected: sel,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: '$title, $sub',
      builder: (_, hov, _) => bistrePanel(
        sel
            ? t.accentBrass.withValues(alpha: 0.12)
            : (hov ? t.hoverTint : t.bgElevated),
        radius: BistreRadius.control,
        border: sel ? t.accentBrass : t.borderControl,
        borderWidth: sel ? 1.8 : 1,
        child: BistreSpacing.xy(10, 8).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 2,
            children: [
              InkText.label(title, color: t.inkPrimary, singleLine: true),
              InkText.caption(sub, color: t.inkMuted, singleLine: true),
            ],
          ),
        ),
      ),
    );
  }

  Widget _checkRow(
    BistreThemeData t,
    String k,
    String label,
    bool on,
    VoidCallback toggle,
  ) => BistreInteractive(
    key: ValueKey(k),
    onTap: toggle,
    checked: on,
    semanticsLabel: label,
    focusBorderRadius: BistreRadius.r6,
    builder: (_, hov, _) => bistrePanel(
      hov ? t.hoverTint : null,
      radius: BistreRadius.chip,
      child: BistreSpacing.xy(4, 6).pad(
        Row(
          spacing: BistreSpacing.s8,
          children: [
            SizedBox.square(
              dimension: 18,
              child: bistrePanel(
                on ? t.accentWax : t.bgElevated,
                radius: BistreRadius.tiny,
                border: on ? t.accentWax : t.borderControl,
                child: on
                    ? BistreUiIcon.check.glyph(12, t.onAccentWax).centered
                    : null,
              ),
            ),
            InkText(label, color: t.inkPrimary).exp,
          ],
        ),
      ),
    ).constrain(minHeight: 36),
  );

  Widget _sec(String title, List<Widget> kids, [double gap = 8]) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: gap,
    children: [InkText.caption(title, isHeader: true), ...kids],
  );

  Widget _buildFooter(BistreLocalizationController l10n) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: BistreSpacing.s12,
    children: [
      const FolioDivider(),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        children: [
          EngravedButton(
            label: l10n.t(L10nKey.threadCancel),
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const ValueKey('thread_export_confirm'),
            label: l10n.t(L10nKey.chatExportConfirm),
            primary: true,
            onPressed: () {
              widget.onClose();
              _format.run(
                l10n,
                widget.controller,
                branchScope: _branchScope,
                includeThinking: _includeThinking,
                includeTools: _includeTools,
              );
            },
          ),
        ],
      ),
    ],
  );

  Widget _formatSection(
    BistreThemeData t,
    BistreLocalizationController l10n,
    bool stacked,
  ) {
    Widget item(ChatExportFormat f, L10nKey k, String sub) {
      final w = _tile(t, f, l10n.t(k), sub);
      return stacked ? w : w.exp;
    }

    return _sec(l10n.t(L10nKey.chatExportFormat), [
      Flex(
        direction: stacked ? Axis.vertical : Axis.horizontal,
        crossAxisAlignment: stacked
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.center,
        spacing: BistreSpacing.s8,
        children: [
          item(
            ChatExportFormat.markdown,
            L10nKey.chatExportFormatMarkdown,
            '.md',
          ),
          item(
            ChatExportFormat.html,
            L10nKey.chatExportFormatHtml,
            l10n.t(L10nKey.chatExportFormatHtmlHint),
          ),
          item(ChatExportFormat.json, L10nKey.chatExportFormatJson, '.json'),
        ],
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final stacked =
        isPhoneWidth(context) || textScaleOf(context) >= kHeaderStackTextScale;
    return BistreModalDialog(
      key: const ValueKey('thread_export_sheet'),
      title: l10n.t(L10nKey.chatInspectorExportSection),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      maxWidth: 420,
      maxHeight: (MediaQuery.sizeOf(context).height - 48).clamp(260.0, 560.0),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      footer: _buildFooter(l10n),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BistreSpacing.s16,
          children: [
            _formatSection(t, l10n, stacked),
            _sec(l10n.t(L10nKey.chatExportBranchScope), [
              BistreSegmentedControl<String>(
                expand: true,
                semanticsLabel: l10n.t(L10nKey.chatExportBranchScope),
                selected: _branchScope,
                onSelected: (v) => setState(() => _branchScope = v),
                options: [
                  BistreSegmentedOption(
                    value: 'active_branch',
                    label: l10n.t(L10nKey.chatExportScopeActive),
                  ),
                  BistreSegmentedOption(
                    value: 'all_branches',
                    label: l10n.t(L10nKey.chatExportScopeAll),
                  ),
                ],
              ),
            ]),
            _sec(l10n.t(L10nKey.chatExportContent), [
              _checkRow(
                t,
                'export_include_thinking',
                l10n.t(L10nKey.chatExportIncludeThinking),
                _includeThinking,
                () => setState(() => _includeThinking = !_includeThinking),
              ),
              _checkRow(
                t,
                'export_include_tools',
                l10n.t(L10nKey.chatExportIncludeTools),
                _includeTools,
                () => setState(() => _includeTools = !_includeTools),
              ),
            ], BistreSpacing.s4),
          ],
        ),
      ),
    );
  }
}
