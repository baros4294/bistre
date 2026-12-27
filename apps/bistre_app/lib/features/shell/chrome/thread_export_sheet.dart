import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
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

  Widget _formatRow(
    BuildContext context,
    BistreThemeData t,
    ChatExportFormat fmt,
    String title,
    String sub,
  ) {
    final sel = _format == fmt;
    final touchRow = isTouchPlatform || isPhoneWidth(context);
    return BistreInteractive(
      key: ValueKey('export_format_${fmt.name}'),
      onTap: () => setState(() => _format = fmt),
      selected: sel,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: '$title, $sub',
      focusBorderRadius: BistreRadius.r6,
      builder: (_, hov, _) => EaseDecoration(
        decoration: BoxDecoration(
          color: sel
              ? t.accentBrass.withValues(alpha: t.isDark ? 0.14 : 0.09)
              : (hov ? t.hoverTint : t.hoverTint.withValues(alpha: 0)),
          borderRadius: BistreRadius.chip,
        ),
        child: BistreSpacing.xy(8, touchRow ? 10 : 8)
            .pad(
              bistreRow(
                [
                  SizedBox(
                    width: 3,
                    height: 22,
                    child: EaseDecoration(
                      decoration: BoxDecoration(
                        color: sel
                            ? t.accentWax
                            : t.accentWax.withValues(alpha: 0),
                        borderRadius: const BorderRadius.all(
                          Radius.circular(1.5),
                        ),
                      ),
                      child: const SizedBox.shrink(),
                    ),
                  ),
                  BistreIcon(
                    fmt.icon,
                    size: 15,
                    color: sel ? t.accentWax : t.inkMuted,
                  ),
                  bistreColumn(
                    [
                      InkText.label(
                        title,
                        color: t.inkPrimary,
                        singleLine: true,
                      ),
                      InkText.caption(sub, color: t.inkMuted, singleLine: true),
                    ],
                    spacing: 2,
                    start: true,
                  ).exp,
                  if (sel) BistreUiIcon.check.glyph(14, t.accentWax),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
            )
            .constrain(minHeight: touchRow ? 48.0 : 40.0),
      ),
    );
  }

  Widget _checkRow(
    BuildContext context,
    BistreThemeData t,
    String k,
    String label,
    bool on,
    VoidCallback toggle,
  ) {
    final touchRow = isTouchPlatform || isPhoneWidth(context);
    return BistreInteractive(
      key: ValueKey(k),
      onTap: toggle,
      checked: on,
      semanticsLabel: label,
      focusBorderRadius: BistreRadius.r6,
      builder: (_, hov, _) => bistrePanel(
        hov ? t.hoverTint : null,
        radius: BistreRadius.chip,
        child: BistreSpacing.xy(4, touchRow ? 10 : 6).pad(
          bistreRow(
            [
              SizedBox.square(
                dimension: 18,
                child: EaseDecoration(
                  decoration: BoxDecoration(
                    color: on ? t.accentWax : t.bgElevated,
                    borderRadius: BistreRadius.tiny,
                    border: Border.all(
                      color: on ? t.accentWax : t.borderControl,
                      width: 1.25,
                    ),
                  ),
                  child: on
                      ? BistreUiIcon.check.glyph(12, t.onAccentWax).centered
                      : const SizedBox.shrink(),
                ),
              ),
              InkText(label, color: t.inkPrimary).exp,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
        ),
      ).constrain(minHeight: touchRow ? 48.0 : 36.0),
    );
  }

  Widget _sec(String title, List<Widget> kids, [double gap = 8]) =>
      bistreColumn([
        InkText.caption(title, isHeader: true),
        ...kids,
      ], spacing: gap);

  Widget _buildFooter(BistreLocalizationController l10n) => bistreColumn([
    const FolioDivider(),
    bistreWrap(
      [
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
      spacing: BistreSpacing.s8,
      alignment: WrapAlignment.end,
    ),
  ], spacing: BistreSpacing.s12);

  Widget _formatSection(
    BuildContext context,
    BistreThemeData t,
    BistreLocalizationController l10n,
  ) => _sec(l10n.t(L10nKey.chatExportFormat), [
    bistreColumn([
      _formatRow(
        context,
        t,
        ChatExportFormat.markdown,
        l10n.t(L10nKey.chatExportFormatMarkdown),
        '.md',
      ),
      const FolioDivider(),
      _formatRow(
        context,
        t,
        ChatExportFormat.html,
        l10n.t(L10nKey.chatExportFormatHtml),
        l10n.t(L10nKey.chatExportFormatHtmlHint),
      ),
      const FolioDivider(),
      _formatRow(
        context,
        t,
        ChatExportFormat.json,
        l10n.t(L10nKey.chatExportFormatJson),
        '.json',
      ),
    ]),
  ], BistreSpacing.s4);

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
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
        child: bistreColumn([
          _formatSection(context, t, l10n),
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
              context,
              t,
              'export_include_thinking',
              l10n.t(L10nKey.chatExportIncludeThinking),
              _includeThinking,
              () => setState(() => _includeThinking = !_includeThinking),
            ),
            _checkRow(
              context,
              t,
              'export_include_tools',
              l10n.t(L10nKey.chatExportIncludeTools),
              _includeTools,
              () => setState(() => _includeTools = !_includeTools),
            ),
          ], BistreSpacing.s4),
        ], spacing: BistreSpacing.s16),
      ),
    );
  }
}
