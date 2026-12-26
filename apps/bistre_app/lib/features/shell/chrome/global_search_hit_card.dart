import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/search_highlight_spans.dart';
import '../controller/folio_controller.dart';

final RegExp _kMdHeadingPrefix = RegExp(
  r'^[ \t]{0,3}#{1,6}[ \t]+',
  multiLine: true,
);
final RegExp _kMdHeadingSuffix = RegExp(r'[ \t]+#+[ \t]*$', multiLine: true);
final RegExp _kMdBlockPrefix = RegExp(
  r'^[ \t]{0,3}(?:>[ \t]?|(?:[-*+]|\d+[.)])[ \t]+)',
  multiLine: true,
);
final RegExp _kMdFence = RegExp(
  r'^[ \t]{0,3}(?:```|~~~)[^\n]*$',
  multiLine: true,
);
final RegExp _kMdLink = RegExp(r'!?\[([^\]]+)\]\([^)]*\)');
final RegExp _kMdInlineCode = RegExp(r'`+([^`\n]+)`+');
final RegExp _kMdEmphasis = RegExp(r'(\*\*|__|~~|\*)(?=\S)(.+?)(?<=\S)\1');
final RegExp _kMdUnderscoreItalic = RegExp(
  r'''(^|[\s(\[{"'])_(?=\S)([^_\n]+?)(?<=\S)_(?=$|[\s.,!?;:)\]}"'])''',
);
final RegExp _kMdParagraphBreak = RegExp(r'[ \t]*\n[ \t]*\n+[ \t]*');
final RegExp _kMdMultiSpace = RegExp(r'\s+');
final RegExp _kMdTerminalPunct = RegExp(r'[.!?:;,]$');

/// Strips raw Markdown syntax markers so search snippets read as clean prose.
String stripMarkdownSnippet(String raw) {
  if (raw.isEmpty) return raw;
  var out = raw
      .replaceAll(_kMdFence, '\n')
      .replaceAll(_kMdHeadingPrefix, '')
      .replaceAll(_kMdHeadingSuffix, '')
      .replaceAll(_kMdBlockPrefix, '')
      .replaceAllMapped(_kMdLink, (m) => m.group(1) ?? '')
      .replaceAllMapped(_kMdInlineCode, (m) => m.group(1) ?? '');
  for (var i = 0; i < 2; i++) {
    out = out
        .replaceAllMapped(_kMdEmphasis, (m) => m.group(2) ?? '')
        .replaceAllMapped(
          _kMdUnderscoreItalic,
          (m) => '${m.group(1) ?? ''}${m.group(2) ?? ''}',
        );
  }
  final blocks = out
      .split(_kMdParagraphBreak)
      .map((b) => b.replaceAll(_kMdMultiSpace, ' ').trim())
      .where((b) => b.isNotEmpty)
      .toList();
  if (blocks.isEmpty) return '';
  final buf = StringBuffer(blocks.first);
  for (var i = 1; i < blocks.length; i++) {
    buf.write(_kMdTerminalPunct.hasMatch(blocks[i - 1]) ? ' ' : ' \u00B7 ');
    buf.write(blocks[i]);
  }
  return buf.toString();
}

/// Shared top-aligned keyboard-navigable modal frame used by `CommandPalette` and
/// `GlobalSearchModal`.
class PaletteModalFrame extends StatelessWidget {
  const PaletteModalFrame({
    super.key,
    required this.onDismiss,
    required this.reduceMotionOverride,
    required this.onKeyEvent,
    required this.topPadding,
    required this.maxWidth,
    required this.maxHeight,
    required this.queryController,
    required this.queryFocus,
    required this.placeholder,
    required this.semanticsLabel,
    required this.onSubmitted,
    required this.onChanged,
    this.trailing,
    required this.children,
  });

