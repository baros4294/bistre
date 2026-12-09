part of 'markdown_folio_view.dart';

class _GfmTableCard extends StatefulWidget {
  const _GfmTableCard({
    required this.headers,
    required this.alignments,
    required this.rows,
    required this.rawMarkdown,
    required this.onCopy,
  });

  final List<String> headers;
  final List<TextAlign> alignments;
  final List<List<String>> rows;
  final String rawMarkdown;
  final ValueChanged<String> onCopy;

  @override
  State<_GfmTableCard> createState() => _GfmTableCardState();
}

class _GfmTableCardState extends State<_GfmTableCard> {
  String _copiedMode = '';
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  String _buildCsv() {
    String escape(String raw) {
      final cell = markdownToPlainText(raw);
      if (cell.contains(',') || cell.contains('"') || cell.contains('\n')) {
        return '"${cell.replaceAll('"', '""')}"';
      }
      return cell;
    }

    final buf = StringBuffer()..writeln(widget.headers.map(escape).join(','));
    for (final row in widget.rows) {
      buf.writeln(row.map(escape).join(','));
    }
    return buf.toString().trimRight();
  }

  void _copy(String mode, String text) {
    widget.onCopy(text);
    setState(() => _copiedMode = mode);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedMode = '');
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final colCount = widget.headers.length;
    final textScale = MediaQuery.textScalerOf(context)
        .scale(1.0)
        .clamp(1.0, 2.0);
    final maxCellWidth = 300.0 * textScale;

