import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

export 'branch_junction_bar.dart'
    show
        BranchJunctionBar,
        buildPassageBranchNavigatorPager,
        buildPassageBranchPager;
export 'folio_passage_item.dart'
    show
        PickerAnchorSlot,
        buildPassageMenuEntries,
        buildPassageSpeakButton,
        passageActionBuilder,
        regenerateWithModelTrigger;
export 'streaming_passage_card.dart' show buildStreamingPassageCard;

Widget buildPinnedContextBanner(BuildContext context, VoidCallback onClear) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return BistreSpacing.only(t: 4, b: 6).pad(
    bistreRow(
      [
        const Expanded(child: FolioDivider()),
        const BistreIcon.accent(BistreUiIcon.pinFilled, size: 12),
        InkText.caption(
          l10n.t(L10nKey.chatPinnedContextBanner),
          color: theme.accentBrass,
        ),
        bistreCloseButton(
          l10n.t(L10nKey.threadUnpin),
          onClear,
          size: 11,
          dimension: 24,
        ),
        const Expanded(child: FolioDivider()),
      ],
      spacing: 6,
      max: true,
    ),
  );
}

/// A read-only summary standing in for earlier messages in the conversation history.
class CompactionSummaryCard extends StatelessWidget {
  const CompactionSummaryCard({super.key, this.node, this.content});

  final EngineNode? node;
  final String? content;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final text = content ?? node?.content ?? '';
    if (theme.reducedEffects) {
      return BistreSpacing.symV(10).pad(
        FolioSurface(
          padding: BistreSpacing.steb(14, 12, 14, 12),
          child: bistreColumn([
            BistrePanelHeader(
              title: l10n.t(L10nKey.chatCompactedTitle),
              titleColor: theme.accentBrass,
              leading: const BistreIcon.accent(BistreUiIcon.document, size: 14),
            ),
            InkText.compact(
              text,
              color: theme.inkSecondary,
              textDirection: contentDirection(text),
            ),
          ], spacing: 8),
        ),
      );
    }
    return BistreSpacing.symV(10).pad(
      DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.accentBrass, width: 1.5),
          ),
        ),
        child: BistreSpacing.steb(14, 4, 0, 4).pad(
          bistreColumn([
            BistrePanelHeader(
              title: l10n.t(L10nKey.chatCompactedTitle),
              titleColor: theme.accentBrass,
              leading: const BistreIcon.accent(BistreUiIcon.document, size: 14),
            ),
            InkText.compact(
              text,
              color: theme.inkSecondary,
              textDirection: contentDirection(text),
            ),
          ], spacing: 6),
        ),
      ),
    );
  }
}

/// Shared keep-alive inline-edit state for message cards.
mixin InlineEditCardMixin<T extends StatefulWidget>
    on State<T>, AutomaticKeepAliveClientMixin<T> {
  TextEditingController? _editCtrl;
  FocusNode? _editFocus;
  bool editing = false, saving = false;

  TextEditingController get editCtrl => _editCtrl ??= TextEditingController();
  FocusNode get editFocus => _editFocus ??= FocusNode();

  @override
  bool get wantKeepAlive => editing;

  void _releaseEditControllers() {
    _editCtrl?.dispose();
    _editCtrl = null;
    _editFocus?.dispose();
    _editFocus = null;
  }

  void setEditing(bool value) {
    setState(() => editing = value);
    updateKeepAlive();
    if (!value && (_editCtrl != null || _editFocus != null)) {
      _editCtrl?.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !editing) _releaseEditControllers();
      });
    }
  }

  void beginEdit(String initial) {
    editCtrl.text = initial;
    setEditing(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && editing) _editFocus?.requestFocus();
    });
  }

  Future<void> runSaveEdit(Future<bool> Function(String text) submit) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      if (await submit(editCtrl.text) && mounted) setEditing(false);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  void dispose() {
    _releaseEditControllers();
    super.dispose();
  }
}

