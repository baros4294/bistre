import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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
                onOpenProviders: () => widget.controller.settingsController
                    .openSettings(SettingsTab.providers),
              ).constrain(maxWidth: 960)
            : ReadingColumn(
                child: _FolioWelcomeCanvas(
                  controller: widget.controller,
                  compact: compact,
                ),
              );
        final scroll = SingleChildScrollView(
          controller: widget.scrollController,
          padding: widget.needsSetup
              ? BistreSpacing.xy(pad, pad)
              : BistreSpacing.steb(0, pad, 0, BistreSpacing.s16),
          child: content
              .align(AlignmentDirectional.center)
              .constrain(minHeight: minHeight),
        );
        _cached = widget.needsSetup
            ? BistrePaperAtmosphere(
                baseColor: BistreTheme.of(context).bgSurface,
                child: scroll,
              )
            : scroll;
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
        : (assistant.roleSubtitle.trim());
    final workspace = _workspaceLabel();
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
    final colophonLabel = roleSubtitle.isNotEmpty
        ? roleSubtitle
        : (assistantLabel.toLowerCase() == headline.toLowerCase()
              ? ''
              : assistantLabel);
    final showColophonRow = colophonLabel.isNotEmpty || workspace.isNotEmpty;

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
            child: bistreRow([
              ColoredBox(
                color: hairline,
                child: const SizedBox(width: 36, height: 1),
              ),
              isDefaultAssistant
                  ? BistreUiIcon.bistreMark.glyph(30, colophonAccent)
                  : buildAssistantIconGlyph(
                      context,
                      assistant.iconSlug,
                      size: 24,
                      color: colophonAccent,
                    ),
              ColoredBox(
                color: hairline,
                child: const SizedBox(width: 36, height: 1),
              ),
            ], spacing: 14),
          ),
          const SizedBox(height: BistreSpacing.s12),
          FolioFadeSlide(
            beginOffset: const Offset(0, 0.04),
            fade: true,
            duration: BistreMotion.arriving,
            delay: const Duration(milliseconds: 30),
            reduceMotionOverride: reduce,
            child: InkText(
              headline,
              role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
              textAlign: TextAlign.center,
              isHeader: true,
            ),
          ),
          if (showColophonRow) ...[
            const SizedBox(height: BistreSpacing.s12),
            FolioFadeSlide(
              beginOffset: const Offset(0, 0.04),
              fade: true,
              duration: BistreMotion.arriving,
              delay: const Duration(milliseconds: 55),
              reduceMotionOverride: reduce,
              child: bistreWrap(
                [
                  if (colophonLabel.isNotEmpty)
                    InkText(
                      colophonLabel,
                      role: InkTextRole.sectionEyebrow,
                      color: theme.inkSecondary,
                      singleLine: true,
                    ),
                  if (colophonLabel.isNotEmpty && workspace.isNotEmpty)
                    ColoredBox(
                      color: hairline,
                      child: const SizedBox(width: 1, height: 11),
                    ),
                  if (workspace.isNotEmpty)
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
                spacing: BistreSpacing.s8,
                runSpacing: BistreSpacing.s4,
                alignment: WrapAlignment.center,
                center: true,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
