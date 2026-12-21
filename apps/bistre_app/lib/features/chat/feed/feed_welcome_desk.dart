import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart' show ReadingColumn;
import 'provider_quick_setup_card.dart';

/// Quiet empty-chat desk resting gently above the centered composer, or the inline
/// quick-setup card shown when no provider is configured yet.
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
    final needsSetup = !controller.hasConfiguredProvider;
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        controller: scrollController,
        padding: EdgeInsetsDirectional.fromSTEB(
          0,
          needsSetup
              ? (isPhone ? BistreSpacing.s16 : BistreSpacing.s32)
              : (isPhone ? BistreSpacing.s16 : BistreSpacing.s24),
          0,
          BistreSpacing.s24,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: (constraints.maxHeight - BistreSpacing.s32).clamp(
              0.0,
              double.infinity,
            ),
          ),
          child: Align(
            alignment: needsSetup
                ? AlignmentDirectional.topCenter
                : AlignmentDirectional.bottomCenter,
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
                  if (needsSetup) ...[
                    const SizedBox(height: BistreSpacing.s24),
                    ProviderQuickSetupCard(
                      controller: controller,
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