/// Places one feed item inside the print-and-ink reading measure (`720 dp`
/// default, with optional rail breakout for `800 dp` code or `960 dp` split
/// compare) using asymmetric editorial margins on wide desktop viewports.
class ReadingColumn extends StatelessWidget {
  const ReadingColumn({super.key, required this.child, this.maxWidthOverride});

  final Widget child;
  final double? maxWidthOverride;

  /// Shared asymmetric alignment for wide desktop reading sheets (`-0.22`
  /// directional start bias gives a tighter spine margin and generous outer
  /// breathing room, automatically mirrored in RTL).
  static AlignmentDirectional editorialAlignment(
    BuildContext context, {
    required double availableWidth,
    required double measureWidth,
  }) => !isPhoneWidth(context) && availableWidth > measureWidth + 96.0
      ? const AlignmentDirectional(-0.22, 0.0)
      : AlignmentDirectional.center;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final readingWidth = (maxWidthOverride ?? theme.typography.readingWidthPx)
        .clamp(BistreSpacing.readingWidthMin, BistreSpacing.readingWidthMax);
    final phone = isPhoneWidth(context);
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final avail = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(ctx).width;
        final asymmetric = !phone && avail > readingWidth + 96.0;
        final pad = phone
            ? BistreSpacing.sym(BistreSpacing.s12)
            : (asymmetric
                  ? BistreSpacing.steb(36, 0, 24, 0)
                  : BistreSpacing.sym(BistreSpacing.s24));
        return Align(
          alignment: editorialAlignment(
            ctx,
            availableWidth: avail,
            measureWidth: readingWidth,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: readingWidth),
            child: pad.pad(child),
          ),
        );
      },
    );
  }
}

/// [name] cut in the middle to at most [max] characters, keeping the extension.
String middleEllipsis(String name, {int max = 28}) {
  final chars = name.characters;
  if (chars.length <= max) return name;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 && name.length - dot <= 8 ? name.substring(dot) : '';
  final room = max - ext.characters.length - 1;
  final stem = (ext.isEmpty ? name : name.substring(0, dot)).characters;
  final head = (room * 0.6).ceil();
  final tail = room - head;
  return '${stem.take(head)}…${tail > 0 ? stem.takeLast(tail) : ''}$ext';
}

const _kCodeExts = {
  '.dart',
  '.rs',
  '.ts',
  '.tsx',
  '.js',
  '.jsx',
  '.py',
  '.sql',
  '.json',
  '.yaml',
  '.yml',
  '.toml',
  '.sh',
  '.go',
  '.java',
  '.kt',
  '.c',
  '.cpp',
  '.h',
};

/// The icon for a sent file's kind.
BistreUiIcon attachmentIconFor(String mimeType, String name) {
  final m = mimeType.toLowerCase(), n = name.toLowerCase();
  if (m.startsWith('audio/')) return BistreUiIcon.audioLines;
  if (m.contains('csv') || m.contains('spreadsheet') || n.endsWith('.xlsx')) {
    return BistreUiIcon.tableGrid;
  }
  final dot = n.lastIndexOf('.');
  final ext = dot >= 0 ? n.substring(dot) : '';
  if (m.contains('json') ||
      m.contains('javascript') ||
      (m.contains('x-') && m.startsWith('text/')) ||
      _kCodeExts.contains(ext)) {
    return BistreUiIcon.code;
  }
  return m.startsWith('image/') ? BistreUiIcon.eye : BistreUiIcon.document;
}

/// Clean flush hairline folded-branch summary card.
class BranchFoldBannerCard extends StatelessWidget {
  const BranchFoldBannerCard({
    super.key,
    required this.fold,
    this.onUnfold,
    this.unfolding = false,
    this.reduceMotionOverride = false,
  });

