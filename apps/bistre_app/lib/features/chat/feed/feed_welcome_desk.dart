import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../onboarding/onboarding_setup_view.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart' show ReadingColumn;

/// Quiet empty-chat welcome canvas resting gently above the centered composer,
/// or the inline quick-setup card shown when no provider is configured yet.
Widget buildFolioWelcomeDesk(
  BuildContext context, {
  required ScrollController scrollController,
  required FolioController controller,
}) => _FolioWelcomeDesk(
  scrollController: scrollController,
  controller: controller,
  isPhone: isPhoneWidth(context),
  needsSetup: !controller.hasConfiguredProvider,
);

class _FolioWelcomeDesk extends StatefulWidget {
  const _FolioWelcomeDesk({
    required this.scrollController,
    required this.controller,
    required this.isPhone,
    required this.needsSetup,
  });

  final ScrollController scrollController;
  final FolioController controller;
  final bool isPhone;
  final bool needsSetup;

  @override
  State<_FolioWelcomeDesk> createState() => _FolioWelcomeDeskState();
}

class _FolioWelcomeDeskState extends State<_FolioWelcomeDesk> {
  Widget? _cached;
  bool? _lastCompact;
  bool? _lastShowStarters;
  double? _lastMinHeight;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cached = null;
  }

  @override
  void didUpdateWidget(covariant _FolioWelcomeDesk oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cached = null;
  }

  @override
  Widget build(BuildContext context) {
    final centerEmpty = ViewportLayoutScope.tallEnoughToCenterEmptyOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final pad = widget.isPhone ? BistreSpacing.s16 : BistreSpacing.s24;
        final vPad = widget.needsSetup ? pad * 2 : pad + BistreSpacing.s16;
        final minHeight = (constraints.maxHeight - vPad).clamp(
          0.0,
          double.infinity,
        );
        final compact = widget.isPhone || constraints.maxWidth < 520;
        final showStarters = constraints.maxHeight >= 210;
        if (_cached != null &&
            _lastCompact == compact &&
            _lastShowStarters == showStarters &&
            _lastMinHeight == minHeight) {
          return _cached!;
        }
        _lastCompact = compact;
        _lastShowStarters = showStarters;
        _lastMinHeight = minHeight;
        final content = FolioSwitchTransition(
          transitionKey: widget.needsSetup ? 'onboarding' : 'welcome_canvas',
          beginOffset: const Offset(0, 0.02),
          duration: BistreMotion.arriving,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          child: widget.needsSetup
              ? ProviderQuickSetupCard(
                  key: const ValueKey('first_run_setup_card'),
                  controller: widget.controller,
                  onOpenProviders: () =>
                      widget.controller.openSettings(SettingsTab.providers),
                ).constrain(maxWidth: 960)
              : ReadingColumn(
                  child: RepaintBoundary(
                    child: _FolioWelcomeCanvas(
                      controller: widget.controller,
                      compact: compact,
                      showStarters: showStarters,
                    ),
                  ),
                ),
        );
        _cached = SingleChildScrollView(
          controller: widget.scrollController,
          padding: widget.needsSetup
              ? BistreSpacing.xy(pad, pad)
              : BistreSpacing.steb(0, pad, 0, BistreSpacing.s16),
          child: content
              .align(
                widget.needsSetup || !centerEmpty
                    ? AlignmentDirectional.center
                    : AlignmentDirectional.bottomCenter,
              )
              .constrain(minHeight: minHeight),
        );
        return _cached!;
      },
    );
  }
}

class _FolioWelcomeCanvas extends StatelessWidget {
  const _FolioWelcomeCanvas({
    required this.controller,
    required this.compact,
    required this.showStarters,
  });

  final FolioController controller;
  final bool compact;
  final bool showStarters;

  String _workspaceLabel() {
    final root = controller.workspaceRootPath.trim();
    if (root.isEmpty) return '';
    final parts = root.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
    return parts.isEmpty ? root : parts.last;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final assistantName =
        controller.activeAssistant?.name.trim().isNotEmpty == true
        ? controller.activeAssistant!.name.trim()
        : l10n.t(L10nKey.appTitle);
    final workspace = _workspaceLabel();
    final starters = <(BistreUiIcon, L10nKey, L10nKey)>[
      (
        BistreUiIcon.code,
        L10nKey.chatEmptyStarterExplainTitle,
        L10nKey.chatEmptyStarterExplainPrompt,
      ),
      (
        BistreUiIcon.branchTree,
        L10nKey.chatEmptyStarterReviewTitle,
        L10nKey.chatEmptyStarterReviewPrompt,
      ),
      (
        BistreUiIcon.document,
        L10nKey.chatEmptyStarterSummarizeTitle,
        L10nKey.chatEmptyStarterSummarizePrompt,
      ),
      (
        BistreUiIcon.edit,
        L10nKey.chatEmptyStarterDraftTitle,
        L10nKey.chatEmptyStarterDraftPrompt,
      ),
    ];

    final showIndices =
        !compact && MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: controller.reduceMotionOverride,
    );
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final colophonAccent = BistreAccentOption.readableInk(
      theme.accentWax,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );

