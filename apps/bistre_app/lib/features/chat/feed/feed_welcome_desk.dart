import 'dart:io';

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
        final vPad = widget.needsSetup ? pad * 2 : pad + BistreSpacing.s24;
        final minHeight = (constraints.maxHeight - vPad).clamp(
          0.0,
          double.infinity,
        );
        final compact = widget.isPhone || constraints.maxWidth < 520;
        final showStarters = constraints.maxHeight >= 280;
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
              : BistreSpacing.steb(0, pad, 0, BistreSpacing.s24),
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

    final singleCol = compact || textScaleOf(context) >= 1.5;
    final reduce = controller.reduceMotionOverride;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.06),
          fade: true,
          duration: BistreMotion.arriving,
          reduceMotionOverride: reduce,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              bistrePanel(
                theme.reducedEffects
                    ? theme.bgSurface
                    : BistreHsv.blendOver(
                        theme.accentWax.withValues(
                          alpha: theme.isDark ? 0.14 : 0.08,
                        ),
                        theme.bgCanvas,
                      ),
                radius: const BorderRadius.all(Radius.circular(18)),
                border: theme.reducedEffects
                    ? theme.borderControl
                    : theme.accentWax.withValues(
                        alpha: theme.isDark ? 0.22 : 0.14,
                      ),
                padding: const EdgeInsetsDirectional.all(4),
                child: bistrePanel(
                  theme.bgElevated,
                  radius: const BorderRadius.all(Radius.circular(14)),
                  border: theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline,
                  boxShadow: folioFloatingShadows(theme),
                  padding: const EdgeInsetsDirectional.all(11),
                  child: BistreUiIcon.assistant.glyph(23, theme.accentWax),
                ),
              ),
              const SizedBox(height: 12),
              bistreWrap(
                [
                  bistrePanel(
                    theme.reducedEffects
                        ? theme.bgSurface
                        : theme.bgSurface.withValues(
                            alpha: theme.isDark ? 0.65 : 0.8,
                          ),
                    radius: BistreRadius.full,
                    border: theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline,
                    padding: BistreSpacing.xy(11, 4),
                    child: InkText.caption(
                      assistantName,
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                    ),
                  ),
                  if (workspace.isNotEmpty)
                    bistrePanel(
                      theme.bgSurface,
                      radius: BistreRadius.full,
                      border: theme.borderHairline,
                      padding: BistreSpacing.xy(10, 4),
                      child: bistreRow([
                        BistreUiIcon.folder.glyph(12, theme.inkMuted),
                        InkText.caption(
                          workspace,
                          color: theme.inkSecondary,
                          singleLine: true,
                          textDirection: Platform.isWindows
                              ? TextDirection.ltr
                              : null,
                        ).flexible,
                      ], spacing: 6),
                    ),
                ],
                spacing: BistreSpacing.s8,
                runSpacing: BistreSpacing.s8,
                alignment: WrapAlignment.center,
                center: true,
              ),
            ],
          ),
        ),
        const SizedBox(height: BistreSpacing.s16),
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.06),
          fade: true,
          duration: BistreMotion.arriving,
          delay: const Duration(milliseconds: 45),
          reduceMotionOverride: reduce,
          child: InkText(
            l10n.t(L10nKey.chatEmptyIntro),
            role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
            textAlign: TextAlign.center,
          ),
        ),
        if (showStarters) ...[
          const SizedBox(height: BistreSpacing.s24),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.05),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 90),
            reduceMotionOverride: reduce,
            child: singleCol
                ? bistreColumn([
                    for (final item in starters)
                      _WelcomeStarterCard(
                        icon: item.$1,
                        title: l10n.t(item.$2),
                        onTap: () =>
                            controller.insertDraftText(l10n.t(item.$3)),
                      ),
                  ], spacing: BistreSpacing.s8)
                : bistreColumn([
                    for (var i = 0; i < starters.length; i += 2)
                      bistreRow(
                        [
                          _WelcomeStarterCard(
                            icon: starters[i].$1,
                            title: l10n.t(starters[i].$2),
                            onTap: () => controller.insertDraftText(
                              l10n.t(starters[i].$3),
                            ),
                          ).exp,
                          if (i + 1 < starters.length)
                            _WelcomeStarterCard(
                              icon: starters[i + 1].$1,
                              title: l10n.t(starters[i + 1].$2),
                              onTap: () => controller.insertDraftText(
                                l10n.t(starters[i + 1].$3),
                              ),
                            ).exp,
                        ],
                        spacing: BistreSpacing.s8,
                        max: true,
                      ),
                  ], spacing: BistreSpacing.s8),
          ),
        ],
      ],
    );
  }
}

class _WelcomeStarterCard extends StatelessWidget {
  const _WelcomeStarterCard({
    required this.icon,
    required this.title,
    required this.onTap,
  });

  final BistreUiIcon icon;
  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      onTap: onTap,
      semanticsLabel: title,
      hoverScale: 1.006,
      builder: (_, hovered, focused) {
        final fill = hovered
            ? theme.bgElevated
            : theme.reducedEffects
            ? theme.bgSurface
            : BistreHsv.blendOver(
                theme.bgElevated.withValues(alpha: theme.isDark ? 0.65 : 0.78),
                theme.bgCanvas,
              );
        final border = focused
            ? theme.accentBrass
            : hovered
            ? theme.borderControl
            : theme.borderHairline;
        return EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: const BorderRadius.all(Radius.circular(13)),
            borderColor: border,
            borderWidth: focused ? 2 : 1,
            boxShadow: hovered ? folioCardShadows(theme) : null,
          ),
          child: BistreSpacing.xy(14, 12).pad(
            bistreRow(
              [
                bistrePanel(
                  theme.reducedEffects
                      ? theme.bgSurface
                      : BistreHsv.blendOver(
                          theme.accentWax.withValues(
                            alpha: hovered ? 0.16 : 0.09,
                          ),
                          theme.bgSurface,
                        ),
                  radius: const BorderRadius.all(Radius.circular(9)),
                  padding: const EdgeInsetsDirectional.all(7),
                  child: icon.glyph(
                    15,
                    hovered ? theme.accentWax : theme.accentBrass,
                  ),
                ),
                InkText.compact(
                  title,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                ).exp,
              ],
              spacing: 12,
              max: true,
            ),
          ),
        );
      },
    );
  }
}
