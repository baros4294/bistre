part of 'markdown_folio_view.dart';

class _FencedCodeCard extends StatefulWidget {
  const _FencedCodeCard({
    required this.language,
    required this.code,
    required this.onCopy,
    this.onSave,
    this.startFolded = false,
  });

  final String language;
  final String code;
  final VoidCallback onCopy;
  final void Function(String code, String language)? onSave;
  final bool startFolded;

  @override
  State<_FencedCodeCard> createState() => _FencedCodeCardState();
}

class _FencedCodeCardState extends State<_FencedCodeCard> {
  bool _copied = false;
  late bool _folded = widget.startFolded;
  bool _previewSvg = false;
  Timer? _copiedTimer;

  /// Completed chunk texts and the widgets built for them. While a fence streams, only the
  /// growing tail chunk is re-highlighted; identical widget instances let Flutter skip rebuild,
  /// layout, and (behind each `RepaintBoundary`) repaint for every finished chunk.
  final List<String> _chunkTexts = <String>[];
  final List<Widget> _chunkWidgets = <Widget>[];
  Object? _chunkStyleKey;
  int _completeChunks = 0;
  int _completeOffset = 0;
  String _completeHead = '';
  String _completeTail = '';
  int _lineCount = 1;
  int _codeVersion = 0;
  Object? _shellKey;
  Widget? _cachedShell;

  @override
  void didUpdateWidget(covariant _FencedCodeCard oldWidget) {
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

  bool _canResumeCompletePrefix(String code) {
    if (_completeChunks == 0 || code.length < _completeOffset) return false;
    if (_completeHead.isNotEmpty && !code.startsWith(_completeHead)) {
      return false;
    }
    if (_completeTail.isNotEmpty &&
        !code.startsWith(
          _completeTail,
          _completeOffset - _completeTail.length,
        )) {
      return false;
    }
    return true;
  }

  List<Widget> _codeChunks(String code, BistreThemeData theme, bool wrap) {
    final styleKey = (theme, wrap, widget.language);
    if (styleKey != _chunkStyleKey) {
      _chunkStyleKey = styleKey;
      _chunkTexts.clear();
      _chunkWidgets.clear();
      _completeChunks = 0;
      _completeOffset = 0;
      _completeHead = '';
      _completeTail = '';
    }
    int keep;
    int offset;
    if (_canResumeCompletePrefix(code)) {
      // O(1) streaming fast path: completed leading chunks are immutable while the fence grows.
      keep = _completeChunks;
      offset = _completeOffset;
    } else {
      keep = 0;
      offset = 0;
      while (keep < _completeChunks) {
        final chunk = _chunkTexts[keep];
        if (!code.startsWith(chunk, offset)) break;
        offset += chunk.length;
        keep++;
      }
    }
    _chunkTexts.removeRange(keep, _chunkTexts.length);
    _chunkWidgets.removeRange(keep, _chunkWidgets.length);
    var start = offset;
    var lines = 0;
    var totalLines = keep * kCodeChunkLines;
    for (var i = offset; i < code.length; i++) {
      if (code.codeUnitAt(i) != 0x0A) continue;
      lines++;
      if (lines == kCodeChunkLines) {
        _addChunk(code.substring(start, i + 1), theme, wrap);
        start = i + 1;
        totalLines += kCodeChunkLines;
        lines = 0;
      }
    }
    _completeChunks = _chunkTexts.length;
    _completeOffset = start;
    if (_completeOffset > 0) {
      final headLen = math.min(32, _completeOffset);
      _completeHead = code.substring(0, headLen);
      final tailLen = math.min(32, _completeOffset);
      _completeTail = code.substring(
        _completeOffset - tailLen,
        _completeOffset,
      );
    } else {
      _completeHead = '';
      _completeTail = '';
    }
    if (start < code.length) {
      final tail = code.substring(start);
      _addChunk(tail, theme, wrap);
      // Count visible non-trailing-newline lines in O(tail.length).
      var trimmedEnd = tail.length;
      while (trimmedEnd > 0 && tail.codeUnitAt(trimmedEnd - 1) <= 0x20) {
        trimmedEnd--;
      }
      if (trimmedEnd > 0) {
        var tailNewlines = 0;
        for (var i = 0; i < trimmedEnd; i++) {
          if (tail.codeUnitAt(i) == 0x0A) tailNewlines++;
        }
        totalLines += tailNewlines + 1;
      }
    }
    _lineCount = totalLines > 0 ? totalLines : 1;
    return _chunkWidgets;
  }

  void _addChunk(String text, BistreThemeData theme, bool wrap) {
    // A chunk ends with its newline; strip it from the painted text so chunk rows join exactly.
    final painted = text.endsWith('\n')
        ? text.substring(0, text.length - 1)
        : text;
    _chunkTexts.add(text);
    _chunkWidgets.add(
      RepaintBoundary(
        child: Text.rich(
          _highlightCode(painted, theme, widget.language),
          textDirection: TextDirection.ltr,
          softWrap: wrap,
        ),
      ),
    );
  }

  void _handleCopy() {
    widget.onCopy();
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
    final head = widget.code.length > 64
        ? widget.code.substring(0, 64)
        : widget.code;
    final fenceKey = Object.hash(widget.language, head);
    final wrap = CodeWrapScope.wrapFor(context, fenceKey);
    final overrides = CodeWrapScope.maybeOf(context)?.notifier;
    final chunks = _codeChunks(widget.code, theme, wrap);
    final langLabel = l10n.t(L10nKey.chatCodeHeader, <String, Object?>{
      'language': widget.language.isEmpty
          ? l10n.t(L10nKey.modeCode)
          : widget.language,
      'count': _lineCount,
    });
    final isSvg =
        widget.language.trim().toLowerCase() == 'svg' ||
        head.trimLeft().toLowerCase().startsWith('<svg');
    _codeVersion++;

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
        child: _CodeChunkColumn(),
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
              onSelected: () => widget.onSave!(widget.code, widget.language),
            ),
        ],
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: ClipRRect(
            borderRadius: BistreRadius.card,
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
                    child: ColoredBox(
                      color: headerSurface,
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
                            const Expanded(child: _CodeLangLabel()),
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
                                        widget.code,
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
                          const _CodeSvgPreview()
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
        ),
      );
    }

    return _CodeBodyScope(
      codeVersion: _codeVersion,
      langLabel: langLabel,
      chunks: chunks,
      code: widget.code,
      child: _cachedShell!,
    );
  }
}

