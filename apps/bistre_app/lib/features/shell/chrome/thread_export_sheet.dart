import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart'
    show editorialActiveRailDecoration;
import '../controller/folio_controller.dart';
import 'chat_header_actions.dart' show ChatExportFormat;

/// Editorial modal sheet (centered dialog on desktop, [BistreBottomSheet] on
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
  late final List<FocusNode> _formatFocusNodes = List<FocusNode>.generate(
    ChatExportFormat.values.length,
    (i) => FocusNode(
      debugLabel: 'export_format_${ChatExportFormat.values[i].name}',
    ),
  );

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    for (final node in _formatFocusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _selectFormat(ChatExportFormat fmt, {bool focusRow = false}) {
    if (_format != fmt || _copied) {
      setState(() {
        _format = fmt;
        _copied = false;
      });
    }
    if (focusRow) {
      _formatFocusNodes[fmt.index].requestFocus();
    }
  }

  void _stepFormat(int delta) {
    const formats = ChatExportFormat.values;
    final next = (_format.index + delta) % formats.length;
    _selectFormat(
      formats[next < 0 ? next + formats.length : next],
      focusRow: true,
    );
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
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _stepFormat(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _stepFormat(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      _confirmExport(l10n);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Iterable<EngineNode> _scopedNodes() {
    if (_branchScope == 'all_branches') {
      final all = widget.controller.threadStore.unfoldedNodesById.values;
      if (all.isNotEmpty) return all;
    }
    return widget.controller.visibleBranchNodes;
  }

  ({int messages, int words, DateTime timestamp}) _computeStats() {
    final nodes = _scopedNodes();
    var words = 0;
    var latestMs = 0;
    for (final n in nodes) {
      final trimmed = n.content.trim();
      if (trimmed.isNotEmpty) {
        words += trimmed.split(RegExp(r'\s+')).length;
      }
      if (n.createdAtMs > latestMs) latestMs = n.createdAtMs;
    }
    final fallbackMs = widget.controller.activeThread?.updatedAtMs ?? 0;
    final effectiveMs = latestMs > fallbackMs ? latestMs : fallbackMs;
    final timestamp = effectiveMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(effectiveMs)
        : DateTime.now();
    return (messages: nodes.length, words: words, timestamp: timestamp);
  }

  Future<void> _copyExport(BistreLocalizationController l10n) async {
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
    if (content != null) {
      await transfer.copyExportedThreadToClipboard(content, _format.name);
      if (!mounted) return;
      _copiedResetTimer?.cancel();
      setState(() {
        _copying = false;
        _copied = true;
      });
      _copiedResetTimer = Timer(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copied = false);
      });
    } else {
      setState(() => _copying = false);
    }
  }

  Widget _metadataStrip(BistreThemeData t, BistreLocalizationController l10n) {
    final stats = _computeStats();
    final filename = defaultExportFileName(
      widget.controller.activeThread?.title,
      _format.name,
    );
    final scopeLabel = l10n.t(
      _branchScope == 'all_branches'
          ? L10nKey.chatExportScopeAll
          : L10nKey.chatExportScopeActive,
    );
    final meta = l10n.joinMeta(<String>[
      scopeLabel,
      l10n.t(L10nKey.chatContextCatMessages, {'count': stats.messages}),
      l10n.t(L10nKey.chatStatusWordCount, {'count': stats.words}),
      l10n.isolate(l10n.formatIsoDateTime(stats.timestamp)),
    ]);
    return KeyedSubtree(
      key: const ValueKey<String>('export_metadata_summary'),
      child: ColoredBox(
        color: t.recessedSurfaceOn(
          t.bgElevated,
          lightDepth: 0.028,
          darkDepth: 0.12,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: t.reducedEffects ? t.borderControl : t.accentBrass,
                width: 2,
              ),
            ),
          ),
          child: BistreSpacing.steb(12, 9, 12, 9).pad(
            bistreColumn([
              bistreRow(
                [
                  BistreIcon(_format.icon, size: 14, color: t.accentBrass),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: InkText.compact(
                      filename,
                      color: t.inkPrimary,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ),
                  ).exp,
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
              InkText.caption(
                meta,
                color: t.inkMuted,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                tabularFigures: true,
              ),
              BistreSavedHairlinePulse(
                key: const ValueKey<String>('export_copied_pulse'),
                active: _copied,
                color: t.statusOk,
                width: double.infinity,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              ),
            ], spacing: 4),
          ),
        ),
      ),
    );
  }

  Widget _formatRow(
    BuildContext context,
    BistreThemeData t,
    ChatExportFormat fmt,
    String title,
    String hint,
  ) {
    final sel = _format == fmt;
    final touchRow = isTouchPlatform || isTouchViewport(context);
    final stackHint = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    final activeColor = t.reducedEffects ? t.inkPrimary : t.accentBrass;
    final hintWidget = Directionality(
      textDirection: TextDirection.ltr,
      child: InkText.caption(
        hint,
        color: sel ? t.inkSecondary : t.inkMuted,
        singleLine: true,
        tabularFigures: true,
      ),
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
        decoration: editorialActiveRailDecoration(
          t,
          selected: sel,
          hovered: hov,
          highlighted: focused,
        ),
        child: BistreSpacing.steb(12, touchRow ? 12 : 9, 10, touchRow ? 12 : 9)
            .pad(
              bistreRow(
                [
                  BistreIcon(
                    fmt.icon,
                    size: 15,
                    color: sel ? activeColor : t.inkMuted,
                  ),
                  if (stackHint)
                    bistreColumn([
                      InkText.compact(
                        title,
                        color: sel ? activeColor : t.inkPrimary,
                        fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
                      ),
                      hintWidget,
                    ], spacing: 2).exp
                  else ...[
                    InkText.compact(
                      title,
                      color: sel ? activeColor : t.inkPrimary,
                      fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
                      singleLine: true,
                    ).exp,
                    Flexible(flex: 0, child: hintWidget),
                  ],
                  SizedBox(
                    width: 14,
                    child: sel
                        ? BistreUiIcon.check.glyph(14, activeColor)
                        : const SizedBox.shrink(),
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
    BuildContext context,
    BistreThemeData t,
    String k,
    String label,
    bool on,
    VoidCallback toggle,
  ) {
    final touchRow = isTouchPlatform || isTouchViewport(context);
    return BistreInteractive(
      key: ValueKey(k),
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
  }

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
            onPressed: _copying ? null : () => unawaited(_copyExport(l10n)),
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

  Widget _formatSection(
    BuildContext context,
    BistreThemeData t,
    BistreLocalizationController l10n,
  ) => _sec(l10n.t(L10nKey.chatExportFormat), [
    Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, e) => _handleFormatKey(l10n, e),
      child: bistreColumn([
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
    ),
  ], BistreSpacing.s4);

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    return BistreModalDialog(
      key: const ValueKey<String>('thread_export_sheet'),
      icon: BistreUiIcon.exportIcon,
      title: l10n.t(L10nKey.chatInspectorExportSection),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      showDivider: true,
      recessedHeader: true,
      maxWidth: 440,
      maxHeight: (MediaQuery.sizeOf(context).height - 48).clamp(280.0, 620.0),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'thread_export',
      footer: _buildFooter(t, l10n),
      child: SingleChildScrollView(
        child: bistreColumn([
          _metadataStrip(t, l10n),
          const FolioDivider(),
          _formatSection(context, t, l10n),
          _sec(l10n.t(L10nKey.chatExportBranchScope), [
            BistreSegmentedControl<String>(
              expand: true,
              semanticsLabel: l10n.t(L10nKey.chatExportBranchScope),
              selected: _branchScope,
              onSelected: (v) => setState(() {
                _branchScope = v;
                _copied = false;
              }),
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
            bistreColumn([
              _switchRow(
                context,
                t,
                'export_include_thinking',
                l10n.t(L10nKey.chatExportIncludeThinking),
                _includeThinking,
                () => setState(() {
                  _includeThinking = !_includeThinking;
                  _copied = false;
                }),
              ),
              const FolioDivider(),
              _switchRow(
                context,
                t,
                'export_include_tools',
                l10n.t(L10nKey.chatExportIncludeTools),
                _includeTools,
                () => setState(() {
                  _includeTools = !_includeTools;
                  _copied = false;
                }),
              ),
            ]),
          ], BistreSpacing.s4),
          if (_copied)
            BistreLiveStatus.announcer(
              announcement: l10n.t(L10nKey.chatActionCopied),
            ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
