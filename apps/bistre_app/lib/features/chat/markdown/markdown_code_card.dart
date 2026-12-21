import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_chunk_controller.dart';
import 'code_wrap_scope.dart';

export 'code_wrap_scope.dart' show kCodeChunkLines;

class FencedCodeCard extends StatefulWidget {
  const FencedCodeCard({
    super.key,
    required this.language,
    required this.code,
    this.sourceBuffer,
    this.sourceRope,
    this.codeStart = 0,
    this.codeEnd = 0,
    this.onCopy,
    this.onCopyCode,
    this.onSave,
    this.startFolded = false,
    this.isOpen = false,
  }) : assert(onCopy != null || onCopyCode != null);

  final String language;
  final String code;
  final String? sourceBuffer;
  final LiveTextRope? sourceRope;
  final int codeStart;
  final int codeEnd;
  final VoidCallback? onCopy;
  final ValueChanged<String>? onCopyCode;
  final void Function(String code, String language)? onSave;
  final bool startFolded;
  final bool isOpen;

  @override
  State<FencedCodeCard> createState() => _FencedCodeCardState();
}

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  bool copiedFeedback = false;
  Timer? _copiedFeedbackTimer;

  void flashCopied() {
    setState(() => copiedFeedback = true);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedFeedback = false);
    });
  }

  @override
  void dispose() {
    _copiedFeedbackTimer?.cancel();
    super.dispose();
  }
}

/// Framed rounded card shared by markdown tables and Mermaid diagrams.
Widget buildMarkdownCardFrame(
  BistreThemeData theme, {
  required List<Widget> children,
}) => ClipRRect(
  borderRadius: BistreRadius.card,
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: theme.isDark ? theme.bgCanvas : theme.bgElevated,
      borderRadius: BistreRadius.card,
      border: Border.all(color: theme.borderHairline),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  ),
);