    return FocusTraversalGroup(
      child: Column(
        key: const Key('folio_welcome_canvas'),
        mainAxisSize: MainAxisSize.min,
        children: [
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.05),
            fade: true,
            duration: BistreMotion.arriving,
            reduceMotionOverride: reduce,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                bistreRow([
                  Container(width: 32, height: 1, color: hairline),
                  BistreUiIcon.assistant.glyph(22, colophonAccent),
                  Container(width: 32, height: 1, color: hairline),
                ], spacing: 14),
                const SizedBox(height: 10),
                bistreWrap(
                  [
                    InkText.caption(
                      assistantName,
                      color: theme.inkSecondary,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                    ),
                    if (workspace.isNotEmpty) ...[
                      Container(width: 1, height: 12, color: hairline),
                      bistreRow([
                        BistreUiIcon.folder.glyph(12, theme.inkMuted),
                        InkText.caption(
                          workspace,
                          color: theme.inkMuted,
                          singleLine: true,
                          textDirection: TextDirection.ltr,
                        ).flexible,
                      ], spacing: 5),
                    ],
                  ],
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s4,
                  alignment: WrapAlignment.center,
                  center: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: BistreSpacing.s12),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.05),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 40),
            reduceMotionOverride: reduce,
            child: InkText(
              l10n.t(L10nKey.chatEmptyIntro),
              role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
              textAlign: TextAlign.center,
              isHeader: true,
            ),
          ),
          if (showStarters) ...[
            const SizedBox(height: BistreSpacing.s24),
            DecoratedBox(
              key: const Key('welcome_starter_index'),
              decoration: BoxDecoration(
                border: theme.reducedEffects
                    ? Border.all(color: theme.borderControl)
                    : Border(
                        top: BorderSide(color: theme.borderHairline),
                        bottom: BorderSide(color: theme.borderHairline),
                      ),
              ),
              child: bistreColumn([
                for (var i = 0; i < starters.length; i++) ...[
                  if (i > 0) const FolioDivider(),
                  _WelcomeStarterRow(
                    rowKey: ValueKey<String>('welcome_starter_$i'),
                    indexLabel: '${i + 1}'.padLeft(2, '0'),
                    showIndex: showIndices,
                    icon: starters[i].$1,
                    title: l10n.t(starters[i].$2),
                    delayMs: 65 + i * 25,
                    reduceMotionOverride: reduce,
                    onTap: () =>
                        controller.insertDraftText(l10n.t(starters[i].$3)),
                  ),
                ],
              ]),
            ).constrain(maxWidth: 560),
          ],
        ],
      ),
    );
  }
}

class _WelcomeStarterRow extends StatelessWidget {
  const _WelcomeStarterRow({
    required this.rowKey,
    required this.indexLabel,
    required this.showIndex,
    required this.icon,
    required this.title,
    required this.delayMs,
    required this.reduceMotionOverride,
    required this.onTap,
  });

  final Key rowKey;
  final String indexLabel;
  final bool showIndex;
  final BistreUiIcon icon;
  final String title;
  final int delayMs;
  final bool reduceMotionOverride;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.05),
      fade: true,
      duration: BistreMotion.arriving,
      delay: Duration(milliseconds: delayMs),
      reduceMotionOverride: reduceMotionOverride,
      child: BistreInteractive(
        key: rowKey,
        onTap: onTap,
        semanticsLabel: title,
        focusBorderRadius: 0,
        pressScale: 0.99,
        builder: (_, hovered, focused) {
          final active = hovered || focused;
          final fill = active ? theme.hoverTint : const Color(0x00000000);
          final surface = active
              ? BistreHsv.blendOver(theme.hoverTint, theme.bgCanvas)
              : theme.bgCanvas;
          final minRatio = theme.reducedEffects ? 7.0 : 4.5;
          final brassInk = BistreAccentOption.readableInk(
            theme.accentBrass,
            <Color>[surface],
            theme.inkPrimary,
            minRatio: minRatio,
          );
          final railColor = theme.reducedEffects
              ? theme.borderControl
              : brassInk;
          return EaseDecoration(
            decoration: BoxDecoration(color: fill),
            child: Stack(
              children: [
                if (active)
                  PositionedDirectional(
                    start: 0,
                    top: 0,
                    bottom: 0,
                    width: 2,
                    child: ColoredBox(color: railColor),
                  ),
                BistreSpacing.steb(16, 13, 14, 13).pad(
                  bistreRow(
                    [
                      if (showIndex)
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText(
                            indexLabel,
                            role: InkTextRole.sectionEyebrow,
                            color: active ? brassInk : theme.inkMuted,
                            tabularFigures: true,
                            singleLine: true,
                          ),
                        ),
                      SizedBox.square(
                        dimension: 18.0 * iconScaleOf(context),
                        child: Center(
                          child: icon.glyph(
                            15,
                            active
                                ? BistreAccentOption.readableInk(
                                    theme.accentWax,
                                    <Color>[surface],
                                    theme.inkPrimary,
                                    minRatio: minRatio,
                                  )
                                : brassInk,
                          ),
                        ),
                      ),
                      InkText.compact(
                        title,
                        color: theme.inkPrimary,
                        fontWeight: FontWeight.w500,
                      ).exp,
                      BistreUiIcon.chevronEnd.glyph(
                        12,
                        active ? brassInk : theme.inkMuted,
                      ),
                    ],
                    spacing: 12,
                    max: true,
                  ),
                ),
              ],
            ),
          ).constrain(
            minHeight: isTouchPlatform || isPhoneWidth(context) ? 48 : 46,
          );
        },
      ),
    );
  }
}
