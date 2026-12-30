part of 'thread_export_sheet.dart';

({int messages, int words, DateTime timestamp}) _computeExportStats(
  FolioController controller,
  String branchScope,
) {
  final all = controller.threadStore.unfoldedNodesById.values;
  final nodes = branchScope == 'all_branches' && all.isNotEmpty
      ? all
      : controller.visibleBranchNodes;
  var words = 0, latestMs = controller.activeThread?.updatedAtMs ?? 0;
  for (final n in nodes) {
    final t = n.content.trim();
    if (t.isNotEmpty) words += t.split(RegExp(r'\s+')).length;
    if (n.createdAtMs > latestMs) latestMs = n.createdAtMs;
  }
  return (
    messages: nodes.length,
    words: words,
    timestamp: latestMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(latestMs)
        : DateTime.now(),
  );
}

String _exportPreviewSnippet({
  required String? rawTitle,
  required ChatExportFormat format,
  required String branchScope,
  required int messages,
  required bool includeThinking,
  required bool includeTools,
}) {
  final title = (rawTitle ?? 'Untitled').trim();
  final safeTitle = title.isEmpty ? 'Untitled' : title;
  final flags = [
    if (includeThinking) 'thinking',
    if (includeTools) 'tools',
  ].join(', ');
  return switch (format) {
    ChatExportFormat.markdown =>
      '# $safeTitle\n> $branchScope · $messages messages${flags.isEmpty ? '' : ' · $flags'}',
    ChatExportFormat.html =>
      '<!doctype html><title>$safeTitle</title>\n<!-- $branchScope · $messages messages -->',
    ChatExportFormat.json =>
      '{"scope":"$branchScope","messages":$messages,"thinking":$includeThinking,"tools":$includeTools}',
  };
}

class _ThreadExportMetadataStrip extends StatelessWidget {
  const _ThreadExportMetadataStrip({
    required this.controller,
    required this.theme,
    required this.l10n,
    required this.format,
    required this.branchScope,
    required this.includeThinking,
    required this.includeTools,
    required this.copied,
  });

  final FolioController controller;
  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final ChatExportFormat format;
  final String branchScope;
  final bool includeThinking;
  final bool includeTools;
  final bool copied;