class _CodeBodyScope extends InheritedWidget {
  const _CodeBodyScope({
    required this.codeVersion,
    required this.langLabel,
    required this.chunks,
    required this.code,
    required super.child,
  });

  final int codeVersion;
  final String langLabel;
  final List<Widget> chunks;
  final String code;

  @override
  bool updateShouldNotify(_CodeBodyScope oldWidget) =>
      codeVersion != oldWidget.codeVersion ||
      langLabel != oldWidget.langLabel ||
      !identical(chunks, oldWidget.chunks) ||
      code != oldWidget.code;

  static _CodeBodyScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_CodeBodyScope>()!;
}

class _CodeLangLabel extends StatelessWidget {
  const _CodeLangLabel();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final label = _CodeBodyScope.of(context).langLabel;
    return InkText(
      label,
      role: InkTextRole.captionMeta,
      color: theme.inkSecondary,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _CodeChunkColumn extends StatelessWidget {
  const _CodeChunkColumn();

  @override
  Widget build(BuildContext context) {
    final chunks = _CodeBodyScope.of(context).chunks;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: chunks,
    );
  }
}

class _CodeSvgPreview extends StatelessWidget {
  const _CodeSvgPreview();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final svgSource = _CodeBodyScope.of(context).code;
    return Padding(
      padding: const EdgeInsetsDirectional.all(14),
      child: SizedBox(
        height: 220,
        child: CustomPaint(
          painter: SafeSvgPreviewPainter(
            svgSource: svgSource,
            fallbackStroke: theme.inkPrimary,
            fallbackFill: theme.accentBrass,
          ),
          size: const Size(double.infinity, 220),
        ),
      ),
    );
  }
}

/// Lines per independently built, laid-out, and painted code-fence chunk (Spec 08). While a fence
/// streams, only the growing tail chunk is re-shaped each frame, so this bounds per-frame text
/// layout: 8 lines cut it from ~4.0 to ~0.85 ms per slow frame in the profile trace (Spec 11).
const int kCodeChunkLines = 8;

TextSpan _highlightCode(
  String source,
  BistreThemeData theme,
  String language,
) => highlightCodeSpans(source, theme, language: language);
