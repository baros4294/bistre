import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../assistants/assistant_icon_catalog.dart';
import '../../onboarding/onboarding_setup_view.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart' show ReadingColumn;

/// Quiet empty-chat welcome canvas resting above the bottom-anchored composer,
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
    return LayoutBuilder(
      builder: (context, constraints) {
        final pad = widget.isPhone ? BistreSpacing.s16 : BistreSpacing.s24;
        final vPad = widget.needsSetup ? pad * 2 : pad + BistreSpacing.s16;
        final minHeight = (constraints.maxHeight - vPad).clamp(
          0.0,
          double.infinity,
        );
        final compact = widget.isPhone || constraints.maxWidth < 520;
        if (_cached != null &&
            _lastCompact == compact &&
            _lastMinHeight == minHeight) {
          return _cached!;
        }
        _lastCompact = compact;
        _lastMinHeight = minHeight;
        final content = widget.needsSetup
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
                  ),
                ),
              );
        _cached = SingleChildScrollView(
          controller: widget.scrollController,
          padding: widget.needsSetup
              ? BistreSpacing.xy(pad, pad)
              : BistreSpacing.steb(0, pad, 0, BistreSpacing.s16),
          child: content
              .align(AlignmentDirectional.center)
              .constrain(minHeight: minHeight),
        );
        return _cached!;
      },
    );
  }
}

class _FolioWelcomeCanvas extends StatelessWidget {
  const _FolioWelcomeCanvas({required this.controller, required this.compact});

  final FolioController controller;
  final bool compact;

  String _workspaceLabel() {
    final root = controller.workspaceRootPath.trim();
    if (root.isEmpty) return '';
    final parts = root.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
    return parts.isEmpty ? root : parts.last;
  }

  List<EngineThread> _recentFolios() {
    final activeId = controller.activeThread?.id;
    final candidates = <EngineThread>[
      for (final t in controller.threads)
        if (t.id != activeId && t.title.trim().isNotEmpty) t,
    ]..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return candidates.length > 3 ? candidates.sublist(0, 3) : candidates;
  }

