import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerComposerNoticeFixTests() {
  testWidgets(
    'ComposerNotice maps all 10 previously unmapped actionable diagnostic keys and routes diag.mcp.request_failed without Switch model',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Diag Fixes');
      gw.seedNode(threadId: thread.id, role: 'user', content: 'Hi');
      gw.seedNode(threadId: thread.id, role: 'assistant', content: 'Partial');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.bootstrap('memory');
      await ctrl.selectThread(thread.id);
      final l10n = await pumpFresh(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ComposerNotice(controller: ctrl),
        ),
      );
      final notice = find.byType(ComposerNotice);
      Finder noticeBtn(L10nKey k) => find.descendant(
        of: notice,
        matching: find.widgetWithText(EngravedButton, l10n.t(k)),
      );
      final labels = {
        'storage': L10nKey.chatFixStorage,
        'prov': L10nKey.settingsTabProviders,
        'ws': L10nKey.chatFixWorkspaceFolders,
        'perm': L10nKey.chatFixToolPermissions,
        'sync': L10nKey.chatFixSyncSettings,
        'mcp': L10nKey.chatFixMcpServers,
      };
      for (final row in const [
        'diag.storage.disk_full|storage|updates|updates.db_size',
        'diag.storage.search_index_corrupt|storage|updates|updates.db_size',
        'diag.crypto.vault_unavailable|prov|providers|providers.enabled',
        'diag.network.destination_blocked|prov|providers|providers.base_url',
        'diag.tool.path_denied|ws|agent|agent.workspace_dir',
        'diag.tool.tier_blocked|perm|agent|agent.permissions',
        'diag.tool.approval_required|perm|agent|agent.permissions',
        'diag.sync.conflict|sync|updates|updates.sync',
        'diag.sync.failed|sync|updates|updates.sync',
        'diag.mcp.request_failed|mcp|agent|agent.mcp',
      ]) {
        final [diagKey, lbl, tabName, anchor] = row.split('|');
        ctrl.session.setDiagnosticFor(null, diagKey);
        ctrl.notify();
        await t.pump();
        final btn = noticeBtn(labels[lbl]!);
        expect(btn, findsOneWidget, reason: 'missing fix for $diagKey');
        if (diagKey == 'diag.mcp.request_failed') {
          expect(noticeBtn(L10nKey.chatFixSwitchModel), findsNothing);
        }
        await t.tap(btn);
        final actual =
            '${ctrl.settingsOpen}:${ctrl.settingsTab.name}:${ctrl.prefs.pendingSettingsAnchorKey}';
        expect(actual, 'true:$tabName:$anchor', reason: 'wrong $diagKey');
        ctrl.closeSettings();
      }
      ctrl.session.setDiagnosticFor(null, 'diag.run.step_limit_reached');
      ctrl.notify();
      await t.pump();
      await t.tap(noticeBtn(L10nKey.chatActionContinue));
      await t.pump();
      expect(ctrl.lastDiagnosticKey, isNull);
    },
  );

  testWidgets(
    'FolioComposer omits horizontal divider between text input and toolbar on desktop focus and phone tray',
    (t) async {
      await withShell(t, (s) async {
        final input = find.byKey(const Key('composer_input'));
        final editable = t.widget<EditableText>(
          find.descendant(of: input, matching: find.byType(EditableText)),
        );
        editable.focusNode.requestFocus();
        await t.pumpAndSettle();
        expect(editable.focusNode.hasFocus, isTrue);

        final theme = BistreTheme.of(t.element(find.byType(FolioComposer)));
        final foregroundBottomStroke = find.descendant(
          of: input,
          matching: find.byWidgetPredicate((w) {
            if (w is! DecoratedBox ||
                w.position != DecorationPosition.foreground) {
              return false;
            }
            final dec = w.decoration;
            return dec is BoxDecoration &&
                dec.border is Border &&
                (dec.border! as Border).bottom.width > 0;
          }),
        );
        expect(foregroundBottomStroke, findsNothing);
        expect(
          find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(FolioDivider),
          ),
          findsNothing,
        );
        final outerFocusBorder = find.descendant(
          of: find.byType(FolioComposer),
          matching: find.byWidgetPredicate((w) {
            if (w is! DecoratedBox) return false;
            final dec = w.decoration;
            if (dec is! BoxDecoration || dec.border is! Border) return false;
            final b = dec.border! as Border;
            return b.top.color == theme.accentBrass && b.top.width == 1.5;
          }),
        );
        expect(outerFocusBorder, findsOneWidget);
      });

      await withShell(t, layout: ShellLayout.phone, (s) async {
        await t.tap(iconButtonByLabel(s.t(L10nKey.composerToolsShow)));
        await t.pumpAndSettle();
        expect(find.byType(ComposerToolsControl).hitTestable(), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(FolioDivider),
          ),
          findsNothing,
        );
      });
    },
  );
}
