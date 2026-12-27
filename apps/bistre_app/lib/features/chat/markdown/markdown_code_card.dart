import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/disclosure_reveal.dart';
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

  final String language, code;
  final String? sourceBuffer;
  final LiveTextRope? sourceRope;
  final int codeStart, codeEnd;
  final VoidCallback? onCopy;
  final ValueChanged<String>? onCopyCode;
  final void Function(String code, String language)? onSave;
  final bool startFolded, isOpen;

  @override
  State<FencedCodeCard> createState() => _FencedCodeCardState();
}

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  String copiedTag = '';
  Timer? _copiedFeedbackTimer;

  bool get copiedFeedback => copiedTag.isNotEmpty;

  void flashCopied([String tag = '1']) {
    setState(() => copiedTag = tag);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedTag = '');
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
  child: bistrePanel(
    theme.isDark ? theme.bgCanvas : theme.bgElevated,
    radius: BistreRadius.card,
    border: theme.borderHairline,
    child: bistreColumn(children, max: true),
  ),
);

class _FencedCodeCardState extends State<FencedCodeCard> {
  late bool _folded = widget.startFolded;
  late bool _everFolded = widget.startFolded;
  bool _previewSvg = false;

  final CodeChunkController _chunks = CodeChunkController();
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  Object? _shellKey;
  Widget? _cachedShell;
  int _fenceKey = 0;
  (LiveTextRope, int, String, int, bool)? _cachedRopeHead;

  void _toggleFolded() => setState(() {
    _folded = !_folded;
    _everFolded = true;
  });

  @override
  void didUpdateWidget(covariant FencedCodeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The fold setting changed while this block is on screen: apply it now.
    if (oldWidget.startFolded != widget.startFolded) {
      _folded = widget.startFolded;
      if (_folded) _everFolded = true;
    }
  }

  String get _resolvedCode => widget.sourceRope != null
      ? widget.sourceRope!.sliceRange(widget.codeStart, widget.codeEnd)
      : (widget.sourceBuffer != null
            ? widget.sourceBuffer!.substring(widget.codeStart, widget.codeEnd)
            : widget.code);

