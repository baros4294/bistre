import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/render_projection_stub.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'More actions opens anchored labeled popover without shrinking header width',
    (t) async {
      final gw = seedTripGateway(
        twoTurns: true,
        meta: const {'model_id': 'test-pro-model'},
      );
      await openChatShell(t, gw, (s) async {
        final assistantPassage = find.byType(PassageItem).last;
        final header = find
            .descendant(
              of: assistantPassage,
              matching: find.byType(LabelControlLayout),
            )
            .first;
        final labelRichText = find
            .descendant(of: header, matching: find.byType(RichText))
            .first;
        final beforeWidth = t.getSize(labelRichText).width;
        final inlineButtonsBefore = find
            .descendant(of: header, matching: find.byType(BistreIconButton))
            .evaluate()
            .length;
        expect(inlineButtonsBefore, lessThanOrEqualTo(5));

        final moreBtn = find
            .descendant(
              of: assistantPassage,
              matching: iconButtonByLabel(s.t(L10nKey.chatActionMore)),
            )
            .first;
        await tapVisible(t, moreBtn);

        expect(find.byType(ContextMenuRow), findsWidgets);
        expect(find.text(s.t(L10nKey.chatActionExcludeContext)), findsOne);
        expect(find.text(s.t(L10nKey.chatActionBranchNewChat)), findsOne);
        expect(find.text(s.t(L10nKey.chatActionCopyPlain)), findsOne);

        final afterWidth = t.getSize(labelRichText).width;
        final inlineButtonsAfter = find
            .descendant(of: header, matching: find.byType(BistreIconButton))
            .evaluate()
            .length;
        expect(afterWidth, closeTo(beforeWidth, 0.5));
        expect(inlineButtonsAfter, inlineButtonsBefore);

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.byType(ContextMenuRow), findsNothing);
      });
    },
  );

  testWidgets('PassageItem overflow popover respects Rust row.actions gating', (
    t,
  ) async {
    final gw = seedTripGateway(meta: const {'model_id': 'test-pro-model'});
    gw.on<EngineRenderProjection>('getThreadRenderProjection', (call) {
      final req = call.arg(0)! as EngineRenderProjectionRequest;
      final base = buildStubRenderProjection(gw, req);
      return EngineRenderProjection(
        schemaVersion: base.schemaVersion,
        threadId: base.threadId,
        visibleNodeCount: base.visibleNodeCount,
        navTurnCount: base.navTurnCount,
        rows: [
          for (final r in base.rows)
            r.kind == 'assistant_turn'
                ? EngineRenderRow(
                    key: r.key,
                    kind: r.kind,
                    nodeId: r.nodeId,
                    parentId: r.parentId,
                    nodeIndex: r.nodeIndex,
                    coveredNodeIds: r.coveredNodeIds,
                    role: r.role,
                    createdAtMs: r.createdAtMs,
                    body: r.body,
                    providerMetaJson: r.providerMetaJson,
                    actions: const <String>['copy', 'pin_reply'],
                    style: r.style,
                  )
                : r,
        ],
      );
    });
    await openChatShell(t, gw, (s) async {
      final moreBtn = iconButtonByLabel(s.t(L10nKey.chatActionMore)).last;
      await tapVisible(t, moreBtn);
      expect(find.text(s.t(L10nKey.chatActionCopy)), findsOne);
      expect(find.text(s.t(L10nKey.chatPinReply)), findsOne);
      expect(find.text(s.t(L10nKey.chatActionTranslate)), findsNothing);
      expect(find.text(s.t(L10nKey.chatActionDelete)), findsNothing);
      expect(find.text(s.t(L10nKey.chatActionBranchNewChat)), findsNothing);
    });
  });
}
