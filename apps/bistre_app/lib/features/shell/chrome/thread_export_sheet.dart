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
    BistreThemeData theme,
    ChatExportFormat fmt,
    String title,
    String subtitle,
  ) {
    final sel = _format == fmt;
    return BistreInteractive(
      key: ValueKey<String>('export_format_${fmt.name}'),
      onTap: () => setState(() => _format = fmt),
      selected: sel,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: '$title, $subtitle',
      builder: (_, hovered, _) => bistrePanel(
        sel
            ? theme.accentBrass.withValues(alpha: 0.12)
            : (hovered ? theme.hoverTint : theme.bgElevated),
        radius: BistreRadius.control,
        border: sel ? theme.accentBrass : theme.borderControl,
        borderWidth: sel ? 1.8 : 1,
        child: BistreSpacing.xy(10, 8).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 2,
            children: [
              InkText.label(title, color: theme.inkPrimary, singleLine: true),
              InkText.caption(
                subtitle,
                color: theme.inkMuted,
                singleLine: true,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _checkRow(
    BistreThemeData theme,
    String keyName,
    String label,
    bool checked,
    ValueChanged<bool> onChanged,
  ) => BistreInteractive(
    key: ValueKey<String>(keyName),
    onTap: () => onChanged(!checked),
    checked: checked,
    semanticsLabel: label,
    focusBorderRadius: BistreRadius.r6,
    builder: (_, hovered, _) => bistrePanel(
      hovered ? theme.hoverTint : null,
      radius: BistreRadius.chip,
      child: BistreSpacing.xy(4, 6).pad(
        Row(
          spacing: BistreSpacing.s8,
          children: [
            SizedBox.square(
              dimension: 18,
              child: bistrePanel(
                checked ? theme.accentWax : theme.bgElevated,
                radius: BistreRadius.tiny,
                border: checked ? theme.accentWax : theme.borderControl,
                child: checked
                    ? BistreUiIcon.check
                          .glyph(12, theme.onAccentWax)
                          .align(Alignment.center)
                    : null,
              ),
            ),
            InkText(label, color: theme.inkPrimary).exp,
          ],
        ),
      ),
    ).constrain(minHeight: 36),
  );

  Widget _section(
    String title,
    List<Widget> children, [
    double gap = BistreSpacing.s8,
  ]) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: gap,
    children: [InkText.caption(title, isHeader: true), ...children],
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
            key: const ValueKey<String>('thread_export_confirm'),
            label: l10n.t(L10nKey.chatExportConfirm),
            primary: true,
            onPressed: _submit,
          ),
        ],
      ),
    ],
  );

  void _submit() {
    final l10n = BistreLocalizations.of(context);
    widget.onClose();
    _format.run(
      l10n,
      widget.controller,
      branchScope: _branchScope,
      includeThinking: _includeThinking,
      includeTools: _includeTools,
    );
  }

  Widget _buildFormatSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool stacked,
  ) {
    final tiles = [
      for (final (fmt, titleKey, sub) in [
        (ChatExportFormat.markdown, L10nKey.chatExportFormatMarkdown, '.md'),
        (
          ChatExportFormat.html,
          L10nKey.chatExportFormatHtml,
          l10n.t(L10nKey.chatExportFormatHtmlHint),
        ),
        (ChatExportFormat.json, L10nKey.chatExportFormatJson, '.json'),
      ])
        _tile(theme, fmt, l10n.t(titleKey), sub),
    ];
    return _section(l10n.t(L10nKey.chatExportFormat), [
      stacked
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: BistreSpacing.s8,
              children: tiles,
            )
          : Row(
              spacing: BistreSpacing.s8,
              children: [for (final t in tiles) t.exp],
            ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final stacked =
        isPhoneWidth(context) || textScaleOf(context) >= kHeaderStackTextScale;
    return BistreModalDialog(
      key: const ValueKey<String>('thread_export_sheet'),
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
            _buildFormatSection(theme, l10n, stacked),
            _section(l10n.t(L10nKey.chatExportBranchScope), [
              BistreSegmentedControl<String>(
                expand: true,
                semanticsLabel: l10n.t(L10nKey.chatExportBranchScope),
                selected: _branchScope,
                onSelected: (v) => setState(() => _branchScope = v),
                options: [
                  BistreSegmentedOption<String>(
                    value: 'active_branch',
                    label: l10n.t(L10nKey.chatExportScopeActive),
                  ),
                  BistreSegmentedOption<String>(
                    value: 'all_branches',
                    label: l10n.t(L10nKey.chatExportScopeAll),
                  ),
                ],
              ),
            ]),
            _section(l10n.t(L10nKey.chatExportContent), [
              _checkRow(
                theme,
                'export_include_thinking',
                l10n.t(L10nKey.chatExportIncludeThinking),
                _includeThinking,
                (v) => setState(() => _includeThinking = v),
              ),
              _checkRow(
                theme,
                'export_include_tools',
                l10n.t(L10nKey.chatExportIncludeTools),
                _includeTools,
                (v) => setState(() => _includeTools = v),
              ),
            ], BistreSpacing.s4),
          ],
        ),
      ),
    );
  }
}