  void _handleCopy() => widget.onCopyCode != null
      ? widget.onCopyCode!(_resolvedCode)
      : widget.onCopy?.call();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rope = widget.sourceRope;
    final int fenceKey;
    final bool wrap, isSvg;
    final wrapScope = CodeWrapScope.maybeOf(context);
    final overrides = wrapScope?.notifier;
    (int, bool) metaForHead(String head) => (
      Object.hash(widget.language, head),
      widget.language.trim().toLowerCase() == 'svg' ||
          head.trimLeft().toLowerCase().startsWith('<svg'),
    );
    if (rope != null) {
      final base = widget.codeStart, end = widget.codeEnd;
      final cached = _cachedRopeHead;
      if (cached != null &&
          rope.sameSource(cached.$1) &&
          cached.$2 == base &&
          cached.$3 == widget.language) {
        (fenceKey, isSvg) = (cached.$4, cached.$5);
      } else {
        (fenceKey, isSvg) = metaForHead(
          rope.sliceRange(base, math.min(end, base + 64)),
        );
        if (end - base >= 64) {
          _cachedRopeHead = (rope, base, widget.language, fenceKey, isSvg);
        }
      }
      wrap =
          overrides?.overrideFor(fenceKey) ?? wrapScope?.wrapByDefault ?? false;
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
      (fenceKey, isSvg) = metaForHead(
        buf.substring(base, math.min(end, base + 64)),
      );
      wrap =
          overrides?.overrideFor(fenceKey) ?? wrapScope?.wrapByDefault ?? false;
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

    _fenceKey = fenceKey;
    final shellKey = (
      theme,
      l10n.currentCatalog,
      wrap,
      _folded,
      _everFolded,
      isSvg,
      _previewSvg,
      overrides,
      widget.onSave != null,
    );
    if (_cachedShell == null || _shellKey != shellKey) {
      _shellKey = shellKey;
      final codeSurface = theme.codeCardSurface;
      final headerSurface = theme.bgSurface.withValues(
        alpha: theme.isDark ? 0.72 : 0.85,
      );
      const codePad = EdgeInsetsDirectional.fromSTEB(16, 14, 24, 14);
      // Chunk rows paint without their newline; copying puts it back.
      const codeText = CodeChunkColumn();
      // Source code is always left-to-right even inside RTL Arabic conversations.
      // Right-click menu exposes the same actions as the code card header.
      // Caching the shell behind `_CodeBodyScope` lets streaming deltas jump straight to the
      // line-count label and tail chunk without rebuilding menus, buttons, disclosures, or scrollables.
      _cachedShell = ContextMenuRegion(
        entriesBuilder: () => [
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
              onSelected: () => overrides.set(_fenceKey, !wrap),
            ),
          ContextMenuEntry(
            label: _folded
                ? l10n.t(L10nKey.chatCodeUnfold)
                : l10n.t(L10nKey.chatCodeFold),
            icon: _folded ? BistreUiIcon.chevronDown : BistreUiIcon.chevronUp,
            onSelected: _toggleFolded,
          ),
          if (widget.onSave != null)
            ContextMenuEntry(
              label: l10n.t(L10nKey.chatCodeSave),
              icon: BistreUiIcon.download,
              onSelected: () => widget.onSave!(_resolvedCode, widget.language),
            ),
        ],
        child: bistrePanel(
          codeSurface,
          radius: BistreRadius.surface,
          border: theme.borderHairline,
          child: bistreColumn([
            SelectionContainer.disabled(
              child: bistrePanel(
                headerSurface,
                radius: _folded
                    ? BistreRadius.surface
                    : BorderRadius.vertical(top: BistreRadius.surface.topLeft),
                padding: const EdgeInsetsDirectional.fromSTEB(14, 6, 8, 6),
                child: bistreRow([
                  const BistreIcon.accent(BistreUiIcon.code, size: 13),
                  const SizedBox(width: 7),
                  const RepaintBoundary(child: CodeLangLabel()).exp,
                  RepaintBoundary(
                    child: bistreRow([
                      if (isSvg) ...[
                        InkChip(
                          label: _previewSvg
                              ? l10n.t(L10nKey.chatSvgSource)
                              : l10n.t(L10nKey.chatSvgPreview),
                          tooltip: _previewSvg
                              ? l10n.t(L10nKey.chatSvgSourceHint)
                              : l10n.t(L10nKey.chatSvgPreviewHint),
                          selected: _previewSvg,
                          onSelected: () =>
                              setState(() => _previewSvg = !_previewSvg),
                        ),
                        const SizedBox(width: 4),
                      ],
                      if (overrides != null)
                        BistreIconButton(
                          icon: BistreUiIcon.wrap,
                          size: 13,
                          dimension: 26,
                          active: wrap,
                          deferChrome: true,
                          semanticsLabel: wrap
                              ? l10n.t(L10nKey.chatCodeNoWrap)
                              : l10n.t(L10nKey.chatCodeWrap),
                          onPressed: () => overrides.set(_fenceKey, !wrap),
                        ),
                      BistreIconButton(
                        icon: _folded
                            ? BistreUiIcon.chevronDown
                            : BistreUiIcon.chevronUp,
                        size: 13,
                        dimension: 26,
                        expanded: !_folded,
                        deferChrome: true,
                        semanticsLabel: _folded
                            ? l10n.t(L10nKey.chatCodeUnfold)
                            : l10n.t(L10nKey.chatCodeFold),
                        onPressed: _toggleFolded,
                      ),
                      if (widget.onSave != null)
                        BistreIconButton(
                          icon: BistreUiIcon.download,
                          size: 13,
                          dimension: 26,
                          deferChrome: true,
                          semanticsLabel: l10n.t(L10nKey.chatCodeSave),
                          onPressed: () =>
                              widget.onSave!(_resolvedCode, widget.language),
                        ),
                      BistreCopyIconButton(
                        dimension: 26,
                        color: theme.inkSecondary,
                        copiedColor: theme.statusOk,
                        deferChrome: true,
                        semanticsLabel: l10n.t(L10nKey.chatCodeCopy),
                        copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                        onCopy: _handleCopy,
                      ),
                    ]),
                  ),
                ], max: true),
              ),
            ),
            if (_everFolded)
              DisclosureReveal(
                open: !_folded,
                child: bistreColumn([
                  const FolioDivider(),
                  if (isSvg && _previewSvg)
                    const CodeSvgPreviewSlot()
                  else
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: wrap
                          ? const Padding(padding: codePad, child: codeText)
                          : FocusableHorizontalScroller(
                              fadeColor: codeSurface,
                              padding: codePad,
                              child: codeText,
                            ),
                    ),
                ]),
              )
            else
              bistreColumn([
                const FolioDivider(),
                if (isSvg && _previewSvg)
                  const CodeSvgPreviewSlot()
                else
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: wrap
                        ? const Padding(padding: codePad, child: codeText)
                        : FocusableHorizontalScroller(
                            fadeColor: codeSurface,
                            padding: codePad,
                            child: codeText,
                          ),
                  ),
              ]),
          ]),
        ),
      );
    }

    return CodeBodyScope(
      langLabel: langLabel,
      completedVersion: _chunks.completedVersion,
      resetVersion: _chunks.resetVersion,
      completedChunks: _chunks.completedChunks,
      tailVersion: _chunks.tailVersion,
      pendingLines: _chunks.pendingLines,
      tailWidget: _chunks.tailWidget,
      activeLineVersion: _chunks.activeLineVersion,
      activeLineWidget: _chunks.activeLineWidget,
      svgCode: isSvg && _previewSvg ? _resolvedCode : '',
      child: _cachedShell!,
    );
  }
}
