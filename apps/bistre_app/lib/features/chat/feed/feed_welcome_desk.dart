import 'dart:async' show unawaited;
import 'dart:math' as math;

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
      <Color>[theme.bgCanvas, theme.bgSurface],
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
            child: _EditorialColophonOrnament(
              giltColor: giltAccent,
              vermilionColor: colophonAccent,
              compact: compact,
              customGlyph: isDefaultAssistant
                  ? null
                  : buildAssistantIconGlyph(
                      context,
                      assistant.iconSlug,
                      size: compact ? 15 : 17,
                      color: colophonAccent,
                    ),
            ),
          ),
          SizedBox(height: compact ? BistreSpacing.s16 : 20),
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
                  _GiltLozenge(color: giltAccent, size: 4.5),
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
          SizedBox(height: compact ? 20 : BistreSpacing.s24),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 65),
            reduceMotionOverride: reduce,
            child: bistreWrap(
              [
                _MastheadActionLink(
                  key: const Key('welcome_entry_assistant'),
                  label: l10n.t(L10nKey.sidebarTabAssistant),
                  leading: buildAssistantIconGlyph(
                    context,
                    assistant?.iconSlug,
                    size: 14,
                    color: colophonAccent,
                  ),
                  accentColor: colophonAccent,
                  onTap: _openAssistants,
                ),
                ValueListenableBuilder<int>(
                  valueListenable: controller.voiceControlsState,
                  builder: (_, _, _) {
                    final active = voice.liveVoiceActive;
                    return _MastheadActionLink(
                      key: const Key('welcome_entry_voice'),
                      label: l10n.t(L10nKey.composerLiveVoicePill),
                      leading: BistreUiIcon.audioLines.glyph(
                        14,
                        active ? colophonAccent : giltAccent,
                      ),
                      accentColor: active ? colophonAccent : giltAccent,
                      active: active,
                      onTap: () => unawaited(voice.toggleLiveVoiceSession()),
                    );
                  },
                ),
              ],
              spacing: BistreSpacing.s24,
              runSpacing: BistreSpacing.s8,
              alignment: WrapAlignment.center,
              center: true,
            ),
          ),
          if (recentFolios.isNotEmpty) ...[
            SizedBox(height: compact ? BistreSpacing.s24 : 36),
            FolioFadeSlide(
              beginOffset: const Offset(0, 0.04),
              fade: true,
              duration: BistreMotion.arriving,
              delay: const Duration(milliseconds: 85),
              reduceMotionOverride: reduce,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 500),
                child: Column(
                  key: const Key('welcome_recent_folios'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(
                            color: theme.reducedEffects
                                ? theme.borderControl
                                : theme.borderHairline.withValues(alpha: 0.7),
                          ),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          bottom: BistreSpacing.s8,
                        ),
                        child: bistreRow(
                          [
                            InkText(
                              l10n.t(L10nKey.chatModelSectionRecent),
                              role: InkTextRole.sectionEyebrow,
                              color: theme.inkMuted,
                              singleLine: true,
                            ).exp,
                            InkText.caption(
                              '0${recentFolios.length}',
                              color: giltAccent,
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
                    const SizedBox(height: BistreSpacing.s4),
                    for (var i = 0; i < recentFolios.length; i++) ...[
                      if (i > 0) const SizedBox(height: 2),
                      _RecentFolioRow(
                        index: i + 1,
                        thread: recentFolios[i],
                        giltColor: giltAccent,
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

class _GiltLozenge extends StatelessWidget {
  const _GiltLozenge({required this.color, this.size = 5.5});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Transform.rotate(
    angle: math.pi / 4,
    child: DecoratedBox(
      decoration: BoxDecoration(color: color),
      child: SizedBox.square(dimension: size),
    ),
  );
}

class _EditorialColophonOrnament extends StatelessWidget {
  const _EditorialColophonOrnament({
    required this.giltColor,
    required this.vermilionColor,
    required this.compact,
    this.customGlyph,
  });

  final Color giltColor, vermilionColor;
  final bool compact;
  final Widget? customGlyph;

  @override
  Widget build(BuildContext context) {
    final wing = ColoredBox(
      color: giltColor.withValues(alpha: 0.42),
      child: SizedBox(width: compact ? 22 : 34, height: 1),
    );
    return bistreRow([
      wing,
      customGlyph ?? _GiltLozenge(color: vermilionColor, size: compact ? 6 : 7),
      wing,
    ], spacing: compact ? 10 : 12);
  }
}

class _MastheadActionLink extends StatelessWidget {
  const _MastheadActionLink({
    super.key,
    required this.label,
    required this.leading,
    required this.accentColor,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final Widget leading;
  final Color accentColor;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hc = theme.reducedEffects;
    return AdaptiveTapTarget(
      child: BistreInteractive(
        onTap: onTap,
        selected: active,
        semanticsLabel: label,
        focusBorderRadius: 0,
        builder: (_, hovered, focused) => DecoratedBox(
          decoration: BoxDecoration(
            border: hc
                ? Border.all(color: theme.borderControl)
                : (active || hovered || focused
                      ? Border(
                          bottom: BorderSide(color: accentColor, width: 1.5),
                        )
                      : null),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 6,
              vertical: 6,
            ),
            child: bistreRow([
              leading,
              InkText.label(
                label,
                color: active || hovered
                    ? theme.inkPrimary
                    : theme.inkSecondary,
                singleLine: true,
              ),
            ], spacing: 6),
          ),
        ),
      ),
    );
  }
}

class _RecentFolioRow extends StatelessWidget {
  const _RecentFolioRow({
    required this.index,
    required this.thread,
    required this.giltColor,
    required this.compact,
    required this.onOpen,
  });

  final int index;
  final EngineThread thread;
  final Color giltColor;
  final bool compact;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = thread.title.trim();
    final ordinal = index.toString().padLeft(2, '0');
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final titleStyle = BistreTypography.editorialTitle(
      theme.inkPrimary,
      config: theme.typography,
      sizeOverride: compact ? 16.0 : 17.5,
      isRtl: isRtl,
    ).copyWith(fontWeight: FontWeight.w400, height: 1.32);
    final timeLabel = thread.updatedAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(thread.updatedAtMs),
          )
        : '';
    final hc = theme.reducedEffects;
    return BistreInteractive(
      onTap: onOpen,
      semanticsLabel: title,
      focusBorderRadius: 0,
      builder: (context, hovered, focused) {
        final active = hovered || focused;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: active ? theme.hoverTint : null,
            border: hc
                ? Border.all(color: theme.borderControl)
                : (active
                      ? BorderDirectional(
                          start: BorderSide(color: theme.accentWax, width: 1.5),
                        )
                      : null),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 44 : 42),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: BistreSpacing.s8,
                vertical: 10,
              ),
              child: bistreRow(
                [
                  InkText.caption(
                    ordinal,
                    color: giltColor,
                    singleLine: true,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                  ),
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textDirection: contentDirection(title),
                    style: titleStyle,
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
                spacing: BistreSpacing.s12,
                max: true,
              ),
            ),
          ),
        );
      },
    );
  }
}