  final VoidCallback onDismiss, onSubmitted;
  final bool reduceMotionOverride;
  final FocusOnKeyEventCallback onKeyEvent;
  final double topPadding, maxWidth, maxHeight;
  final TextEditingController queryController;
  final FocusNode queryFocus;
  final String placeholder, semanticsLabel;
  final ValueChanged<String> onChanged;
  final Widget? trailing;
  final List<Widget> children;

  Widget _buildSearchHeader(BistreThemeData theme) => ColoredBox(
    color: theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.36 : 0.42),
            theme.bgElevated,
          ),
    child: BistreSpacing.steb(12, 10, 12, 10).pad(
      ListenableBuilder(
        listenable: queryFocus,
        builder: (context, child) {
          final focused = queryFocus.hasFocus;
          final soft = !theme.reducedEffects;
          final fill = !focused && soft
              ? BistreHsv.blendOver(
                  theme.bgCanvas.withValues(alpha: theme.isDark ? 0.55 : 0.65),
                  theme.bgElevated,
                )
              : theme.bgElevated;
          final border = focused
              ? theme.accentBrass
              : (soft ? theme.borderHairline : theme.borderControl);
          final shadow = focused && soft
              ? <BoxShadow>[
                  BoxShadow(
                    color: theme.accentBrass.withValues(
                      alpha: theme.isDark ? 0.24 : 0.16,
                    ),
                    blurRadius: 6,
                    spreadRadius: 1.5,
                  ),
                ]
              : null;
          return EaseDecoration(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.card,
              borderColor: border,
              borderWidth: focused ? 1.5 : 1,
              boxShadow: shadow,
            ),
            child: child!,
          );
        },
        child: BistreSpacing.steb(12, 7, 8, 7).pad(
          bistreRow([
            const BistreIcon.accent(BistreUiIcon.search, size: 15),
            const SizedBox(width: 10),
            QuillInput(
              controller: queryController,
              focusNode: queryFocus,
              placeholder: placeholder,
              semanticsLabel: semanticsLabel,
              maxLines: 1,
              submitOnEnter: false,
              frameless: true,
              showFocusBorder: false,
              onSubmitted: onSubmitted,
              onChanged: onChanged,
            ).exp,
            ?trailing,
          ], max: true),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final showKeyHints =
        !isPhoneWidth(context) &&
        !isCompactHeight(context) &&
        MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
    return FolioModalBackdrop(
      onDismiss: onDismiss,
      reduceMotionOverride: reduceMotionOverride,
      alignment: AlignmentDirectional.topCenter,
      child:
          BistreSpacing.steb(
            BistreSpacing.s16,
            topPadding,
            BistreSpacing.s16,
            BistreSpacing.s16,
          ).pad(
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: onKeyEvent,
              child: bistrePanel(
                null,
                radius: BistreRadius.modal,
                boxShadow: theme.floatingShadow,
                child: ClipRRect(
                  borderRadius: BistreRadius.modal,
                  child: FolioSurface(
                    tone: FolioTone.elevated,
                    padding: EdgeInsetsDirectional.zero,
                    borderRadius: BistreRadius.r14,
                    child: bistreColumn([
                      _buildSearchHeader(theme),
                      const FolioDivider(),
                      ...children,
                      if (showKeyHints) ...[
                        const FolioDivider(),
                        ColoredBox(
                          color: theme.reducedEffects
                              ? theme.bgSurface
                              : theme.bgSurface.withValues(
                                  alpha: theme.isDark ? 0.50 : 0.60,
                                ),
                          child: BistreSpacing.xy(16, 9).pad(
                            bistreRow(
                              [
                                buildPaletteKeycaps(theme, '↑+↓'),
                                buildPaletteKeycaps(theme, 'Enter'),
                                const Spacer(),
                                buildPaletteKeycaps(theme, 'Esc'),
                              ],
                              spacing: 10,
                              max: true,
                            ),
                          ),
                        ),
                      ],
                    ]),
                  ),
                ),
              ).constrain(maxWidth: maxWidth, maxHeight: maxHeight),
            ),
          ),
    );
  }
}

