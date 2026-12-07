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

  String _buildCsv() {
    String escape(String cell) {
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
    Future<void>.delayed(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedMode = '');
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final colCount = widget.headers.length;

    // The card is as wide as its table (up to the column), so a narrow table has no
    // empty band beside it; a wide one fills the column and scrolls.
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: IntrinsicWidth(child: _card(theme, l10n, colCount)),
    );
  }

  Widget _card(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int colCount,
  ) {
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
            ColoredBox(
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
                    // Icon actions like the code card's: the names live in the hover hints
                    // and screen-reader labels, so the header never overflows (phone, 200%).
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
                          child: InkText(
                            widget.headers[c],
                            role: InkTextRole.labelStrong,
                            color: theme.inkPrimary,
                            textAlign: c < widget.alignments.length
                                ? widget.alignments[c]
                                : TextAlign.start,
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
                            child: InkText(
                              c < widget.rows[r].length
                                  ? widget.rows[r][c]
                                  : '',
                              role: InkTextRole.bodyCompact,
                              color: theme.inkPrimary,
                              textAlign: c < widget.alignments.length
                                  ? widget.alignments[c]
                                  : TextAlign.start,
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

class _InlineRichText extends StatefulWidget {
  const _InlineRichText({
    required this.text,
    required this.baseStyle,
    this.editorialDialogueStyling = false,
  });

  final String text;
  final TextStyle baseStyle;
  final bool editorialDialogueStyling;

  static final RegExp _tokenPattern = RegExp(
    r'(`[^`]+`|\\\([^\n]+?\\\)|\$[^$\n]+\$|\*\*[^*]+\*\*|~~[^~\n]+~~|\[[^\]\n]+\]\([^\s)\n]+\)|\*[^*]+\*)',
  );
  static final RegExp _dialogueTokenPattern = RegExp(
    r'(`[^`]+`|\\\([^\n]+?\\\)|\$[^$\n]+\$|\*\*[^*]+\*\*|~~[^~\n]+~~|\[[^\]\n]+\]\([^\s)\n]+\)|\*[^*]+\*|"[^"\n]+")',
  );
  static final RegExp _kLeadingCurrency = RegExp(r'^\d[\d.,]*\s');
  static final RegExp _kMathOperator = RegExp(r'[\\^_=+\-*/<>()]');
  static final RegExp _kMarkdownLink = RegExp(
    r'^\[([^\]\n]+)\]\(([^\s)\n]+)\)$',
  );

  /// Guards inline `$...$` against plain currency prices like `$10 to $20` while keeping
  /// genuine TeX math (`$x^2 + 1$`, `$\alpha$`, `$2^n$`).
  static bool _isInlineMathCandidate(String text, Match match, String raw) {
    if (!raw.startsWith(r'$') || !raw.endsWith(r'$') || raw.length < 3) {
      return false;
    }
    final inner = raw.substring(1, raw.length - 1);
    if (inner.trim().isEmpty) return false;
    if (inner.startsWith(' ') ||
        inner.endsWith(' ') ||
        inner.startsWith('\t') ||
        inner.endsWith('\t')) {
      return false;
    }
    if (match.end < text.length) {
      final next = text.codeUnitAt(match.end);
      if (next >= 0x30 && next <= 0x39) return false;
    }
    if (_kLeadingCurrency.hasMatch(inner) && !_kMathOperator.hasMatch(inner)) {
      return false;
    }
    return true;
  }

  @override
  State<_InlineRichText> createState() => _InlineRichTextState();
}

class _InlineRichTextState extends State<_InlineRichText> {
  final List<TapGestureRecognizer> _linkRecognizers = <TapGestureRecognizer>[];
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

  TextSpan _buildSpan(
    BistreThemeData theme,
    bool rendersMath,
    ValueChanged<String>? onOpenLink,
  ) {
    _disposeRecognizers();
    final text = widget.text;
    final baseStyle = widget.baseStyle;
    final editorialDialogueStyling = widget.editorialDialogueStyling;
    final spans = <InlineSpan>[];
    final pattern = editorialDialogueStyling
        ? _InlineRichText._dialogueTokenPattern
        : _InlineRichText._tokenPattern;
    var cursor = 0;

    while (cursor < text.length) {
      final match = pattern.allMatches(text, cursor).firstOrNull;
      if (match == null) {
        spans.add(TextSpan(text: cursor == 0 ? text : text.substring(cursor)));
        break;
      }
      final start = match.start;
      final end = match.end;
      if (start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, start)));
      }
      final raw = match.group(0)!;
      if (raw.startsWith('`') && raw.endsWith('`') && raw.length >= 2) {
        final inlineCodeSize = (theme.typography.baseFontSizePx - 2.0).clamp(
          11.0,
          22.0,
        );
        spans.add(
          TextSpan(
            text: raw.substring(1, raw.length - 1),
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
                ),
          ),
        );
        cursor = end;
      } else if (raw.startsWith(r'\(') &&
          raw.endsWith(r'\)') &&
          raw.length > 4) {
        final inner = raw.substring(2, raw.length - 2).trim();
        if (inner.isNotEmpty && rendersMath) {
          spans.add(
            TextSpan(
              text: MathFolioView.renderInlineUnicode(inner),
              style: baseStyle.copyWith(
                fontFamily: MathFontGate.family,
                color: theme.inkPrimary,
              ),
            ),
          );
        } else {
          spans.add(TextSpan(text: raw));
        }
        cursor = end;
      } else if (raw.startsWith(r'$') && raw.endsWith(r'$')) {
        if (_InlineRichText._isInlineMathCandidate(text, match, raw) &&
            rendersMath) {
          final renderedMath = MathFolioView.renderInlineUnicode(
            raw.substring(1, raw.length - 1),
          );
          spans.add(
            TextSpan(
              text: renderedMath,
              style: baseStyle.copyWith(
                fontFamily: MathFontGate.family,
                color: theme.inkPrimary,
              ),
            ),
          );
          cursor = end;
        } else {
          // Plain currency or math rendering off: advance past only the opening `$` so a
          // real `$x^2$` later on the same line still parses.
          spans.add(TextSpan(text: text.substring(start, start + 1)));
          cursor = start + 1;
        }
      } else if (raw.startsWith('**') &&
          raw.endsWith('**') &&
          raw.length >= 4) {
        spans.add(
          TextSpan(
            text: raw.substring(2, raw.length - 2),
            style: baseStyle.copyWith(fontWeight: FontWeight.w600),
          ),
        );
        cursor = end;
      } else if (raw.startsWith('~~') &&
          raw.endsWith('~~') &&
          raw.length >= 4) {
        spans.add(
          TextSpan(
            text: raw.substring(2, raw.length - 2),
            style: baseStyle.copyWith(decoration: TextDecoration.lineThrough),
          ),
        );
        cursor = end;
      } else if (raw.startsWith('[')) {
        final linkMatch = _InlineRichText._kMarkdownLink.firstMatch(raw);
        final label = linkMatch?.group(1);
        final rawUrl = linkMatch?.group(2);
        final safeUrl = rawUrl != null
            ? BistreDesktopHost.webLink(rawUrl)
            : null;
        if (label != null && safeUrl != null) {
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
              style: baseStyle.copyWith(
                color: theme.accentBrass,
                decoration: TextDecoration.underline,
                decorationColor: theme.accentBrass,
              ),
            ),
          );
        } else {
          spans.add(TextSpan(text: raw));
        }
        cursor = end;
      } else if (raw.startsWith('*') && raw.endsWith('*') && raw.length >= 2) {
        spans.add(
          TextSpan(
            text: raw.substring(1, raw.length - 1),
            style: baseStyle.copyWith(
              fontStyle: FontStyle.italic,
              color: editorialDialogueStyling
                  ? theme.inkSecondary
                  : baseStyle.color,
            ),
          ),
        );
        cursor = end;
      } else if (editorialDialogueStyling &&
          raw.startsWith('"') &&
          raw.endsWith('"') &&
          raw.length >= 2) {
        spans.add(
          TextSpan(
            text: raw,
            style: baseStyle.copyWith(
              color: theme.accentBrass,
              fontWeight: FontWeight.w500,
            ),
          ),
        );
        cursor = end;
      } else {
        spans.add(TextSpan(text: raw));
        cursor = end;
      }
    }

    return TextSpan(style: baseStyle, children: spans);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rendersMath = _MdDisplay.rendersMath(context);
    final onOpenLink = _MdDisplay.linkOpener(context);
    final key = (
      widget.text,
      widget.baseStyle,
      widget.editorialDialogueStyling,
      rendersMath,
      onOpenLink,
      theme.accentBrass,
      theme.bgSurface,
      theme.inkPrimary,
      theme.inkSecondary,
      theme.isDark,
      theme.typography.baseFontSizePx,
      theme.typography.monoFontFamily,
    );
    if (_cachedSpan == null || _cachedKey != key) {
      _cachedKey = key;
      _cachedSpan = _buildSpan(theme, rendersMath, onOpenLink);
    }
    return Text.rich(_cachedSpan!);
  }
}

/// Display math exactly as the model wrote it (math rendering off).
String _typedMath(String latex) => '\$\$$latex\$\$';

/// Display settings shared by every block of one [MarkdownFolioView].
class _MdDisplay extends InheritedWidget {
  const _MdDisplay({
    required this.renderMath,
    this.onOpenLink,
    required super.child,
  });

  final bool renderMath;
  final ValueChanged<String>? onOpenLink;

  static bool rendersMath(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MdDisplay>()?.renderMath ??
      true;

  static ValueChanged<String>? linkOpener(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MdDisplay>()?.onOpenLink;

  @override
  bool updateShouldNotify(_MdDisplay oldWidget) =>
      renderMath != oldWidget.renderMath || onOpenLink != oldWidget.onOpenLink;
}