  final EngineRenderBranchFold fold;
  final VoidCallback? onUnfold;
  final bool unfolding, reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final accent = hc ? theme.borderControl : theme.accentBrass;
    final border = hc ? theme.borderControl : theme.borderHairline;
    final body = bistreColumn([
      SizedBox(
        width: double.infinity,
        child: bistreWrap(
          [
            bistreWrap(
              [
                bistreRow([
                  BistreUiIcon.branchTree.glyph(13, accent),
                  InkText.label(
                    l10n.t(L10nKey.chatBranchFoldTitle),
                    color: accent,
                    isHeader: true,
                  ).flexible,
                ], spacing: 6),
                if (fold.foldedCount > 0) ...[
                  ColoredBox(
                    color: border,
                    child: const SizedBox(width: 1, height: 11),
                  ),
                  InkText(
                    l10n.t(L10nKey.chatBranchFoldCount, {
                      'count': fold.foldedCount,
                    }),
                    role: InkTextRole.sectionEyebrow,
                    color: theme.inkMuted,
                    tabularFigures: true,
                  ),
                ],
              ],
              spacing: BistreSpacing.s8,
              runSpacing: BistreSpacing.s4,
              center: true,
            ),
            if (onUnfold != null)
              EngravedButton(
                label: l10n.t(L10nKey.chatBranchFoldUnfold),
                trailing: VSyncDisclosureChevron(
                  open: unfolding,
                  vertical: true,
                  size: 12,
                  color: theme.inkSecondary,
                  reduceMotionOverride: reduceMotionOverride,
                ),
                compact: true,
                borderless: !hc,
                quiet: !hc,
                onPressed: unfolding ? null : onUnfold,
              ),
          ],
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
      ),
      InkText.compact(
        fold.summary,
        color: theme.inkSecondary,
        textDirection: contentDirection(fold.summary),
      ),
    ], spacing: 6);
    return BistreSpacing.symV(8).pad(
      hc
          ? bistrePanel(
              theme.bgSurface,
              key: const ValueKey<String>('branch_fold_banner'),
              radius: BistreRadius.card,
              border: theme.borderControl,
              padding: BistreSpacing.xy(14, 10),
              child: body,
            )
          : DecoratedBox(
              key: const ValueKey<String>('branch_fold_banner'),
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.accentBrass, width: 1.5),
                ),
              ),
              child: BistreSpacing.steb(14, 4, 0, 4).pad(body),
            ),
    );
  }
}

/// A work check core sent while the chat's goal was open: a quiet line, not a message.
class GoalCheckNote extends StatelessWidget {
  const GoalCheckNote({super.key});

  @override
  Widget build(BuildContext context) =>
      _feedSystemNote(context, BistreUiIcon.check, L10nKey.chatGoalCheckNote);
}

/// A reactive wakeup note core injected when a background shell task finished.
class BackgroundTaskWakeupNote extends StatelessWidget {
  const BackgroundTaskWakeupNote({super.key, this.node});

  final EngineNode? node;

  @override
  Widget build(BuildContext context) => _feedSystemNote(
    context,
    BistreUiIcon.terminal,
    L10nKey.chatBgTaskWakeupNote,
  );
}

Widget _feedSystemNote(
  BuildContext context,
  BistreUiIcon icon,
  L10nKey labelKey,
) => BistreSpacing.symV(BistreSpacing.s8).pad(
  bistreRow(
    [
      icon.glyph(12, BistreTheme.of(context).inkMuted),
      InkText.caption(BistreLocalizations.of(context).t(labelKey)).exp,
    ],
    spacing: BistreSpacing.s8,
    max: true,
  ),
);

/// Mutes ink and accents for excluded messages without allocating an `Opacity` `saveLayer`.
BistreThemeData excludedMutedTheme(BistreThemeData theme) => theme.copyWith(
  inkPrimary: theme.inkMuted,
  inkSecondary: theme.inkMuted,
  accentWax: theme.inkMuted,
  accentBrass: theme.inkMuted,
);