/// Renders a `+`-separated keyboard shortcut combo as compact keycap pills.
Widget buildPaletteKeycaps(BistreThemeData theme, String combo) =>
    Directionality(
      textDirection: TextDirection.ltr,
      child: bistreRow([
        for (final k in combo.split('+'))
          bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.chip,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            padding: BistreSpacing.xy(7, 2.5),
            child: InkText(
              k,
              role: InkTextRole.kbdKey,
              color: theme.inkSecondary,
            ),
          ),
      ], spacing: 3),
    );

/// Shared selectable row/card tile used by `CommandPalette` and `GlobalSearchHitCard`.
Widget buildPaletteTile({
  required BistreThemeData theme,
  required String semanticsLabel,
  required bool isSelected,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
  required EdgeInsetsGeometry padding,
  required Widget child,
  Color? restingFill,
  Color? restingBorder,
}) => BistreInteractive(
  semanticsLabel: semanticsLabel,
  selected: isSelected,
  onHoverChanged: (inside) {
    if (inside) onHoverEnter();
  },
  onTap: onTap,
  builder: (_, _, _) => Stack(
    children: [
      EaseDecoration(
        decoration: bistreBox(
          color: isSelected
              ? BistreHsv.blendOver(
                  theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.16 : 0.09,
                  ),
                  theme.bgElevated,
                )
              : restingFill,
          radius: BistreRadius.card,
          borderColor: isSelected
              ? (theme.reducedEffects
                    ? theme.accentBrass
                    : theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.30 : 0.22,
                      ))
              : (restingBorder ?? theme.accentBrass.withValues(alpha: 0)),
          borderWidth: isSelected && theme.reducedEffects ? 1.5 : 1,
          boxShadow: isSelected ? theme.cardShadow : null,
        ),
        child: padding.pad(child),
      ),
      if (isSelected)
        PositionedDirectional(
          start: 3,
          top: 8,
          bottom: 8,
          width: 3,
          child: bistrePanel(theme.accentBrass, radius: BistreRadius.tiny),
        ),
    ],
  ),
);

