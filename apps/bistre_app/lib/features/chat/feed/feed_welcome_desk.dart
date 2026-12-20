import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart' show ReadingColumn;

/// Quiet empty-chat desk resting gently above the centered composer, plus the single
/// setup card shown when no provider is configured yet.
class FolioWelcomeDesk extends StatelessWidget {
  const FolioWelcomeDesk({
    super.key,
    required this.scrollController,
    required this.controller,
  });

  final ScrollController scrollController;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isPhone = isPhoneWidth(context);
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        controller: scrollController,
        padding: EdgeInsetsDirectional.fromSTEB(
          0,
          isPhone ? BistreSpacing.s16 : BistreSpacing.s24,
          0,
          BistreSpacing.s16,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: (constraints.maxHeight - BistreSpacing.s32).clamp(
              0.0,
              double.infinity,
            ),
          ),
          child: Align(
            alignment: AlignmentDirectional.bottomCenter,
            child: ReadingColumn(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DecoratedBox(
                    decoration: rubricMark(theme),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        BistreSpacing.s12,
                        BistreSpacing.s4,
                        BistreSpacing.s8,
                        BistreSpacing.s4,
                      ),
                      child: InkText(
                        l10n.t(L10nKey.chatEmptyIntro),
                        role: InkTextRole.titleMedium,
                      ),
                    ),
                  ),
                  if (!controller.hasConfiguredProvider) ...[
                    const SizedBox(height: BistreSpacing.s16),
                    ProviderSetupBanner(
                      onOpenProviders: () =>
                          controller.openSettings(SettingsTab.providers),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Calm single-CTA provider setup card shown on the empty desk before a provider is ready.
class ProviderSetupBanner extends StatelessWidget {
  const ProviderSetupBanner({super.key, required this.onOpenProviders});

  final VoidCallback onOpenProviders;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return FolioSurface(
      tone: FolioTone.elevated,
      customBorderRadius: BistreRadius.surface,
      boxShadow: theme.cardShadow,
      padding: const EdgeInsetsDirectional.fromSTEB(20, 18, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              BistreIcon(BistreUiIcon.key, size: 16, color: theme.accentBrass),
              const SizedBox(width: 9),
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.providerSetupTitle),
                  role: InkTextRole.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          InkText(
            l10n.t(L10nKey.providerSetupBody),
            role: InkTextRole.bodyCompact,
            color: theme.inkSecondary,
          ),
          const SizedBox(height: 14),
          EngravedButton(
            label: l10n.t(L10nKey.providerSetupCta),
            primary: true,
            compact: true,
            leading: BistreIcon(
              BistreUiIcon.key,
              size: 13,
              color: theme.onAccentWax,
            ),
            onPressed: onOpenProviders,
          ),
        ],
      ),
    );
  }
}
