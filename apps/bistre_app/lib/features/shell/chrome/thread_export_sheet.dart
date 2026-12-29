import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart'
    show activeRailDecoration;
import '../controller/folio_controller.dart';
import 'chat_header_actions.dart' show ChatExportFormat;

/// Export modal sheet (centered dialog on desktop, [BistreBottomSheet] on
/// mobile) for exporting or copying the active conversation with live metadata
/// summary, format selection, branch scope, and content switches.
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
  bool _copying = false, _copied = false;
  Timer? _copiedResetTimer;
  late final List<FocusNode> _formatFocusNodes = [
    for (final f in ChatExportFormat.values)
      FocusNode(debugLabel: 'export_format_${f.name}'),
  ];

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    for (final node in _formatFocusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _mutate(VoidCallback fn) => setState(() {
    fn();
    _copied = false;
  });

  void _selectFormat(ChatExportFormat fmt, {bool focusRow = false}) {
    if (_format != fmt || _copied) _mutate(() => _format = fmt);
    if (focusRow) _formatFocusNodes[fmt.index].requestFocus();
  }

  void _confirmExport(BistreLocalizationController l10n) {
    widget.onClose();
    _format.run(
      l10n,
      widget.controller,
      branchScope: _branchScope,
      includeThinking: _includeThinking,
      includeTools: _includeTools,
    );
  }

  KeyEventResult _handleFormatKey(
    BistreLocalizationController l10n,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _format.index,
      itemCount: ChatExportFormat.values.length,
    );
    if (next != null) {
      _selectFormat(ChatExportFormat.values[next], focusRow: true);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _confirmExport(l10n);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  ({int messages, int words, DateTime timestamp}) _computeStats() {
    final all = widget.controller.threadStore.unfoldedNodesById.values;
    final nodes = _branchScope == 'all_branches' && all.isNotEmpty
        ? all
        : widget.controller.visibleBranchNodes;
    var words = 0, latestMs = widget.controller.activeThread?.updatedAtMs ?? 0;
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

  Future<void> _copyExport() async {
    if (_copying) return;
    setState(() => _copying = true);
    final transfer = widget.controller.threadTransferController;
    final content = await transfer.exportActiveThread(
      _format.name,
      branchScope: _branchScope,
      includeThinking: _includeThinking,
      includeTools: _includeTools,
    );
    if (!mounted) return;
    if (content == null) {
      return setState(() => _copying = false);
    }
    await transfer.copyExportedThreadToClipboard(content);
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copying = !(_copied = true));
    _copiedResetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  String _previewSnippet(int messages) {
    final title = (widget.controller.activeThread?.title ?? 'Untitled').trim();
    final safeTitle = title.isEmpty ? 'Untitled' : title;
    final flags = [
      if (_includeThinking) 'thinking',
      if (_includeTools) 'tools',
    ].join(', ');
    return switch (_format) {
      ChatExportFormat.markdown =>
        '# $safeTitle\n> $_branchScope · $messages messages${flags.isEmpty ? '' : ' · $flags'}',
      ChatExportFormat.html =>
        '<!doctype html><title>$safeTitle</title>\n<!-- $_branchScope · $messages messages -->',
      ChatExportFormat.json =>
        '{"scope":"$_branchScope","messages":$messages,"thinking":$_includeThinking,"tools":$_includeTools}',
    };
  }

  Widget _metadataStrip(BistreThemeData t, BistreLocalizationController l10n) {
    final stats = _computeStats();
    final filename = defaultExportFileName(
      widget.controller.activeThread?.title,
      _format.name,
    );
    final meta = l10n.joinMeta(<String>[
      l10n.t(
        _branchScope == 'all_branches'
            ? L10nKey.chatExportScopeAll
            : L10nKey.chatExportScopeActive,
      ),
      l10n.t(L10nKey.chatContextCatMessages, {'count': stats.messages}),
      l10n.t(L10nKey.chatStatusWordCount, {'count': stats.words}),
      l10n.isolate(l10n.formatIsoDateTime(stats.timestamp)),
    ]);
    final border = t.reducedEffects ? t.borderControl : t.borderHairline;
    return DecoratedBox(
      key: const ValueKey<String>('export_metadata_summary'),
      decoration: BoxDecoration(
        color: t.codeCardSurface,
        borderRadius: BistreRadius.card,
        border: Border.all(color: border),
      ),
      child: BistreSpacing.xy(12, 10).pad(
        bistreColumn([
          bistreRow(
            [
              BistreIcon(_format.icon, size: 14, color: t.accentBrass),
              InkText(
                filename,
                role: InkTextRole.codeBlock,
                color: t.inkPrimary,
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
            color: t.inkSecondary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            tabularFigures: true,
          ),
          const FolioDivider(),
          InkText(
            _previewSnippet(stats.messages),
            key: const ValueKey<String>('export_format_preview'),
            role: InkTextRole.codeBlock,
            color: t.inkMuted,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textDirection: TextDirection.ltr,
          ),
          BistreSavedHairlinePulse(
            key: const ValueKey<String>('export_copied_pulse'),
            active: _copied,
            color: t.statusOk,
            width: double.infinity,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
        ], spacing: 6),
      ),
    );
  }

  Widget _formatRow(
    BuildContext context,
    BistreThemeData t,
    BistreLocalizationController l10n,
    ChatExportFormat fmt,
    bool touchRow,
  ) {
    final (title, hint) = switch (fmt) {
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
    final sel = _format == fmt;
    final stackHint = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    final activeColor = t.reducedEffects ? t.inkPrimary : t.accentBrass;
    final vPad = touchRow ? 12.0 : 9.0;
    final hintWidget = InkText.caption(
      hint,
      color: sel ? t.inkSecondary : t.inkMuted,
      singleLine: true,
      tabularFigures: true,
      textDirection: TextDirection.ltr,
    );
    final titleWidget = InkText.compact(
      title,
      color: sel ? activeColor : t.inkPrimary,
      fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
      singleLine: !stackHint,
    );
    return BistreInteractive(
      key: ValueKey('export_format_${fmt.name}'),
      focusNode: _formatFocusNodes[fmt.index],
      autofocus: sel,
      onTap: () => _selectFormat(fmt),
      selected: sel,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: '$title, $hint',
      focusBorderRadius: 0,
      builder: (_, hov, focused) => EaseDecoration(
        decoration: activeRailDecoration(
          t,
          selected: sel,
          hovered: hov,
          highlighted: focused,
        ),
        child: BistreSpacing.steb(12, vPad, 10, vPad)
            .pad(
              bistreRow(
                [
                  BistreIcon(
                    fmt.icon,
                    size: 15,
                    color: sel ? activeColor : t.inkMuted,
                  ),
                  if (stackHint)
                    bistreColumn([titleWidget, hintWidget], spacing: 2).exp
                  else ...[
                    titleWidget.exp,
                    Flexible(flex: 0, child: hintWidget),
                  ],
                  SizedBox(
                    width: 14,
                    child: sel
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

  Widget _switchRow(
    BistreThemeData t,
    String keyName,
    String label,
    bool on,
    bool touchRow,
    VoidCallback toggle,
  ) => BistreInteractive(
    key: ValueKey(keyName),
    onTap: toggle,
    checked: on,
    semanticsLabel: label,
    focusBorderRadius: BistreRadius.r6,
    builder: (_, hov, _) => EaseDecoration(
      decoration: BoxDecoration(
        color: hov ? t.hoverTint : t.hoverTint.withValues(alpha: 0),
        borderRadius: BistreRadius.chip,
      ),
      child: BistreSpacing.xy(6, touchRow ? 10 : 7)
          .pad(
            bistreRow(
              [
                InkText.compact(label, color: t.inkPrimary).exp,
                ExcludeSemantics(
                  child: BistreSwitch(
                    value: on,
                    semanticsLabel: label,
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                    onChanged: (_) => toggle(),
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

  Widget _sec(String title, List<Widget> kids, [double gap = 6]) =>
      bistreColumn([
        InkText(title, role: InkTextRole.sectionEyebrow, isHeader: true),
        ...kids,
      ], spacing: gap);

  Widget _buildFooter(BistreThemeData t, BistreLocalizationController l10n) =>
      bistreWrap(
        [
          EngravedButton(
            label: l10n.t(L10nKey.threadCancel),
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const ValueKey<String>('thread_export_copy'),
            icon: _copied ? BistreUiIcon.check : BistreUiIcon.copy,
            iconColor: _copied ? t.statusOk : null,
            label: l10n.t(
              _copied ? L10nKey.chatActionCopied : L10nKey.chatActionCopy,
            ),
            onPressed: _copying ? null : () => unawaited(_copyExport()),
          ),
          EngravedButton(
            key: const ValueKey<String>('thread_export_confirm'),
            label: l10n.t(L10nKey.chatExportConfirm),
            icon: BistreUiIcon.exportIcon,
            iconColor: t.onAccentWax,
            primary: true,
            onPressed: () => _confirmExport(l10n),
          ),
        ],
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      );

  Widget _groupFrame(BistreThemeData t, Widget child) => ClipRRect(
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

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final touchRow = isTouchPlatform || isTouchViewport(context);
    return BistreModalDialog(
      key: const ValueKey<String>('thread_export_sheet'),
      icon: BistreUiIcon.exportIcon,
      title: l10n.t(L10nKey.chatInspectorExportSection),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      showDivider: true,
      recessedHeader: true,
      maxWidth: 448,
      maxHeight: (MediaQuery.sizeOf(context).height - 48).clamp(280.0, 660.0),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'thread_export',
      footer: _buildFooter(t, l10n),
      child: RepaintBoundary(
        child: SingleChildScrollView(
          child: bistreColumn([
            _metadataStrip(t, l10n),
            _sec(l10n.t(L10nKey.chatExportFormat), [
              _groupFrame(
                t,
                Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: (_, e) => _handleFormatKey(l10n, e),
                  child: bistreColumn([
                    for (final fmt in ChatExportFormat.values) ...[
                      if (fmt.index > 0) const FolioDivider(),
                      _formatRow(context, t, l10n, fmt, touchRow),
                    ],
                  ]),
                ),
              ),
            ], 6),
            _sec(l10n.t(L10nKey.chatExportBranchScope), [
              BistreSegmentedControl<String>(
                expand: true,
                semanticsLabel: l10n.t(L10nKey.chatExportBranchScope),
                selected: _branchScope,
                onSelected: (v) => _mutate(() => _branchScope = v),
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
              _groupFrame(
                t,
                bistreColumn([
                  _switchRow(
                    t,
                    'export_include_thinking',
                    l10n.t(L10nKey.chatExportIncludeThinking),
                    _includeThinking,
                    touchRow,
                    () => _mutate(() => _includeThinking = !_includeThinking),
                  ),
                  const FolioDivider(),
                  _switchRow(
                    t,
                    'export_include_tools',
                    l10n.t(L10nKey.chatExportIncludeTools),
                    _includeTools,
                    touchRow,
                    () => _mutate(() => _includeTools = !_includeTools),
                  ),
                ]),
              ),
            ], 6),
            if (_copied)
              BistreLiveStatus.announcer(
                announcement: l10n.t(L10nKey.chatActionCopied),
              ),
          ], spacing: BistreSpacing.s12),
        ),
      ),
    );
  }
}
