import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);

RecordingStubGateway _multiProviderGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.providers.addAll(<EngineProvider>[
    const EngineProvider(
      id: 'prov_anthropic',
      name: 'Anthropic',
      dialect: 'anthropic',
      baseUrl: 'https://api.anthropic.com',
      defaultModel: 'test-reasoning-model',
      keyHint: '••••8a1f',
      hasApiKey: true,
      isEnabled: true,
      isBuiltin: true,
      useServerStateCache: false,
      iconSlug: 'anthropic',
      createdAtMs: 2,
      updatedAtMs: 2,
    ),
    const EngineProvider(
      id: 'prov_unconfigured',
      name: 'Backup Cloud',
      dialect: 'openai',
      baseUrl: 'https://api.example.invalid/v1',
      defaultModel: 'test-unconfigured-model',
      keyHint: '',
      hasApiKey: false,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 3,
      updatedAtMs: 3,
    ),
  ]);
  return gw;
}

/// ComposerNotice recovery, clipboard redaction, responsive RTL, and interrupted-run tests.
void registerComposerNoticeTests() {
  testWidgets(
    'Copy details copies secret-redacted diagnostic metadata and is hidden on healed notices',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                ?.toString();
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'DiagCopy', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Secret prose');

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.rate_limited',
            detailCode: 'http_429;retry_after_ms=12000;reason=Bearer sk-secret1234567890abcd rejected',
          ),
        );
        await pumpFrames(tester, 2);

        final copyBtn = find.byKey(const Key('composer_notice.copy_details'));
        expect(copyBtn, findsOneWidget);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(
          location: tester.getCenter(find.byType(ComposerNotice)),
        );
        await tester.pumpAndSettle();
        await tester.tap(copyBtn);
        await pumpFrames(tester, 2);

        expect(copied, isNotNull);
        expect(copied, contains('diagnostic=diag.provider.rate_limited'));
        expect(copied, contains('http_429;retry_after_ms=12000'));
        expect(copied, contains('provider_dialect=openai'));
        expect(copied, contains('model='));
        expect(copied, isNot(contains('sk-secret1234567890abcd')));
        expect(copied, isNot(contains('Secret prose')));
        expect(s.controller.toastKey, L10nKey.toastCopied);

        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.request_healed',
            detailCode: 'heal_drop_tools',
          ),
        );
        await pumpFrames(tester, 2);
        expect(copyBtn, findsNothing);
        expect(_btn(s.t(L10nKey.chatFixSwitchModel)), findsNothing);
      });
    },
  );

  testWidgets(
    'ComposerNotice wraps action buttons cleanly on phone 200% text scale and RTL with localized semantics',
    (tester) async {
      for (final (layout, scale, loc) in const [
        (ShellLayout.phone, 2.0, 'en'),
        (ShellLayout.phone, 1.0, 'ar'),
        (ShellLayout.desktop, 1.0, 'vi'),
      ]) {
        final gw = _multiProviderGateway();
        final chat = gw.seedThread(title: 'Responsive', updatedAtMs: 1000);
        gw.seedNode(threadId: chat.id, role: 'user', content: 'Check layout');

        await withShell(
          tester,
          layout: layout,
          scale: scale,
          locale: loc,
          gw: gw,
          (s) async {
            await s.controller.selectThread(chat.id);
            gw.emit(
              DiagnosticRaisedEvent(
                threadId: chat.id,
                key: 'diag.provider.rate_limited',
                detailCode: 'http_429;retry_after_ms=15000',
              ),
            );
            await pumpFrames(tester, 2);

            expect(find.byType(ComposerNotice), findsOneWidget);
            expect(
              find.bySemanticsLabel(
                RegExp(RegExp.escape(s.t(L10nKey.chatFixSwitchModelA11y))),
              ),
              findsOneWidget,
            );
            expect(
              find.bySemanticsLabel(
                RegExp(RegExp.escape(s.t(L10nKey.chatFixCopyDetailsA11y))),
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'interrupted run offers Switch model without Copy details and retries interrupted run on pick',
    (tester) async {
      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'Interrupted', updatedAtMs: 1000);
      final user = gw.seedNode(
        threadId: chat.id,
        role: 'user',
        content: 'Continue draft',
      );
      wireAgentRuns(gw, <EngineAgentRun>[
        makeAgentRun(
          chat.id,
          EngineRunStatus.failed,
          err: 'diag.run.interrupted',
        ),
      ]);

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        await pumpFrames(tester, 2);

        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(_btn(s.t(L10nKey.chatFixSwitchModel)), findsOneWidget);
        expect(
          find.byKey(const Key('composer_notice.copy_details')),
          findsNothing,
        );

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 2);
        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 14);

        expect(find.byType(ComposerNotice), findsNothing);
        expect(s.controller.activeThread?.providerIdOverride, 'prov_anthropic');
        expect(
          s.controller.activeThread?.modelIdOverride,
          'test-reasoning-model',
        );
        expect(
          gw.callsTo('regenerateReply').single.args['userNodeId'],
          user.id,
        );
      });
    },
  );
}
