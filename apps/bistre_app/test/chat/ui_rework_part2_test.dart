import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'desktop shell keeps top bar whisper-quiet and opens ModelPickerPopover with reasoning effort from ComposerModelPill',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        expect(find.byType(HeaderModelSubtitle), findsNothing);
        expect(find.textContaining(' on OpenAI'), findsNothing);
        expect(find.byType(ComposerModelPill), findsOne);
        expect(find.byType(ContextGaugeRing), findsOne);

        final pill = find.byKey(const Key('composer_model_switcher'));
        expect(pill, findsOne);
        await t.tap(pill);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOne);
        expect(find.byKey(const Key('model_picker_reasoning_row')), findsOne);
      });
    },
  );

  testWidgets(
    'phone shell omits top-bar model subtitle and exposes ComposerModelPill inside compact tray',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, (s) async {
        expect(find.byType(HeaderModelSubtitle), findsNothing);
        expect(find.textContaining(' on OpenAI'), findsNothing);

        final moreBtn = find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == s.t(L10nKey.composerToolsShow),
        );
        expect(moreBtn, findsOne);
        await t.tap(moreBtn);
        await t.pumpAndSettle();

        final pill = find.byKey(const Key('composer_model_switcher'));
        expect(pill, findsOne);
        await t.tap(pill);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOne);
        expect(find.byKey(const Key('model_picker_reasoning_row')), findsOne);
      });
    },
  );
}
