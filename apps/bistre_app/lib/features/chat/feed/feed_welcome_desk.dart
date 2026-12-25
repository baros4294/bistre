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
Widget buildFolioWelcomeDesk(
  BuildContext context, {
  required ScrollController scrollController,
  required FolioController controller,
}) {
  final l10n = BistreLocalizations.of(context);
  final isPhone = isPhoneWidth(context);
  final needsSetup = !controller.hasConfiguredProvider;
  return LayoutBuilder(
    builder: (context, constraints) {
      final minHeight = (constraints.maxHeight - BistreSpacing.s32).clamp(
        0.0,
        double.infinity,
      );
      if (needsSetup) {
        return SingleChildScrollView(
          controller: scrollController,
          padding: BistreSpacing.xy(
            isPhone ? BistreSpacing.s16 : BistreSpacing.s24,
            isPhone ? BistreSpacing.s16 : BistreSpacing.s24,
          ),
          child:
              ProviderQuickSetupCard(
                    key: const ValueKey('first_run_setup_card'),
                    controller: controller,
                    onOpenProviders: () =>
                        controller.openSettings(SettingsTab.providers),
                  )
                  .constrain(maxWidth: 620)
                  .align(AlignmentDirectional.center)
                  .constrain(minHeight: minHeight),
        );
      }
      return SingleChildScrollView(
        controller: scrollController,
        padding: BistreSpacing.steb(
          0,
          isPhone ? BistreSpacing.s16 : BistreSpacing.s24,
          0,
          BistreSpacing.s24,
        ),
        child:
            ReadingColumn(
                  child: RubricMark(
                    padding: BistreSpacing.steb(
                      BistreSpacing.s12,
                      BistreSpacing.s4,
                      BistreSpacing.s8,
                      BistreSpacing.s4,
                    ),
                    child: InkText.title(l10n.t(L10nKey.chatEmptyIntro)),
                  ),
                )
                .align(AlignmentDirectional.bottomCenter)
                .constrain(minHeight: minHeight),
      );
    },
  );
}
