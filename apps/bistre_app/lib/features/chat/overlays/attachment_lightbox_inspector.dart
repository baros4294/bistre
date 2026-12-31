import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/layout/bistre_searchable_ledger.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_models.dart';
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;
import '../markdown/code_syntax_highlighter.dart';

const Map<String, String> _kExtToLang = {
  '.dart': 'dart',
  '.rs': 'rust',
  '.sql': 'sql',
  '.json': 'json',
  '.yaml': 'yaml',
  '.yml': 'yaml',
  '.toml': 'toml',
  '.ts': 'typescript',
  '.tsx': 'typescript',
  '.js': 'javascript',
  '.jsx': 'javascript',
  '.py': 'python',
  '.sh': 'bash',
  '.go': 'go',
  '.c': 'c',
  '.h': 'c',
  '.cpp': 'cpp',
  '.java': 'java',
  '.kt': 'kotlin',
};

/// Resolves a syntax highlighting language tag from a filename, or `''` for plain text.
String languageHintForAttachment(String name) {
  final lower = name.trim().toLowerCase();
  final dot = lower.lastIndexOf('.');
  return dot < 0 ? '' : (_kExtToLang[lower.substring(dot)] ?? '');
}

/// Full-bleed text and code inspector stage (zero nested rounded boxes),
/// with LTR-isolated [FocusableHorizontalScroller] for long code/JSON lines.
class LightboxTextStage extends StatelessWidget {
  const LightboxTextStage({
    super.key,
    required this.text,
    required this.fileName,
    required this.truncated,
    required this.truncatedNote,
  });

  final String text, fileName, truncatedNote;
  final bool truncated;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final lang = languageHintForAttachment(fileName);
    final lineCount = text.isEmpty ? 1 : '\n'.allMatches(text).length + 1;
    final gutterText = [for (var i = 1; i <= lineCount; i++) '$i'].join('\n');
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final codeBody = lang.isEmpty
        ? InkText(text, role: InkTextRole.codeBlock, softWrap: false)
        : Text.rich(
            highlightCodeSpans(text, theme, language: lang),
            softWrap: false,
          );
    return ColoredBox(
      color: theme.codeCardSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ScrollEdgeFade.singleChild(
              fadeColor: theme.codeCardSurface,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: FocusableHorizontalScroller(
                  key: const Key('lightbox_text_scroller'),
                  fadeColor: theme.codeCardSurface,
                  padding: BistreSpacing.xy(16, 14),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ExcludeSemantics(
                        child: Padding(
                          key: const Key('lightbox_line_gutter'),
                          padding: BistreSpacing.only(e: 12),
                          child: InkText(
                            gutterText,
                            role: InkTextRole.codeBlock,
                            color: theme.inkMuted,
                            textAlign: TextAlign.end,
                            tabularFigures: true,
                            softWrap: false,
                          ),
                        ),
                      ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          border: BorderDirectional(
                            start: BorderSide(color: ruleColor),
                          ),
                        ),
                        child: Padding(
                          padding: BistreSpacing.only(s: 14),
                          child: BistreSelectableRegion(child: codeBody),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (truncated) ...[
            const FolioDivider(),
            ColoredBox(
              color: theme.recessedSurfaceOn(
                theme.codeCardSurface,
                lightDepth: 0.03,
                darkDepth: 0.14,
              ),
              child: BistreSpacing.xy(16, 8).pad(
                bistreRow([
                  BistreUiIcon.info.glyph(12, theme.statusWarn),
                  InkText.caption(
                    truncatedNote,
                    color: theme.inkSecondary,
                  ).flexible,
                ], spacing: 6),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Vertical fuzzy-searchable attachment index for multi-attachment inspection.
class LightboxAttachmentIndex extends StatelessWidget {
  const LightboxAttachmentIndex({
    super.key,
    required this.items,
    required this.activeIndex,
    required this.onSelect,
    this.searchFieldKey,
  });

  final List<ComposerAttachment> items;
  final int activeIndex;
  final ValueChanged<int> onSelect;
  final Key? searchFieldKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final activeId = activeIndex >= 0 && activeIndex < items.length
        ? items[activeIndex].id
        : '';
    final activeColor = theme.reducedEffects
        ? theme.inkPrimary
        : theme.accentBrass;
    return ColoredBox(
      color: theme.bgSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (items.length > 1) ...[
            BistreSpacing.xy(12, 8).pad(
              bistreRow(
                [
                  InkText(
                    '${activeIndex + 1} / ${items.length}',
                    role: InkTextRole.sectionEyebrow,
                    color: activeColor,
                    singleLine: true,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                  ),
                ],
                spacing: 6,
                max: true,
              ),
            ),
            const FolioDivider(),
          ],
          Expanded(
            child: BistreSearchableLedger<ComposerAttachment>(
              items: items,
              labelOf: (item) => middleEllipsis(item.name, max: 30),
              subtitleOf: (item) => item.sizeBytes > 0
                  ? l10n.joinMeta([
                      item.mimeType,
                      l10n.fileSize(item.sizeBytes),
                    ])
                  : item.mimeType,
              leadingOf: (item, selected) => attachmentIconFor(
                item.mimeType,
                item.name,
              ).glyph(14, selected ? activeColor : theme.inkMuted),
              searchFieldsOf: (item) => [item.name, item.mimeType],
              isSelected: (item) => item.id == activeId,
              onSelected: (item) {
                final idx = items.indexWhere((a) => a.id == item.id);
                if (idx >= 0) onSelect(idx);
              },
              searchPlaceholder: l10n.t(L10nKey.viewerIndexSearch),
              showSearch: items.length > 3,
              frameless: true,
              fillHeight: true,
              fadeColor: theme.bgSurface,
              searchFieldKey: searchFieldKey,
            ),
          ),
        ],
      ),
    );
  }
}