class _FencedCodeCardState extends State<FencedCodeCard>
    with CopiedFeedbackMixin {
  late bool _folded = widget.startFolded;
  bool _previewSvg = false;
  final ScrollController _hScrollCtrl = ScrollController();

  final CodeChunkController _chunks = CodeChunkController();
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  Object? _shellKey;
  Widget? _cachedShell;

  @override
  void didUpdateWidget(covariant FencedCodeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The fold setting changed while this block is on screen: apply it now.
    if (oldWidget.startFolded != widget.startFolded) {
      _folded = widget.startFolded;
    }
  }

  @override
  void dispose() {
    _hScrollCtrl.dispose();
    super.dispose();
  }

  String get _resolvedCode => widget.sourceRope != null
      ? widget.sourceRope!.sliceRange(widget.codeStart, widget.codeEnd)
      : (widget.sourceBuffer != null
            ? widget.sourceBuffer!.substring(widget.codeStart, widget.codeEnd)
            : widget.code);

  void _handleCopy() {
    if (widget.onCopyCode != null) {
      widget.onCopyCode!(_resolvedCode);
    } else {
      widget.onCopy?.call();
    }
    flashCopied();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rope = widget.sourceRope;
    final String head;
    final int fenceKey;
    final bool wrap;
    final overrides = CodeWrapScope.maybeOf(context)?.notifier;
    if (rope != null) {
      final base = widget.codeStart;
      final end = widget.codeEnd;
      head = rope.sliceRange(base, math.min(end, base + 64));
      fenceKey = Object.hash(widget.language, head);
      wrap = CodeWrapScope.wrapFor(context, fenceKey);
      _chunks.syncFromRope(
        rope,
        base,
        end,
        theme,
        wrap,
        language: widget.language,
        isOpen: widget.isOpen,
      );
    } else {
      final buf = widget.sourceBuffer ?? widget.code;
      final base = widget.sourceBuffer != null ? widget.codeStart : 0;
      final end = widget.sourceBuffer != null ? widget.codeEnd : buf.length;
      head = end - base > 64
          ? buf.substring(base, base + 64)
          : buf.substring(base, end);
      fenceKey = Object.hash(widget.language, head);
      wrap = CodeWrapScope.wrapFor(context, fenceKey);
      _chunks.syncFromString(
        buf,
        base,
        end,
        theme,
        wrap,
        language: widget.language,
        isOpen: widget.isOpen,
      );
    }
    final langLabel = _langLabelCache.resolve(
      l10n,
      language: widget.language,
      lineCount: _chunks.lineCount,
      isOpen: widget.isOpen,
      isRtl: Directionality.of(context) == TextDirection.rtl,
    );
    final isSvg =
        widget.language.trim().toLowerCase() == 'svg' ||
        head.trimLeft().toLowerCase().startsWith('<svg');

    final shellKey = (
      theme,
      l10n.currentCatalog,
      wrap,
      _folded,
      copiedFeedback,
      isSvg,
      _previewSvg,
      overrides,
      widget.onSave != null,
      fenceKey,
    );
    if (_cachedShell == null || _shellKey != shellKey) {
      _shellKey = shellKey;
      final codeSurface = theme.codeCardSurface;
      final headerSurface = theme.bgSurface;
      const codePad = EdgeInsetsDirectional.fromSTEB(14, 12, 18, 12);
      // Chunk rows paint without their newline; copying puts it back.
      const codeText = CodeChunkColumn();
      // Source code is always left-to-right even inside RTL Arabic conversations.
      // Right-click menu exposes the same actions as the code card header.
      // Caching the shell behind `_CodeBodyScope` lets streaming deltas jump straight to the
      // line-count label and tail chunk without rebuilding menus, buttons, disclosures, or scrollables.
      _cachedShell = ContextMenuRegion(
        entries: <ContextMenuEntry>[
          ContextMenuEntry(
            label: l10n.t(L10nKey.chatCodeCopy),
            icon: BistreUiIcon.copy,
            onSelected: _handleCopy,
          ),
          if (overrides != null)
            ContextMenuEntry(
              label: wrap
                  ? l10n.t(L10nKey.chatCodeNoWrap)
                  : l10n.t(L10nKey.chatCodeWrap),
              icon: BistreUiIcon.wrap,
              onSelected: () => overrides.set(fenceKey, !wrap),
            ),
          ContextMenuEntry(
            label: _folded
                ? l10n.t(L10nKey.chatCodeUnfold)
                : l10n.t(L10nKey.chatCodeFold),
            icon: _folded ? BistreUiIcon.chevronDown : BistreUiIcon.chevronUp,
            onSelected: () => setState(() => _folded = !_folded),
          ),
          if (widget.onSave != null)
            ContextMenuEntry(
              label: l10n.t(L10nKey.chatCodeSave),
              icon: BistreUiIcon.download,
              onSelected: () => widget.onSave!(_resolvedCode, widget.language),
            ),
        ],
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: codeSurface,
            borderRadius: BistreRadius.card,
            border: Border.all(color: theme.borderHairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectionContainer.disabled(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: headerSurface,
                    borderRadius: _folded
                        ? BistreRadius.card
                        : BorderRadius.vertical(top: BistreRadius.card.topLeft),
                  ),
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 8, 5),
                    child: Row(
                      children: [
                        const BistreIcon.accent(BistreUiIcon.code, size: 13),
                        const SizedBox(width: 7),
                        const Expanded(
                          child: RepaintBoundary(child: CodeLangLabel()),
                        ),
                        RepaintBoundary(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isSvg) ...[
                                InkChip(
                                  label: _previewSvg
                                      ? l10n.t(L10nKey.chatSvgSource)
                                      : l10n.t(L10nKey.chatSvgPreview),
                                  selected: _previewSvg,
                                  onSelected: () => setState(
                                    () => _previewSvg = !_previewSvg,
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              if (overrides != null)
                                BistreIconButton(
                                  icon: BistreUiIcon.wrap,
                                  size: 13,
                                  dimension: 26,
                                  active: wrap,
                                  semanticsLabel: wrap
                                      ? l10n.t(L10nKey.chatCodeNoWrap)
                                      : l10n.t(L10nKey.chatCodeWrap),
                                  onPressed: () =>
                                      overrides.set(fenceKey, !wrap),
                                ),
                              BistreIconButton(
                                icon: _folded
                                    ? BistreUiIcon.chevronDown
                                    : BistreUiIcon.chevronUp,
                                size: 13,
                                dimension: 26,
                                expanded: !_folded,
                                semanticsLabel: _folded
                                    ? l10n.t(L10nKey.chatCodeUnfold)
                                    : l10n.t(L10nKey.chatCodeFold),
                                onPressed: () =>
                                    setState(() => _folded = !_folded),
                              ),
                              if (widget.onSave != null)
                                BistreIconButton(
                                  icon: BistreUiIcon.download,
                                  size: 13,
                                  dimension: 26,
                                  semanticsLabel: l10n.t(L10nKey.chatCodeSave),
                                  onPressed: () => widget.onSave!(
                                    _resolvedCode,
                                    widget.language,
                                  ),
                                ),
                              BistreIconButton(
                                icon: copiedFeedback
                                    ? BistreUiIcon.check
                                    : BistreUiIcon.copy,
                                size: 13,
                                dimension: 26,
                                color: copiedFeedback
                                    ? theme.statusOk
                                    : theme.inkSecondary,
                                semanticsLabel: copiedFeedback
                                    ? l10n.t(L10nKey.chatActionCopied)
                                    : l10n.t(L10nKey.chatCodeCopy),
                                onPressed: _handleCopy,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              DisclosureReveal(
                open: !_folded,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const FolioDivider(),
                    if (isSvg && _previewSvg)
                      const CodeSvgPreviewSlot()
                    else
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: wrap
                            ? const Padding(padding: codePad, child: codeText)
                            : ScrollEdgeFade(
                                axis: Axis.horizontal,
                                fadeColor: codeSurface,
                                child: RawScrollbar(
                                  controller: _hScrollCtrl,
                                  thumbColor: theme.inkMuted.withValues(
                                    alpha: 0.28,
                                  ),
                                  radius: const Radius.circular(999),
                                  thickness: 4,
                                  scrollbarOrientation:
                                      ScrollbarOrientation.bottom,
                                  child: FocusableHorizontalScroller(
                                    controller: _hScrollCtrl,
                                    padding: codePad,
                                    child: codeText,
                                  ),
                                ),
                              ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return CodeBodyScope(
      langLabel: langLabel,
      completedVersion: _chunks.completedVersion,
      completedChunks: _chunks.completedChunks,
      tailVersion: _chunks.tailVersion,
      tailWidget: _chunks.tailWidget,
      svgCode: isSvg && _previewSvg ? _resolvedCode : '',
      child: _cachedShell!,
    );
  }
}
