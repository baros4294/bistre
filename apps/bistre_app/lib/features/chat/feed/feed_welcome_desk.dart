import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart' show ReadingColumn;
import 'provider_quick_setup_card.dart';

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
  void didUpdateWidget(covariant _FolioWelcomeDesk oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cached = null;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final minHeight = (constraints.maxHeight - BistreSpacing.s32).clamp(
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
        final pad = widget.isPhone ? BistreSpacing.s16 : BistreSpacing.s24;
        final content = widget.needsSetup
            ? ProviderQuickSetupCard(
                key: const ValueKey('first_run_setup_card'),
                controller: widget.controller,
                onOpenProviders: () =>
                    widget.controller.openSettings(SettingsTab.providers),
              ).constrain(maxWidth: 620)
            : ReadingColumn(
                child: RepaintBoundary(
                  child: _FolioWelcomeCanvas(
                    controller: widget.controller,
                    compact: compact,
                    showStarters: showStarters,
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
                widget.needsSetup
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

    return bistreColumn([
      bistreWrap(
        [
          bistreRow([
            bistrePanel(
              theme.accentWax.withValues(alpha: theme.isDark ? 0.16 : 0.10),
              radius: BistreRadius.full,
              padding: const EdgeInsetsDirectional.all(6),
              child: BistreUiIcon.assistant.glyph(14, theme.accentWax),
            ),
            InkText.label(
              assistantName,
              color: theme.inkSecondary,
              singleLine: true,
            ).flexible,
          ], spacing: BistreSpacing.s8),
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
                  textDirection: Platform.isWindows ? TextDirection.ltr : null,
                ).flexible,
              ], spacing: 6),
            ),
        ],
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        center: true,
      ),
      const SizedBox(height: BistreSpacing.s12),
      RubricMark(
        padding: BistreSpacing.steb(
          BistreSpacing.s12,
          BistreSpacing.s4,
          BistreSpacing.s8,
          BistreSpacing.s4,
        ),
        child: InkText.title(l10n.t(L10nKey.chatEmptyIntro)),
      ),
      if (showStarters) ...[
        const SizedBox(height: BistreSpacing.s16),
        if (singleCol)
          bistreColumn([
            for (final item in starters)
              _WelcomeStarterCard(
                icon: item.$1,
                title: l10n.t(item.$2),
                onTap: () => controller.insertDraftText(l10n.t(item.$3)),
              ),
          ], spacing: BistreSpacing.s8)
        else
          bistreColumn([
            for (var i = 0; i < starters.length; i += 2)
              bistreRow(
                [
                  _WelcomeStarterCard(
                    icon: starters[i].$1,
                    title: l10n.t(starters[i].$2),
                    onTap: () =>
                        controller.insertDraftText(l10n.t(starters[i].$3)),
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
      ],
    ], start: true);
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
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
            : theme.bgElevated;
        final border = focused
            ? theme.accentBrass
            : hovered
            ? theme.borderControl
            : theme.borderHairline;
        return EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.card,
            borderColor: border,
            borderWidth: focused ? 2 : 1,
            boxShadow: hovered ? theme.cardShadow : null,
          ),
          child: BistreSpacing.xy(12, 10).pad(
            bistreRow(
              [
                bistrePanel(
                  theme.bgSurface,
                  radius: BistreRadius.control,
                  padding: const EdgeInsetsDirectional.all(6),
                  child: icon.glyph(
                    14,
                    hovered ? theme.accentWax : theme.inkSecondary,
                  ),
                ),
                InkText.compact(
                  title,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                ).exp,
              ],
              spacing: 10,
              max: true,
            ),
          ),
        );
      },
    );
  }
}