  @override
  Widget build(BuildContext context) {
    final stats = _computeExportStats(controller, branchScope);
    final filename = defaultExportFileName(
      controller.activeThread?.title,
      format.name,
    );
    final meta = l10n.joinMeta(<String>[
      l10n.t(
        branchScope == 'all_branches'
            ? L10nKey.chatExportScopeAll
            : L10nKey.chatExportScopeActive,
      ),
      l10n.t(L10nKey.chatContextCatMessages, {'count': stats.messages}),
      l10n.t(L10nKey.chatStatusWordCount, {'count': stats.words}),
      l10n.isolate(l10n.formatIsoDateTime(stats.timestamp)),
    ]);
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return DecoratedBox(
      key: const ValueKey<String>('export_metadata_summary'),
      decoration: BoxDecoration(
        color: theme.codeCardSurface,
        borderRadius: BistreRadius.card,
        border: Border.all(color: border),
      ),
      child: BistreSpacing.xy(12, 10).pad(
        bistreColumn([
          bistreRow(
            [
              BistreIcon(format.icon, size: 14, color: theme.accentBrass),
              InkText(
                filename,
                role: InkTextRole.codeBlock,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w600,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).exp,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
          InkText.caption(
            meta,
            color: theme.inkSecondary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            tabularFigures: true,
          ),
          const FolioDivider(),
          InkText(
            _exportPreviewSnippet(
              rawTitle: controller.activeThread?.title,
              format: format,
              branchScope: branchScope,
              messages: stats.messages,
              includeThinking: includeThinking,
              includeTools: includeTools,
            ),
            key: const ValueKey<String>('export_format_preview'),
            role: InkTextRole.codeBlock,
            color: theme.inkMuted,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textDirection: TextDirection.ltr,
          ),
          BistreSavedHairlinePulse(
            key: const ValueKey<String>('export_copied_pulse'),
            active: copied,
            color: theme.statusOk,
            width: double.infinity,
            reduceMotionOverride: controller.reduceMotionOverride,
          ),
        ], spacing: 6),
      ),
    );
  }
}

class _ThreadExportFormatRow extends StatelessWidget {
  const _ThreadExportFormatRow({
    required this.theme,
    required this.l10n,
    required this.format,
    required this.selected,
    required this.touchRow,
    required this.focusNode,
    required this.onSelect,
  });

  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final ChatExportFormat format;
  final bool selected;
  final bool touchRow;
  final FocusNode focusNode;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final (title, hint) = switch (format) {
      ChatExportFormat.markdown => (
        l10n.t(L10nKey.chatExportFormatMarkdown),
        '.md',
      ),
      ChatExportFormat.html => (
        l10n.t(L10nKey.chatExportFormatHtml),
        l10n.t(L10nKey.chatExportFormatHtmlHint),
      ),
      ChatExportFormat.json => (l10n.t(L10nKey.chatExportFormatJson), '.json'),
    };
    final stackHint = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    final activeColor = theme.reducedEffects
        ? theme.inkPrimary
        : theme.accentBrass;
    final vPad = touchRow ? 12.0 : 9.0;
    final hintWidget = InkText.caption(
      hint,
      color: selected ? theme.inkSecondary : theme.inkMuted,
      singleLine: true,
      tabularFigures: true,
      textDirection: TextDirection.ltr,
    );
    final titleWidget = InkText.compact(
      title,
      color: selected ? activeColor : theme.inkPrimary,
      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
      singleLine: !stackHint,
    );
    return BistreInteractive(
      key: ValueKey('export_format_${format.name}'),
      focusNode: focusNode,
      autofocus: selected,
      onTap: onSelect,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: '$title, $hint',
      focusBorderRadius: 0,
      builder: (_, hov, focused) => EaseDecoration(
        decoration: BoxDecoration(
          color: selected
              ? theme.activeSelectionFill(theme.bgSurface)
              : (hov || focused ? theme.hoverTint : null),
          border: (selected || focused) && theme.reducedEffects
              ? Border.symmetric(
                  horizontal: BorderSide(color: theme.borderControl),
                )
              : null,
        ),
        child: BistreSpacing.steb(12, vPad, 10, vPad)
            .pad(
              bistreRow(
                [
                  BistreIcon(
                    format.icon,
                    size: 15,
                    color: selected ? activeColor : theme.inkMuted,
                  ),
                  if (stackHint)
                    bistreColumn([titleWidget, hintWidget], spacing: 2).exp
                  else ...[
                    titleWidget.exp,
                    Flexible(flex: 0, child: hintWidget),
                  ],
                  SizedBox(
                    width: 14,
                    child: selected
                        ? BistreUiIcon.check.glyph(14, activeColor)
                        : null,
                  ),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
            )
            .constrain(minHeight: touchRow ? 48.0 : 40.0),
      ),
    );
  }
}

class _ThreadExportSwitchRow extends StatelessWidget {
  const _ThreadExportSwitchRow({
    required this.theme,
    required this.keyName,
    required this.label,
    required this.value,
    required this.touchRow,
    required this.reduceMotionOverride,
    required this.onToggle,
  });

  final BistreThemeData theme;
  final String keyName;
  final String label;
  final bool value;
  final bool touchRow;
  final bool reduceMotionOverride;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => BistreInteractive(
    key: ValueKey(keyName),
    onTap: onToggle,
    checked: value,
    semanticsLabel: label,
    focusBorderRadius: BistreRadius.r6,
    builder: (_, hov, _) => EaseDecoration(
      decoration: BoxDecoration(
        color: hov ? theme.hoverTint : theme.hoverTint.withValues(alpha: 0),
        borderRadius: BistreRadius.chip,
      ),
      child: BistreSpacing.xy(6, touchRow ? 10 : 7)
          .pad(
            bistreRow(
              [
                InkText.compact(label, color: theme.inkPrimary).exp,
                ExcludeSemantics(
                  child: BistreSwitch(
                    value: value,
                    semanticsLabel: label,
                    reduceMotionOverride: reduceMotionOverride,
                    onChanged: (_) => onToggle(),
                  ),
                ),
              ],
              spacing: BistreSpacing.s12,
              max: true,
            ),
          )
          .constrain(minHeight: touchRow ? 48.0 : 40.0),
    ),
  );
}

Widget _buildExportSection(String title, List<Widget> kids, [double gap = 6]) =>
    bistreColumn([
      InkText(title, role: InkTextRole.sectionEyebrow, isHeader: true),
      ...kids,
    ], spacing: gap);

Widget _buildExportGroupFrame(BistreThemeData t, Widget child) => ClipRRect(
  borderRadius: BistreRadius.card,
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: t.bgSurface,
      borderRadius: BistreRadius.card,
      border: Border.all(
        color: t.reducedEffects ? t.borderControl : t.borderHairline,
      ),
    ),
    child: child,
  ),
);

Widget _buildExportFooter({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required bool copied,
  required bool copying,
  required VoidCallback onClose,
  required VoidCallback onCopy,
  required VoidCallback onConfirm,
}) => bistreWrap(
  [
    EngravedButton(label: l10n.t(L10nKey.threadCancel), onPressed: onClose),
    EngravedButton(
      key: const ValueKey<String>('thread_export_copy'),
      icon: copied ? BistreUiIcon.check : BistreUiIcon.copy,
      iconColor: copied ? theme.statusOk : null,
      label: l10n.t(copied ? L10nKey.chatActionCopied : L10nKey.chatActionCopy),
      onPressed: copying ? null : onCopy,
    ),
    EngravedButton(
      key: const ValueKey<String>('thread_export_confirm'),
      label: l10n.t(L10nKey.chatExportConfirm),
      icon: BistreUiIcon.exportIcon,
      iconColor: theme.onAccentWax,
      primary: true,
      onPressed: onConfirm,
    ),
  ],
  spacing: BistreSpacing.s8,
  runSpacing: BistreSpacing.s8,
  alignment: WrapAlignment.end,
  center: true,
);