  void _openAssistants() {
    controller.setSidebarTab(SidebarTab.assistant);
    if (!controller.sidebarOpen) controller.toggleSidebar();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final assistant = controller.activeAssistant;
    final rawName = assistant?.name.trim() ?? '';
    final isDefaultAssistant =
        assistant == null ||
        (assistant.id == 'default_assistant' &&
            (rawName.isEmpty || rawName == 'Default'));
    final assistantLabel = isDefaultAssistant
        ? l10n.t(L10nKey.settingsAssistantsPermDefault)
        : rawName;
    final headline = isDefaultAssistant ? l10n.t(L10nKey.appTitle) : rawName;
    final roleSubtitle = isDefaultAssistant
        ? ''
        : assistant.roleSubtitle.trim();
    final workspace = _workspaceLabel();
    final recentFolios = _recentFolios();
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: controller.reduceMotionOverride,
    );
    final colophonAccent = BistreAccentOption.readableInk(
      theme.accentWax,
      <Color>[theme.bgSurface, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final giltAccent = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[theme.bgCanvas, theme.bgSurface],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final colophonLabel = roleSubtitle.isNotEmpty
        ? roleSubtitle
        : assistantLabel;
    final voice = controller.voiceController;

    return FocusTraversalGroup(
      child: Column(
        key: const Key('folio_welcome_canvas'),
        mainAxisSize: MainAxisSize.min,
        children: [
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            reduceMotionOverride: reduce,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgSurface,
                borderRadius: BistreRadius.surface,
                border: theme.reducedEffects
                    ? Border.all(color: theme.borderControl)
                    : null,
              ),
              child: SizedBox.square(
                dimension: compact ? 42 : 48,
                child: Center(
                  child: buildAssistantIconGlyph(
                    context,
                    assistant?.iconSlug,
                    size: compact ? 20 : 22,
                    color: colophonAccent,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(height: compact ? BistreSpacing.s12 : BistreSpacing.s16),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 25),
            reduceMotionOverride: reduce,
            child: InkText.editorial(
              headline,
              role: compact
                  ? InkTextRole.editorialTitle
                  : InkTextRole.editorialDisplay,
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: BistreSpacing.s8),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 45),
            reduceMotionOverride: reduce,
            child: bistreWrap(
              [
                InkText(
                  colophonLabel,
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkSecondary,
                  singleLine: true,
                ),
                if (workspace.isNotEmpty) ...[
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: giltAccent,
                      shape: BoxShape.circle,
                    ),
                    child: const SizedBox.square(dimension: 4),
                  ),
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
          ),
          const SizedBox(height: BistreSpacing.s24),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 65),
            reduceMotionOverride: reduce,
            child: bistreWrap(
              [
                EngravedButton(
                  key: const Key('welcome_entry_assistant'),
                  label: l10n.t(L10nKey.sidebarTabAssistant),
                  leading: buildAssistantIconGlyph(
                    context,
                    assistant?.iconSlug,
                    size: 14,
                    color: colophonAccent,
                  ),
                  tonal: true,
                  borderless: !theme.reducedEffects,
                  compact: true,
                  onPressed: _openAssistants,
                ),
                ValueListenableBuilder<int>(
                  valueListenable: controller.voiceControlsState,
                  builder: (_, _, _) {
                    final active = voice.liveVoiceActive;
                    return EngravedButton(
                      key: const Key('welcome_entry_voice'),
                      label: l10n.t(L10nKey.composerLiveVoicePill),
                      icon: BistreUiIcon.audioLines,
                      iconSize: 14,
                      iconColor: active ? colophonAccent : giltAccent,
                      tonal: true,
                      borderless: !theme.reducedEffects,
                      compact: true,
                      selected: active,
                      onPressed: () =>
                          unawaited(voice.toggleLiveVoiceSession()),
                    );
                  },
                ),
              ],
              spacing: BistreSpacing.s8,
              runSpacing: BistreSpacing.s8,
              alignment: WrapAlignment.center,
              center: true,
            ),
          ),
          if (recentFolios.isNotEmpty) ...[
            const SizedBox(height: BistreSpacing.s24),
            FolioFadeSlide(
              beginOffset: const Offset(0, 0.04),
              fade: true,
              duration: BistreMotion.arriving,
              delay: const Duration(milliseconds: 85),
              reduceMotionOverride: reduce,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Column(
                  key: const Key('welcome_recent_folios'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsetsDirectional.only(
                        start: BistreSpacing.s12,
                        bottom: BistreSpacing.s8,
                      ),
                      child: InkText(
                        l10n.t(L10nKey.chatModelSectionRecent),
                        role: InkTextRole.sectionEyebrow,
                        color: theme.inkMuted,
                        singleLine: true,
                      ),
                    ),
                    for (var i = 0; i < recentFolios.length; i++) ...[
                      if (i > 0) const SizedBox(height: BistreSpacing.s4),
                      _RecentFolioRow(
                        thread: recentFolios[i],
                        compact: compact,
                        onOpen: () => unawaited(
                          controller.selectThread(recentFolios[i].id),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RecentFolioRow extends StatelessWidget {
  const _RecentFolioRow({
    required this.thread,
    required this.compact,
    required this.onOpen,
  });

  final EngineThread thread;
  final bool compact;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = thread.title.trim();
    final timeLabel = thread.updatedAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(thread.updatedAtMs),
          )
        : '';
    return BistreInteractive(
      onTap: onOpen,
      semanticsLabel: title,
      focusBorderRadius: BistreRadius.r10,
      builder: (context, hovered, focused) {
        final fill = (hovered || focused)
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
            : theme.bgSurface;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BistreRadius.card,
            border: theme.reducedEffects
                ? Border.all(color: theme.borderControl)
                : null,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 44 : 38),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: BistreSpacing.s12,
                vertical: BistreSpacing.s8,
              ),
              child: bistreRow(
                [
                  BistreUiIcon.document.glyph(14, theme.accentBrass),
                  InkText.compact(
                    title,
                    color: theme.inkPrimary,
                    singleLine: true,
                    textDirection: contentDirection(title),
                  ).exp,
                  if (timeLabel.isNotEmpty)
                    InkText.caption(
                      timeLabel,
                      color: theme.inkMuted,
                      singleLine: true,
                      tabularFigures: true,
                      textDirection: TextDirection.ltr,
                    ),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
            ),
          ),
        );
      },
    );
  }
}
