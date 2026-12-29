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

part 'thread_export_sheet_parts.dart';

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
      footer: _buildExportFooter(
        theme: t,
        l10n: l10n,
        copied: _copied,
        copying: _copying,
        onClose: widget.onClose,
        onCopy: () => unawaited(_copyExport()),
        onConfirm: () => _confirmExport(l10n),
      ),
      child: RepaintBoundary(
        child: SingleChildScrollView(
          child: bistreColumn([
            _ThreadExportMetadataStrip(
              controller: widget.controller,
              theme: t,
              l10n: l10n,
              format: _format,
              branchScope: _branchScope,
              includeThinking: _includeThinking,
              includeTools: _includeTools,
              copied: _copied,
            ),
            _buildExportSection(l10n.t(L10nKey.chatExportFormat), [
              _buildExportGroupFrame(
                t,
                Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: (_, e) => _handleFormatKey(l10n, e),
                  child: bistreColumn([
                    for (final fmt in ChatExportFormat.values) ...[
                      if (fmt.index > 0) const FolioDivider(),
                      _ThreadExportFormatRow(
                        theme: t,
                        l10n: l10n,
                        format: fmt,
                        selected: _format == fmt,
                        touchRow: touchRow,
                        focusNode: _formatFocusNodes[fmt.index],
                        onSelect: () => _selectFormat(fmt),
                      ),
                    ],
                  ]),
                ),
              ),
            ], 6),
            _buildExportSection(l10n.t(L10nKey.chatExportBranchScope), [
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
            _buildExportSection(l10n.t(L10nKey.chatExportContent), [
              _buildExportGroupFrame(
                t,
                bistreColumn([
                  _ThreadExportSwitchRow(
                    theme: t,
                    keyName: 'export_include_thinking',
                    label: l10n.t(L10nKey.chatExportIncludeThinking),
                    value: _includeThinking,
                    touchRow: touchRow,
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                    onToggle: () =>
                        _mutate(() => _includeThinking = !_includeThinking),
                  ),
                  const FolioDivider(),
                  _ThreadExportSwitchRow(
                    theme: t,
                    keyName: 'export_include_tools',
                    label: l10n.t(L10nKey.chatExportIncludeTools),
                    value: _includeTools,
                    touchRow: touchRow,
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                    onToggle: () =>
                        _mutate(() => _includeTools = !_includeTools),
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