    // The card is as wide as its table (up to the column), so a narrow table has no
    // empty band beside it; a wide one fills the column and scrolls.
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: IntrinsicWidth(child: _card(theme, l10n, colCount, maxCellWidth)),
    );
  }

  Widget _card(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int colCount,
    double maxCellWidth,
  ) {
    final headerStyle = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final cellStyle = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.isDark ? theme.bgCanvas : theme.bgElevated,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: theme.borderHairline),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SelectionContainer.disabled(
              child: ColoredBox(
                color: theme.bgSurface,
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 8, 5),
                  child: Row(
                    children: [
                      BistreIcon(
                        BistreUiIcon.tableGrid,
                        size: 13,
                        color: theme.accentBrass,
                      ),
                      const Spacer(),
                      BistreIconButton(
                        icon: _copiedMode == 'csv'
                            ? BistreUiIcon.check
                            : BistreUiIcon.exportIcon,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: _copiedMode == 'csv'
                            ? l10n.t(L10nKey.chatActionCopied)
                            : l10n.t(L10nKey.chatTableCopyCsv),
                        onPressed: () => _copy('csv', _buildCsv()),
                      ),
                      BistreIconButton(
                        icon: _copiedMode == 'md'
                            ? BistreUiIcon.check
                            : BistreUiIcon.copy,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: _copiedMode == 'md'
                            ? l10n.t(L10nKey.chatActionCopied)
                            : l10n.t(L10nKey.chatTableCopyMd),
                        onPressed: () => _copy('md', widget.rawMarkdown),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const FolioDivider(),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Table(
                defaultColumnWidth: const IntrinsicColumnWidth(),
                border: TableBorder.symmetric(
                  inside: BorderSide(
                    color: theme.borderHairline.withValues(alpha: 0.65),
                  ),
                ),
                children: [
                  TableRow(
                    decoration: BoxDecoration(
                      color: theme.bgSurface.withValues(alpha: 0.60),
                    ),
                    children: [
                      for (var c = 0; c < colCount; c++)
                        Padding(
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: maxCellWidth),
                            child: _InlineRichText(
                              text: widget.headers[c],
                              baseStyle: headerStyle,
                              textAlign: c < widget.alignments.length
                                  ? widget.alignments[c]
                                  : TextAlign.start,
                            ),
                          ),
                        ),
                    ],
                  ),
                  for (var r = 0; r < widget.rows.length; r++)
                    TableRow(
                      decoration: r.isOdd
                          ? BoxDecoration(
                              color: theme.bgSurface.withValues(alpha: 0.25),
                            )
                          : null,
                      children: [
                        for (var c = 0; c < colCount; c++)
                          Padding(
                            padding: const EdgeInsetsDirectional.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: maxCellWidth,
                              ),
                              child: _InlineRichText(
                                text: c < widget.rows[r].length
                                    ? widget.rows[r][c]
                                    : '',
                                baseStyle: cellStyle,
                                textAlign: c < widget.alignments.length
                                    ? widget.alignments[c]
                                    : TextAlign.start,
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TaskCheckbox extends StatelessWidget {
  const _TaskCheckbox({required this.checked});

  final bool checked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final side = (15.0 * iconScaleOf(context)).clamp(15.0, 22.0);
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsetsDirectional.only(top: 3, end: 8),
        child: SizedBox(
          width: side,
          height: side,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: checked ? theme.accentWax : theme.bgCanvas,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: checked ? theme.accentWax : theme.borderHairline,
                width: 1.2,
              ),
            ),
            child: checked
                ? Center(
                    child: BistreIcon(
                      BistreUiIcon.check,
                      size: side * 0.72,
                      color: theme.onAccentWax,
                    ),
                  )
                : null,
          ),
        ),
      ),
    );
  }
}

class _MdDetailsCard extends StatefulWidget {
  const _MdDetailsCard({required this.summary, required this.child});

  final String summary;
  final Widget child;

  @override
  State<_MdDetailsCard> createState() => _MdDetailsCardState();
}

class _MdDetailsCardState extends State<_MdDetailsCard> {
  bool _open = false;

  void _toggle() => setState(() => _open = !_open);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = widget.summary.isEmpty
        ? l10n.t(L10nKey.chatDetailsDefaultSummary)
        : widget.summary;

    return FolioSurface(
      padding: EdgeInsetsDirectional.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectionContainer.disabled(
            child: Semantics(
              button: true,
              expanded: _open,
              label: label,
              child: FocusableActionDetector(
                mouseCursor: SystemMouseCursors.click,
                shortcuts: const <ShortcutActivator, Intent>{
                  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                },
                actions: <Type, Action<Intent>>{
                  ActivateIntent: CallbackAction<ActivateIntent>(
                    onInvoke: (_) {
                      _toggle();
                      return null;
                    },
                  ),
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggle,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 12, 8),
                    child: Row(
                      children: [
                        BistreIcon(
                          _open
                              ? BistreUiIcon.chevronDown
                              : BistreUiIcon.chevronEnd,
                          size: 13,
                          color: theme.inkSecondary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _InlineRichText(
                            text: label,
                            baseStyle: BistreTypography.labelStrong(
                              theme.inkPrimary,
                              config: theme.typography,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          DisclosureReveal(
            open: _open,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const FolioDivider(),
                Padding(
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s12),
                  child: widget.child,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineRichText extends StatefulWidget {
  const _InlineRichText({
    required this.text,
    required this.baseStyle,
    this.textAlign = TextAlign.start,
  });

  final String text;
  final TextStyle baseStyle;
  final TextAlign textAlign;

  @override
  State<_InlineRichText> createState() => _InlineRichTextState();
}

class _InlineRichTextState extends State<_InlineRichText> {
  final List<TapGestureRecognizer> _linkRecognizers = <TapGestureRecognizer>[];
  String? _cachedPlain;
  TextSpan? _cachedSpan;
  Object? _cachedKey;

  void _disposeRecognizers() {
    for (final rec in _linkRecognizers) {
      rec.dispose();
    }
    _linkRecognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _rebuildSpans(
    BistreThemeData theme,
    bool rendersMath,
    ValueChanged<String>? onOpenLink,
    Map<String, MdLinkDef> refs,
    bool isRtl,
  ) {
    _disposeRecognizers();
    final nodes = parseMarkdownInlines(
      widget.text,
      refs: refs,
      renderMath: rendersMath,
    );
    if (nodes.isEmpty) {
      _cachedPlain = '';
      _cachedSpan = null;
      return;
    }
    if (nodes.length == 1 && nodes.first is MdText) {
      _cachedPlain = (nodes.first as MdText).text;
      _cachedSpan = null;
      return;
    }
    _cachedPlain = null;
    final children = _renderInlineNodes(
      nodes,
      widget.baseStyle,
      theme,
      rendersMath,
      onOpenLink,
      isRtl,
      null,
    );
    _cachedSpan = TextSpan(style: widget.baseStyle, children: children);
  }

  List<InlineSpan> _renderInlineNodes(
    List<MdInline> nodes,
    TextStyle currentStyle,
    BistreThemeData theme,
    bool rendersMath,
    ValueChanged<String>? onOpenLink,
    bool isRtl,
    TapGestureRecognizer? linkRecognizer,
  ) {
    final spans = <InlineSpan>[];
    for (final node in nodes) {
      switch (node) {
        case MdText(:final text):
          spans.add(
            TextSpan(
              text: text,
              style: currentStyle,
              recognizer: linkRecognizer,
              mouseCursor: linkRecognizer != null
                  ? SystemMouseCursors.click
                  : null,
            ),
          );
        case MdLineBreak():
          spans.add(TextSpan(text: '\n', style: currentStyle));
        case MdCodeSpan(:final code):
          final inlineCodeSize = (theme.typography.baseFontSizePx - 1.5).clamp(
            11.0,
            22.0,
          );
          // Wrap inline code in LRI/PDI Unicode isolates inside RTL paragraphs so
          // punctuation in identifiers or flags never visually reorders.
          final isolated = isRtl ? '\u2066$code\u2069' : code;
          spans.add(
            TextSpan(
              text: isolated,
              recognizer: linkRecognizer,
              mouseCursor: linkRecognizer != null
                  ? SystemMouseCursors.click
                  : null,
              style:
                  BistreTypography.codeBlock(
                    theme.accentBrass,
                    config: theme.typography,
                  ).copyWith(
                    backgroundColor: theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.65 : 0.90,
                    ),
                    fontSize: inlineCodeSize,
                    fontStyle: FontStyle.normal,
                    fontWeight: currentStyle.fontWeight,
                    decoration: currentStyle.decoration,
                    decorationColor: currentStyle.decorationColor,
                  ),
            ),
          );
        case MdStrong(:final children):
          final nextStyle = currentStyle.copyWith(fontWeight: FontWeight.w600);
          spans.addAll(
            _renderInlineNodes(
              children,
              nextStyle,
              theme,
              rendersMath,
              onOpenLink,
              isRtl,
              linkRecognizer,
            ),
          );
        case MdEmphasis(:final children):
          final nextStyle = currentStyle.copyWith(fontStyle: FontStyle.italic);
          spans.addAll(
            _renderInlineNodes(
              children,
              nextStyle,
              theme,
              rendersMath,
              onOpenLink,
              isRtl,
              linkRecognizer,
            ),
          );
        case MdStrikethrough(:final children):
          final nextStyle = currentStyle.copyWith(
            decoration: TextDecoration.lineThrough,
          );
          spans.addAll(
            _renderInlineNodes(
              children,
              nextStyle,
              theme,
              rendersMath,
              onOpenLink,
              isRtl,
              linkRecognizer,
            ),
          );
        case MdLink(:final children, :final url, :final raw):
          final safeUrl = BistreDesktopHost.webLink(url);
          if (safeUrl != null) {
            final rec = TapGestureRecognizer()
              ..onTap = () {
                if (onOpenLink != null) {
                  onOpenLink(safeUrl);
                } else {
                  unawaited(BistreDesktopHost.openWebLink(safeUrl));
                }
              };
            _linkRecognizers.add(rec);
            final linkStyle = currentStyle.copyWith(
              color: theme.accentBrass,
              decoration: TextDecoration.underline,
              decorationColor: theme.accentBrass,
            );
            spans.addAll(
              _renderInlineNodes(
                children,
                linkStyle,
                theme,
                rendersMath,
                onOpenLink,
                isRtl,
                rec,
              ),
            );
          } else {
            spans.add(TextSpan(text: raw, style: currentStyle));
          }
        case MdImage(:final alt, :final url):
          // Never auto-fetch remote images (zero telemetry); render alt text as a safe link.
          final label = alt.trim().isEmpty ? url : alt.trim();
          final safeUrl = BistreDesktopHost.webLink(url);
          if (safeUrl != null) {
            final rec = TapGestureRecognizer()
              ..onTap = () {
                if (onOpenLink != null) {
                  onOpenLink(safeUrl);
                } else {
                  unawaited(BistreDesktopHost.openWebLink(safeUrl));
                }
              };
            _linkRecognizers.add(rec);
            spans.add(
              TextSpan(
                text: label,
                recognizer: rec,
                mouseCursor: SystemMouseCursors.click,
                style: currentStyle.copyWith(
                  color: theme.accentBrass,
                  decoration: TextDecoration.underline,
                  decorationColor: theme.accentBrass,
                ),
              ),
            );
          } else {
            spans.add(TextSpan(text: label, style: currentStyle));
          }
        case MdInlineMath(:final latex, :final raw):
          if (rendersMath) {
            final rendered = MathFolioView.renderInlineUnicode(latex);
            final isolated = isRtl ? '\u2066$rendered\u2069' : rendered;
            spans.add(
              TextSpan(
                text: isolated,
                recognizer: linkRecognizer,
                style: currentStyle.copyWith(
                  fontFamily: MathFontGate.family,
                  color: linkRecognizer != null
                      ? theme.accentBrass
                      : theme.inkPrimary,
                ),
              ),
            );
          } else {
            spans.add(TextSpan(text: raw, style: currentStyle));
          }
        case MdSubscript(:final text):
          final baseSz =
              currentStyle.fontSize ?? theme.typography.baseFontSizePx;
          spans.add(
            TextSpan(
              text: text,
              recognizer: linkRecognizer,
              style: currentStyle.copyWith(
                fontSize: (baseSz * 0.78).clamp(9.0, 18.0),
              ),
            ),
          );
        case MdSuperscript(:final text):
          final baseSz =
              currentStyle.fontSize ?? theme.typography.baseFontSizePx;
          spans.add(
            TextSpan(
              text: text,
              recognizer: linkRecognizer,
              style: currentStyle.copyWith(
                fontSize: (baseSz * 0.78).clamp(9.0, 18.0),
              ),
            ),
          );
      }
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rendersMath = _MdDisplay.rendersMath(context);
    final onOpenLink = _MdDisplay.linkOpener(context);
    final refs = _MdDisplay.refsOf(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final key = (
      widget.text,
      widget.baseStyle,
      rendersMath,
      onOpenLink,
      refs,
      isRtl,
      theme.accentBrass,
      theme.bgSurface,
      theme.inkPrimary,
      theme.inkSecondary,
      theme.isDark,
      theme.typography.baseFontSizePx,
      theme.typography.monoFontFamily,
    );
    if ((_cachedSpan == null && _cachedPlain == null) || _cachedKey != key) {
      _cachedKey = key;
      _rebuildSpans(theme, rendersMath, onOpenLink, refs, isRtl);
    }
    if (_cachedPlain != null) {
      return Text(
        _cachedPlain!,
        style: widget.baseStyle,
        textAlign: widget.textAlign,
      );
    }
    return Text.rich(_cachedSpan!, textAlign: widget.textAlign);
  }
}

/// Display math exactly as the model wrote it (math rendering off).
String _typedMath(String latex) => '\$\$$latex\$\$';

/// Display settings shared by every block of one [MarkdownFolioView].
class _MdDisplay extends InheritedWidget {
  const _MdDisplay({
    required this.renderMath,
    required this.refs,
    this.onOpenLink,
    required super.child,
  });

  final bool renderMath;
  final Map<String, MdLinkDef> refs;
  final ValueChanged<String>? onOpenLink;

  static bool rendersMath(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MdDisplay>()?.renderMath ??
      true;

  static ValueChanged<String>? linkOpener(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MdDisplay>()?.onOpenLink;

  static Map<String, MdLinkDef> refsOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MdDisplay>()?.refs ??
      const <String, MdLinkDef>{};

  @override
  bool updateShouldNotify(_MdDisplay oldWidget) =>
      renderMath != oldWidget.renderMath ||
      onOpenLink != oldWidget.onOpenLink ||
      !identical(refs, oldWidget.refs);
}
