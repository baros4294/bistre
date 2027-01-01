import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_context_mentions.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart'
    show ComposerCircleAction;
import 'package:bistre_app/features/chat/composer/composer_trigger_catalog.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart'
    show ComposerTriggerMenu;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

EditableText _composerEditable(WidgetTester tester) =>
    tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('composer_input')),
        matching: find.byType(EditableText),
      ),
    );

Future<void> _sendKey(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  await tester.pump();
}

ComposerAttachment _attachment(String id, String name) => ComposerAttachment(
  id: id,
  name: name,
  mimeType: 'image/png',
  path: '/tmp/$name',
  sizeBytes: 128,
  isImage: true,
);

Future<(FolioController, RecordingStubGateway, BistreLocalizationController)>
_bootController() async {
  final l10n = loadShellCatalogs();
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    isDevEnvironment: true,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  return (ctrl, gw, l10n);
}

void main() {
  testWidgets('rapid Enter or Send taps dispatch once while mentions resolve', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.gate('resolveContextMentions');
    gw.on<EngineResolveContextResponse>(
      'resolveContextMentions',
      (_) => const EngineResolveContextResponse(
        items: <EngineResolvedContextItem>[
          EngineResolvedContextItem(
            kind: 'file',
            target: 'lib/main.dart',
            label: 'lib/main.dart',
            content: 'void main() {}',
          ),
        ],
      ),
    );
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    await tester.tap(find.byKey(const Key('composer_input')));
    await tester.pump();

    final ctrl = _composerEditable(tester).controller;
    const prompt = 'check @file:lib/main.dart please';
    ctrl.value = const TextEditingValue(
      text: prompt,
      selection: TextSelection.collapsed(offset: prompt.length),
    );
    await tester.pump();

    await _sendKey(tester, LogicalKeyboardKey.enter);
    await _sendKey(tester, LogicalKeyboardKey.enter);

    expect(h.controller.composerDraftController.isSubmitting, isTrue);
    expect(find.byKey(const Key('composer_input')), findsOneWidget);
    final sendFinder = find.byKey(const ValueKey('composer_send'));
    expect(tester.widget<ComposerCircleAction>(sendFinder).onPressed, isNull);

    await tester.tap(sendFinder);
    await tester.tap(sendFinder);
    await tester.pump();

    expect(gw.callsTo('resolveContextMentions').length, 1);

    gw.release('resolveContextMentions');
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    expect(h.controller.composerDraftController.isSubmitting, isFalse);
    expect(gw.callsTo('sendAndStreamReplyWithContext').length, 1);
    expect(gw.callsTo('enqueueSteering').length, 0);
    expect(ctrl.text, isEmpty);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });

  test('in-flight send removes only snapshotted attachment IDs', () async {
    final (ctrl, gw, _) = await _bootController();
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    final tid = ctrl.activeThread!.id;
    ctrl.media.addAttachmentFor(
      tid,
      _attachment('att-a', 'first.png'),
      maxAttachments: 10,
      maxImages: 10,
    );
    gw.gate('sendAndStreamReplyWithAttachments');

    final pending = ctrl.composerDraftController.submitPassage('send first');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.composerDraftController.isSubmitting, isTrue);

    ctrl.media.addAttachmentFor(
      tid,
      _attachment('att-b', 'second.png'),
      maxAttachments: 10,
      maxImages: 10,
    );

    gw.release('sendAndStreamReplyWithAttachments');
    expect(await pending, isTrue);
    expect(ctrl.composerDraftController.isSubmitting, isFalse);
    expect(ctrl.media.attachmentsFor(tid).map((a) => a.id).toList(), <String>[
      'att-b',
    ]);
  });

  test('in-flight steer removes only snapshotted attachment IDs', () async {
    final (ctrl, gw, _) = await _bootController();
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    final tid = ctrl.activeThread!.id;
    gw.emit(RunStartedEvent(threadId: tid, nodeId: 'run-node-1'));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.isThreadStreaming(tid), isTrue);

    ctrl.media.addAttachmentFor(
      tid,
      _attachment('att-a', 'first.png'),
      maxAttachments: 10,
      maxImages: 10,
    );
    gw.on<EngineSteeringMessage>(
      'enqueueSteering',
      (_) => EngineSteeringMessage(
        id: 'steer-1',
        threadId: tid,
        content: 'steer run',
        status: 'pending',
        lane: 'steer',
        createdAtMs: 1,
      ),
    );
    gw.gate('enqueueSteering');

    final pending = ctrl.composerDraftController.submitPassage('steer run');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.composerDraftController.isSubmitting, isTrue);

    ctrl.media.addAttachmentFor(
      tid,
      _attachment('att-b', 'second.png'),
      maxAttachments: 10,
      maxImages: 10,
    );

    gw.release('enqueueSteering');
    expect(await pending, isTrue);
    expect(ctrl.composerDraftController.isSubmitting, isFalse);
    expect(ctrl.media.attachmentsFor(tid).map((a) => a.id).toList(), <String>[
      'att-b',
    ]);
  });

  testWidgets('failed send releases lock while preserving draft', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.on<EngineNode>(
      'sendAndStreamReplyWithAttachments',
      (_) => throw StateError('diag.provider.network'),
    );
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    final tid = h.controller.activeThread!.id;
    h.controller.media.addAttachmentFor(
      tid,
      _attachment('att-retry', 'retry.png'),
      maxAttachments: 10,
      maxImages: 10,
    );
    h.controller.notify(StoreMask.media);
    await tester.pump();

    await tester.tap(find.byKey(const Key('composer_input')));
    await tester.pump();
    final ctrl = _composerEditable(tester).controller;
    const draft = 'retry this message';
    ctrl.value = const TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
    await tester.pump();

    await _sendKey(tester, LogicalKeyboardKey.enter);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    expect(h.controller.composerDraftController.isSubmitting, isFalse);
    expect(ctrl.text, draft);
    expect(
      h.controller.media.attachmentsFor(tid).map((a) => a.id).toList(),
      <String>['att-retry'],
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });

  test(
    'mention codec round-trips special paths from trigger catalog',
    () async {
      final (ctrl, gw, l10n) = await _bootController();
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      const paths = <String>[
        'lib/main.dart',
        'src/routes/[id]/my file (1).tsx',
        'docs/v2 {draft}/notes.md',
        'quotes/say "hi" (now).txt',
        'nested/dir with spaces/sub [0]/item.dart',
      ];
      ctrl.threadStore.workspaceEntriesRoot = ctrl.workspaceRootPath.trim();
      ctrl.threadStore.workspaceEntries = <(String, bool)>[
        for (final p in paths) (p, false),
        ('src/routes/[id]', true),
        ('lib/features', true),
      ];

      final items = buildComposerTriggerItems('@', '', l10n, ctrl);
      for (final path in paths) {
        final item = items.firstWhere((e) => e.label == '@file:$path');
        final parsed = parseComposerContextMentions('check ${item.token}now');
        expect(parsed, <EngineContextMentionRequest>[
          EngineContextMentionRequest(kind: 'file', target: path),
        ]);
      }

      final quotedDir = items.firstWhere(
        (e) => e.label == '@file:src/routes/[id]',
      );
      expect(quotedDir.token, '@file:"src/routes/[id]/"');
      expect(quotedDir.cursorOffset, quotedDir.token.length - 1);

      final simpleDir = items.firstWhere(
        (e) => e.label == '@file:lib/features',
      );
      expect(simpleDir.token, '@file:lib/features/');
      expect(simpleDir.cursorOffset, simpleDir.token.length);

      final mixed = parseComposerContextMentions(
        'use @file:"my file (1).tsx" with @file:lib/main.dart. @diff @memory @thread:t-1 @mcp:srv',
      );
      expect(mixed, const <EngineContextMentionRequest>[
        EngineContextMentionRequest(kind: 'file', target: 'my file (1).tsx'),
        EngineContextMentionRequest(kind: 'file', target: 'lib/main.dart'),
        EngineContextMentionRequest(kind: 'diff'),
        EngineContextMentionRequest(kind: 'memory'),
        EngineContextMentionRequest(kind: 'thread', target: 't-1'),
        EngineContextMentionRequest(kind: 'mcp', target: 'srv'),
      ]);
    },
  );

  testWidgets('quoted directory completion places caret before closing quote', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);
    h.controller.threadStore
      ..workspaceEntriesRoot = h.controller.workspaceRootPath.trim()
      ..workspaceEntries = const <(String, bool)>[('src/routes/[id]', true)]
      ..notify();

    await tester.tap(find.byKey(const Key('composer_input')));
    await tester.pump();

    final ctrl = _composerEditable(tester).controller;
    ctrl.value = const TextEditingValue(
      text: '@file:routes',
      selection: TextSelection.collapsed(offset: 12),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(find.byType(ComposerTriggerMenu), findsOneWidget);

    await _sendKey(tester, LogicalKeyboardKey.enter);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    expect(ctrl.text, '@file:"src/routes/[id]/"');
    expect(ctrl.selection, const TextSelection.collapsed(offset: 23));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });
}
