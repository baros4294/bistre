import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../feed/plain_preview.dart';
import 'code_wrap_scope.dart'
    show MdDisplay, isolateMarkdownImageLabel, isolateMarkdownLink;
import 'markdown_inline_parser.dart';
import 'math_folio_view.dart';
import 'math_spoken_semantics.dart';

export 'code_wrap_scope.dart' show MdDisplay, typedMath;

class GfmTableCard extends StatefulWidget {
  const GfmTableCard({
    super.key,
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
  State<GfmTableCard> createState() => _GfmTableCardState();
}

class _GfmTableCardState extends State<GfmTableCard> {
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
    _copiedTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copiedMode = '');
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final colCount = widget.headers.length;
    final maxCellWidth =
        300.0 * MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final headerStyle = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final cellStyle = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
    );
    final headerLabels = <String?>[
      for (final h in widget.headers)
        switch (markdownToPlainText(h).trim()) {
          '' => null,
          final t => t,
        },
    ];
    final cardBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final altRowDec = BoxDecoration(
      color: theme.bgSurface.withValues(alpha: 0.25),
    );

    Widget cell(String text, TextStyle style, int col) => Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 14,
        vertical: 8,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxCellWidth),
        child: InlineRichText(
          text: text,
          baseStyle: style,
          textAlign: col < widget.alignments.length
              ? widget.alignments[col]
              : TextAlign.start,
        ),
      ),
    );

    return ClipRRect(
      borderRadius: BistreRadius.card,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BistreRadius.card,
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
            LayoutBuilder(
              builder: (_, c) => FocusableHorizontalScroller(
                fadeColor: cardBg,
                borderRadius: BistreRadius.card,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: c.hasBoundedWidth ? c.maxWidth : 0.0,
                  ),
                  child: Table(
                    defaultColumnWidth: const IntrinsicColumnWidth(flex: 1.0),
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
                            Semantics(
                              header: true,
                              child: cell(widget.headers[c], headerStyle, c),
                            ),
                        ],
                      ),
                      for (var r = 0; r < widget.rows.length; r++)
                        TableRow(
                          decoration: r.isOdd ? altRowDec : null,
                          children: [
                            for (var c = 0; c < colCount; c++)
                              Semantics(
                                container: true,
                                label: headerLabels[c],
                                child: cell(
                                  c < widget.rows[r].length
                                      ? widget.rows[r][c]
                                      : '',
                                  cellStyle,
                                  c,
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class TaskCheckbox extends StatelessWidget {
  const TaskCheckbox({super.key, required this.checked});

  final bool checked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final side = (15.0 * iconScaleOf(context)).clamp(15.0, 22.0);
    return Semantics(
      checked: checked,
      readOnly: true,
      child: SelectionContainer.disabled(
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: 3, end: 8),
          child: SizedBox(
            width: side,
            height: side,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: checked ? theme.accentWax : theme.bgCanvas,
                borderRadius: BistreRadius.tiny,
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
      ),
    );
  }
}

class MdDetailsCard extends StatefulWidget {
  const MdDetailsCard({super.key, required this.summary, required this.child});

  final String summary;
  final Widget child;

  @override
  State<MdDetailsCard> createState() => _MdDetailsCardState();
}

class _MdDetailsCardState extends State<MdDetailsCard> {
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
            child: BistreInteractive(
              semanticsLabel: label,
              expanded: _open,
              pressScale: 1.0,
              focusBorderRadius: 0,
              onTap: _toggle,
              builder: (_, hovered, _) => DecoratedBox(
                decoration: BoxDecoration(
                  color: hovered ? theme.hoverTint : null,
                ),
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
                        child: InlineRichText(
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

class InlineRichText extends StatefulWidget {
  const InlineRichText({
    super.key,
    required this.text,
    required this.baseStyle,
    this.textAlign = TextAlign.start,
  });

  final String text;
  final TextStyle baseStyle;
  final TextAlign textAlign;

  @override
  State<InlineRichText> createState() => InlineRichTextState();
}

class InlineRichTextState extends State<InlineRichText> {
  @visibleForTesting
  static int debugCacheHits = 0;

  @visibleForTesting
  static int debugCacheMisses = 0;

  @visibleForTesting
  static void debugResetCacheStats() {
    debugCacheHits = 0;
    debugCacheMisses = 0;
  }

  ValueChanged<String>? _onOpenLink;
  BistreLocalizationController? _l10n;
  String? _cachedPlain;
  TextSpan? _cachedSpan;
  Object? _cachedKey;

  void _openLink(String safeUrl) {
    final opener = _onOpenLink;
    if (opener != null) {
      opener(safeUrl);
    } else {
      unawaited(BistreDesktopHost.openWebLink(safeUrl));
    }
  }

  void _rebuildSpans(
    BistreThemeData theme,
    bool rendersMath,
    Map<String, MdLinkDef> refs,
    bool isRtl,
  ) {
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
      isRtl,
      inLink: false,
    );
    _cachedSpan = TextSpan(style: widget.baseStyle, children: children);
  }

  static TextStyle _linkStyle(TextStyle style, BistreThemeData theme) =>
      style.copyWith(
        color: theme.accentBrass,
        decoration: TextDecoration.underline,
        decorationColor: theme.accentBrass,
      );

  InlineSpan _inlineLinkSpan(InlineSpan content, String label, String url) =>
      WidgetSpan(
        alignment: PlaceholderAlignment.baseline,
        baseline: TextBaseline.alphabetic,
        child: PressableArea(
          link: true,
          excludeSemantics: true,
          borderRadius: BistreRadius.tiny,
          label: label,
          onPressed: () => _openLink(url),
          child: Text.rich(content),
        ),
      );

  List<InlineSpan> _renderInlineNodes(
    List<MdInline> nodes,
    TextStyle currentStyle,
    BistreThemeData theme,
    bool rendersMath,
    bool isRtl, {
    required bool inLink,
  }) {
    final spans = <InlineSpan>[];
    void addChildren(List<MdInline> kids, TextStyle s) => spans.addAll(
      _renderInlineNodes(kids, s, theme, rendersMath, isRtl, inLink: inLink),
    );
    void addScript(String text) {
      final baseSz = currentStyle.fontSize ?? theme.typography.baseFontSizePx;
      spans.add(
        TextSpan(
          text: text,
          style: currentStyle.copyWith(
            fontSize: (baseSz * 0.78).clamp(9.0, 18.0),
          ),
        ),
      );
    }

    for (final node in nodes) {
      switch (node) {
        case MdText(:final text):
          spans.add(TextSpan(text: text, style: currentStyle));
        case MdLineBreak():
          spans.add(TextSpan(text: '\n', style: currentStyle));
        case MdCodeSpan(:final code):
          final inlineCodeSize = (theme.typography.baseFontSizePx - 1.5).clamp(
            11.0,
            22.0,
          );
          // Wrap inline code in LRI/PDI Unicode isolates inside RTL paragraphs so
          // punctuation in identifiers or flags never visually reorders.
          final isolated = isRtl ? bidiIsolateLtr(code) : code;
          spans.add(
            TextSpan(
              text: isolated,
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
          addChildren(
            children,
            currentStyle.copyWith(fontWeight: FontWeight.w600),
          );
        case MdEmphasis(:final children):
          addChildren(
            children,
            currentStyle.copyWith(fontStyle: FontStyle.italic),
          );
        case MdStrikethrough(:final children):
          addChildren(
            children,
            currentStyle.copyWith(decoration: TextDecoration.lineThrough),
          );
        case MdLink(:final children, :final url, :final raw):
          final safeUrl = BistreDesktopHost.webLink(url);
          if (safeUrl != null) {
            final linkStyle = _linkStyle(currentStyle, theme);
            final linkSpans = _renderInlineNodes(
              children,
              linkStyle,
              theme,
              rendersMath,
              isRtl,
              inLink: true,
            );
            final contentSpan = isRtl && linkSpans.isNotEmpty
                ? isolateMarkdownLink(children, linkSpans, linkStyle)
                : TextSpan(style: linkStyle, children: linkSpans);
            final plainLabel = markdownToPlainText(raw).trim();
            spans.add(
              _inlineLinkSpan(
                contentSpan,
                plainLabel.isNotEmpty ? plainLabel : safeUrl,
                safeUrl,
              ),
            );
          } else {
            spans.add(TextSpan(text: raw, style: currentStyle));
          }
        case MdImage(:final alt, :final url):
          // Never auto-fetch remote images (zero telemetry); render alt text as a safe link.
          final label = isolateMarkdownImageLabel(alt, url, isRtl: isRtl);
          final safeUrl = BistreDesktopHost.webLink(url);
          if (safeUrl != null) {
            spans.add(
              _inlineLinkSpan(
                TextSpan(text: label, style: _linkStyle(currentStyle, theme)),
                alt.trim().isNotEmpty ? alt.trim() : safeUrl,
                safeUrl,
              ),
            );
          } else {
            spans.add(TextSpan(text: label, style: currentStyle));
          }
        case MdInlineMath(:final latex, :final raw):
          spans.add(
            rendersMath
                ? buildInlineMathSpan(
                    rendered: MathFolioView.renderInlineUnicode(latex),
                    spoken: MathFolioView.inlineSpoken(latex, _l10n),
                    baseStyle: currentStyle,
                    color: inLink ? theme.accentBrass : theme.inkPrimary,
                    isRtl: isRtl,
                  )
                : TextSpan(text: raw, style: currentStyle),
          );
        case MdSubscript(:final text) || MdSuperscript(:final text):
          addScript(text);
      }
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    _l10n = BistreLocalizations.maybeOf(context);
    final rendersMath = MdDisplay.rendersMath(context);
    _onOpenLink = MdDisplay.linkOpener(context);
    final rawRefs = MdDisplay.refsOf(context);
    final refs = rawRefs.isEmpty ? const <String, MdLinkDef>{} : rawRefs;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final key = (
      widget.text,
      widget.baseStyle,
      rendersMath,
      refs,
      isRtl,
      _l10n?.activeLocale,
      theme.accentBrass,
      theme.bgSurface,
      theme.inkPrimary,
      theme.inkSecondary,
      theme.isDark,
      theme.typography.baseFontSizePx,
      theme.typography.monoFontFamily,
    );
    if ((_cachedSpan == null && _cachedPlain == null) || _cachedKey != key) {
      debugCacheMisses++;
      _cachedKey = key;
      _rebuildSpans(theme, rendersMath, refs, isRtl);
    } else {
      debugCacheHits++;
    }
    if (_cachedPlain != null) {
      return Text(
        _cachedPlain!,
        style: widget.baseStyle,
        textAlign: widget.textAlign,
      );
    }
    return Text.rich(
      _cachedSpan!,
      key: ValueKey<String?>(_l10n?.activeLocale),
      textAlign: widget.textAlign,
    );
  }
}
