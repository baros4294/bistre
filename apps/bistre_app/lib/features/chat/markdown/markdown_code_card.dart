import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/line_selection.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'code_syntax_highlighter.dart';
import 'code_wrap_scope.dart';

export 'code_wrap_scope.dart' show kCodeChunkLines;

class FencedCodeCard extends StatefulWidget {
  const FencedCodeCard({
    super.key,
    required this.language,
    required this.code,
    this.sourceBuffer,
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

class _FencedCodeCardState extends State<FencedCodeCard> {
  bool _copied = false;
  late bool _folded = widget.startFolded;
  bool _previewSvg = false;
  Timer? _copiedTimer;

  /// Completed chunks each behind their own `RepaintBoundary` so finished chunks keep
  /// identical widget and RenderObject identity while only the growing tail updates.
  final List<String> _completedTexts = <String>[];
  final List<Widget> _completedChunks = <Widget>[];
  Object? _chunkStyleKey;
  int _completeOffset = 0;
  String _completeHead = '';
  String _completeTail = '';
  int _lineCount = 1;
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  int _completedVersion = 0;
  int _tailVersion = 0;
  String _tailText = '';
  Widget? _tailWidget;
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
    _copiedTimer?.cancel();
    super.dispose();
  }

  String get _resolvedCode => widget.sourceBuffer != null
      ? widget.sourceBuffer!.substring(widget.codeStart, widget.codeEnd)
      : widget.code;

  bool _canResumeCompletePrefix(String buf, int base, int len) =>
      _completedChunks.isNotEmpty &&
      len >= _completeOffset &&
      (_completeHead.isEmpty || buf.startsWith(_completeHead, base)) &&
      (_completeTail.isEmpty ||
          buf.startsWith(
            _completeTail,
            base + _completeOffset - _completeTail.length,
          ));

  void _resetChunks() {
    _completedTexts.clear();
    _completedChunks.clear();
    _completeOffset = 0;
    _completeHead = '';
    _completeTail = '';
    _tailText = '';
    _tailWidget = null;
    _completedVersion++;
    _tailVersion++;
  }

  void _syncCodeChunks(
    String buf,
    int base,
    int end,
    BistreThemeData theme,
    bool wrap,
  ) {
    final len = end - base;
    final styleKey = (theme, wrap, widget.language);
    if (styleKey != _chunkStyleKey) {
      _chunkStyleKey = styleKey;
      _resetChunks();
    }
    var keep = 0;
    var offset = 0;
    if (_canResumeCompletePrefix(buf, base, len)) {
      keep = _completedChunks.length;
      offset = _completeOffset;
    } else {
      while (keep < _completedTexts.length) {
        final chunk = _completedTexts[keep];
        if (offset + chunk.length > len ||
            !buf.startsWith(chunk, base + offset)) {
          break;
        }
        offset += chunk.length;
        keep++;
      }
    }
    var completedChanged = false;
    if (keep < _completedTexts.length) {
      _completedTexts.removeRange(keep, _completedTexts.length);
      _completedChunks.removeRange(keep, _completedChunks.length);
      completedChanged = true;
    }
    var start = offset;
    var lines = 0;
    var totalLines = keep * kCodeChunkLines;
    for (var i = base + offset; i < end; i++) {
      if (buf.codeUnitAt(i) != 0x0A) continue;
      if (++lines == kCodeChunkLines) {
        final chunkText = buf.substring(base + start, i + 1);
        _completedTexts.add(chunkText);
        _completedChunks.add(
          RepaintBoundary(
            child: _buildChunkRichText(chunkText, theme, wrap, completed: true),
          ),
        );
        completedChanged = true;
        start = i + 1 - base;
        totalLines += kCodeChunkLines;
        lines = 0;
      }
    }
    if (completedChanged) _completedVersion++;
    _completeOffset = start;
    if (start > 0) {
      final sample = math.min(32, start);
      _completeHead = buf.substring(base, base + sample);
      _completeTail = buf.substring(base + start - sample, base + start);
    } else {
      _completeHead = '';
      _completeTail = '';
    }
    if (start < len) {
      final tail = buf.substring(base + start, end);
      if (tail != _tailText || _tailWidget == null) {
        _tailText = tail;
        _tailWidget = RepaintBoundary(
          child: _buildChunkRichText(
            tail,
            theme,
            wrap,
            completed: !widget.isOpen,
          ),
        );
        _tailVersion++;
      }
      totalLines += countCodeTailLines(tail);
    } else if (_tailWidget != null) {
      _tailText = '';
      _tailWidget = null;
      _tailVersion++;
    }
    _lineCount = totalLines > 0 ? totalLines : 1;
  }

  Widget _buildChunkRichText(
    String text,
    BistreThemeData theme,
    bool wrap, {
    required bool completed,
  }) {
    final painted = text.endsWith('\n')
        ? text.substring(0, text.length - 1)
        : text;
    return CodeChunkRichText(
      span: highlightCodeSpans(
        painted,
        theme,
        language: widget.language,
        cacheResult: completed,
      ),
      softWrap: wrap,
    );
  }

  void _handleCopy() {
    if (widget.onCopyCode != null) {
      widget.onCopyCode!(_resolvedCode);
    } else {
      widget.onCopy?.call();
    }
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final buf = widget.sourceBuffer ?? widget.code;
    final base = widget.sourceBuffer != null ? widget.codeStart : 0;
    final end = widget.sourceBuffer != null ? widget.codeEnd : buf.length;
    final head = end - base > 64
        ? buf.substring(base, base + 64)
        : buf.substring(base, end);
    final fenceKey = Object.hash(widget.language, head);
    final wrap = CodeWrapScope.wrapFor(context, fenceKey);
    final overrides = CodeWrapScope.maybeOf(context)?.notifier;
    _syncCodeChunks(buf, base, end, theme, wrap);
    final langLabel = _langLabelCache.resolve(
      l10n,
      language: widget.language,
      lineCount: _lineCount,
      isOpen: widget.isOpen,
    );
    final isSvg =
        widget.language.trim().toLowerCase() == 'svg' ||
        head.trimLeft().toLowerCase().startsWith('<svg');

    final shellKey = (
      theme,
      l10n.currentCatalog,
      wrap,
      _folded,
      _copied,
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
      // Chunk rows paint without their newline; copying puts it back.
      const codeText = LineSelection(
        appendOrder: true,
        child: CodeChunkColumn(),
      );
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
        child: Directionality(
          textDirection: TextDirection.ltr,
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
                          : BorderRadius.vertical(
                              top: BistreRadius.card.topLeft,
                            ),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        12,
                        5,
                        8,
                        5,
                      ),
                      child: Row(
                        children: [
                          BistreIcon(
                            BistreUiIcon.code,
                            size: 13,
                            color: theme.accentBrass,
                          ),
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
                                    semanticsLabel: l10n.t(
                                      L10nKey.chatCodeSave,
                                    ),
                                    onPressed: () => widget.onSave!(
                                      _resolvedCode,
                                      widget.language,
                                    ),
                                  ),
                                BistreIconButton(
                                  icon: _copied
                                      ? BistreUiIcon.check
                                      : BistreUiIcon.copy,
                                  size: 13,
                                  dimension: 26,
                                  color: _copied
                                      ? theme.statusOk
                                      : theme.inkSecondary,
                                  semanticsLabel: _copied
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
                      else if (wrap)
                        const Padding(
                          padding: EdgeInsetsDirectional.fromSTEB(
                            14,
                            12,
                            18,
                            12,
                          ),
                          child: codeText,
                        )
                      else
                        ScrollEdgeFade(
                          axis: Axis.horizontal,
                          fadeColor: codeSurface,
                          child: const SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            padding: EdgeInsetsDirectional.fromSTEB(
                              14,
                              12,
                              18,
                              12,
                            ),
                            child: codeText,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return CodeBodyScope(
      langLabel: langLabel,
      completedVersion: _completedVersion,
      completedChunks: _completedChunks,
      tailVersion: _tailVersion,
      tailWidget: _tailWidget,
      svgCode: isSvg && _previewSvg ? _resolvedCode : '',
      child: _cachedShell!,
    );
  }
}