/// Result card rendered inside `GlobalSearchModal` displaying the chat title,
/// speaker role, formatted timestamp, and matched snippet.
class GlobalSearchHitCard extends StatelessWidget {
  const GlobalSearchHitCard({
    super.key,
    required this.controller,
    required this.hit,
    required this.isSelected,
    required this.use24Hour,
    required this.onHoverEnter,
    required this.onTap,
    this.query = '',
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final bool isSelected, use24Hour;
  final VoidCallback onHoverEnter, onTap;
  final String query;

  Widget _buildSnippet(BistreThemeData theme, String snippet) {
    final ranges = findSearchMatchRanges(snippet, query);
    if (ranges.isEmpty) {
      return InkText.compact(
        snippet,
        color: theme.inkSecondary,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      );
    }
    final base = BistreTypography.bodyCompact(
      theme.inkSecondary,
      config: theme.typography,
    );
    final matchStyle = base.copyWith(
      color: theme.inkPrimary,
      fontWeight: FontWeight.w700,
      backgroundColor: theme.selectionFill,
    );
    return Text.rich(
      TextSpan(
        style: base,
        children: buildSearchMatchSpans(
          snippet,
          ranges: ranges,
          baseStyle: base,
          matchStyleFor: (_) => matchStyle,
        ),
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    String title,
    String roleLabel,
    String timestamp,
  ) {
    final icon = BistreUiIcon.chat.glyph(
      13,
      isSelected ? theme.accentBrass : theme.inkSecondary,
    );
    final titleText = InkText(
      title,
      role: isSelected ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
      color: theme.inkPrimary,
      singleLine: true,
    ).exp;
    final meta = <Widget>[
      InkText.caption(
        roleLabel,
        color: theme.accentBrass,
        fontWeight: FontWeight.w600,
      ),
      if (timestamp.isNotEmpty)
        InkText.caption(timestamp, color: theme.inkMuted, tabularFigures: true),
    ];
    final rawScale = MediaQuery.textScalerOf(context).scale(1.0);
    final scale = rawScale > 0 ? rawScale : 1.0;
    return LayoutBuilder(
      builder: (_, constraints) {
        if (constraints.maxWidth >= 420 * scale) {
          return bistreRow([icon, titleText, ...meta], spacing: 8, max: true);
        }
        return bistreColumn(
          [
            bistreRow([icon, titleText], spacing: 8, max: true),
            Wrap(spacing: 8, runSpacing: 2, children: meta),
          ],
          spacing: 2,
          start: true,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final title = hit.threadTitle.trim().isNotEmpty
        ? hit.threadTitle.trim()
        : controller.threads
                  .where(
                    (t) => t.id == hit.threadId && t.title.trim().isNotEmpty,
                  )
                  .firstOrNull
                  ?.title ??
              l10n.t(L10nKey.shellThreadDefaultTitle);
    String pad2(int n) => n.toString().padLeft(2, '0');
    final dt = hit.createdAtMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(hit.createdAtMs)
        : null;
    final timestamp = dt == null
        ? ''
        : '${dt.year}-${pad2(dt.month)}-${pad2(dt.day)} · '
              '${l10n.formatClockTime(dt, use24Hour: use24Hour)}';
    final cleanSnippet = stripMarkdownSnippet(hit.snippet);
    return buildPaletteTile(
      theme: theme,
      semanticsLabel: '$title, $roleLabel, $timestamp: $cleanSnippet',
      isSelected: isSelected,
      onHoverEnter: onHoverEnter,
      onTap: onTap,
      padding: BistreSpacing.xy(14, 11),
      child: bistreColumn(
        [
          _buildHeader(context, theme, title, roleLabel, timestamp),
          _buildSnippet(theme, cleanSnippet),
        ],
        spacing: 5,
        start: true,
      ),
    );
  }
}

/// Shared controller, focus, scroll, and keyboard-selection lifecycle for
/// `CommandPalette` and `GlobalSearchModal`.
mixin PaletteModalStateMixin<T extends StatefulWidget> on State<T> {
  String get initialPaletteQuery => '';
  bool get paletteReduceMotion;

  late final TextEditingController queryController = TextEditingController(
    text: initialPaletteQuery,
  );
  final FocusNode queryFocus = FocusNode();
  final ScrollController scrollCtrl = ScrollController();
  final Map<int, GlobalKey> itemKeys = {};
  int selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) queryFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    queryController.dispose();
    queryFocus.dispose();
    scrollCtrl.dispose();
    super.dispose();
  }

  void selectAndReveal(int index) {
    setState(() => selectedIndex = index);
    BistreListboxScroll.revealKeyedItem(
      context,
      itemKeys[index],
      alignment: 0.5,
      alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
      reduceMotionOverride: paletteReduceMotion,
    );
  }
}

/// Shared keyboard navigation handler for `CommandPalette` and `GlobalSearchModal`.
KeyEventResult handlePaletteKeyEvent({
  required KeyEvent event,
  required TextEditingValue editingValue,
  required int itemCount,
  required int selectedIndex,
  required ValueChanged<int> onSelect,
  required VoidCallback onActivate,
}) {
  if (event is! KeyDownEvent || isImeComposing(editingValue)) {
    return KeyEventResult.ignored;
  }
  final next = BistreListboxStep.nextIndex(
    event,
    currentIndex: selectedIndex,
    itemCount: itemCount,
    composingValue: editingValue,
  );
  if (next != null) {
    onSelect(next);
    return KeyEventResult.handled;
  }
  if ((event.logicalKey == LogicalKeyboardKey.enter ||
          event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
      itemCount > 0) {
    onActivate();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}
