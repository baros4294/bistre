import 'dart:async';
import 'dart:io';

import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Future<void> _ensureMathFont(WidgetTester tester) async {
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(file.readAsBytesSync()),
      ),
    );
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pump();
}

const _kUnmappedDiagCases = <(String, L10nKey, SettingsTab, String)>[
  (
    'diag.storage.disk_full',
    L10nKey.chatFixStorage,
    SettingsTab.updates,
    'updates.db_size',
  ),
  (
    'diag.storage.search_index_corrupt',
    L10nKey.chatFixStorage,
    SettingsTab.updates,
    'updates.db_size',
  ),
  (
    'diag.crypto.vault_unavailable',
    L10nKey.settingsTabProviders,
    SettingsTab.providers,
    'providers.enabled',
  ),
  (
    'diag.network.destination_blocked',
    L10nKey.settingsTabProviders,
    SettingsTab.providers,
    'providers.base_url',
  ),
  (
    'diag.tool.path_denied',
    L10nKey.chatFixWorkspaceFolders,
    SettingsTab.agent,
    'agent.workspace_dir',
  ),
  (
    'diag.tool.tier_blocked',
    L10nKey.chatFixToolPermissions,
    SettingsTab.agent,
    'agent.permissions',
  ),
  (
    'diag.tool.approval_required',
    L10nKey.chatFixToolPermissions,
    SettingsTab.agent,
    'agent.permissions',
  ),
  (
    'diag.sync.conflict',
    L10nKey.chatFixSyncSettings,
    SettingsTab.updates,
    'updates.sync',
  ),
  (
    'diag.sync.failed',
    L10nKey.chatFixSyncSettings,
    SettingsTab.updates,
    'updates.sync',
  ),
];

void main() {
  testWidgets(
    'sidebar context menu opens exact thread in split view on wide desktop and hides on narrow viewport',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(
        title: 'API migration plan',
        updatedAtMs: 3000,
      );
      final target = gw.seedThread(
        title: 'SQLite WAL locking',
        updatedAtMs: 2000,
      );
      gw.seedNode(
        threadId: target.id,
        role: 'assistant',
        content: 'WAL allows concurrent readers.',
      );

      await withShell(t, gw: gw, (s) async {
        final side = find.byType(FolioSidebar);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        await t.tap(targetRow, buttons: kSecondaryButton);
        await pumpFrames(t);

        final openInSplit = find.text(s.t(L10nKey.threadOpenInSplitView));
        expect(openInSplit, findsOneWidget);
        await tapVisible(t, openInSplit);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, target.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.textContaining('WAL allows concurrent readers.'),
          ),
          findsOneWidget,
        );
      });

      final narrowGw = RecordingStubGateway(seedConnectedOpenAi: true);
      narrowGw.seedThread(title: 'API migration plan', updatedAtMs: 3000);
      narrowGw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 2000);
      await withShell(t, gw: narrowGw, (s) async {
        t.view.physicalSize = const Size(820, 800);
        await t.pumpAndSettle();
        final side = find.byType(FolioSidebar);
        expect(t.widget<FolioSidebar>(side).canSplitView, isFalse);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        final menu = t.widget<ContextMenuRegion>(
          find.ancestor(
            of: targetRow,
            matching: find.byType(ContextMenuRegion),
          ),
        );
        final labels = menu.entries.map((e) => e.label).toList();
        expect(labels, contains(s.t(L10nKey.threadRename)));
        expect(labels, isNot(contains(s.t(L10nKey.threadOpenInSplitView))));
      });
    },
  );

  testWidgets(
    'CommandPalette opens split view, header BistreDropdown switches thread, and close button uses shellClose',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(title: 'Primary thread', updatedAtMs: 3000);
      final second = gw.seedThread(title: 'Second thread', updatedAtMs: 2000);
      final third = gw.seedThread(title: 'Third thread', updatedAtMs: 1000);
      gw.seedNode(
        threadId: second.id,
        role: 'assistant',
        content: 'Second body text',
      );
      gw.seedNode(
        threadId: third.id,
        role: 'assistant',
        content: 'Third body text',
      );

      await withShell(t, gw: gw, (s) async {
        // Open Split View via CommandPalette (Ctrl+K).
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyK);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.paletteSplitView)));
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        expect(pane, findsOneWidget);
        expect(s.controller.splitSecondaryThreadId, second.id);

        // Switch secondary thread via header BistreDropdown without changing primary thread.
        final dropdown = find.descendant(
          of: pane,
          matching: find.byType(BistreDropdown<String>),
        );
        expect(dropdown, findsOneWidget);
        await tapVisible(t, dropdown);
        await pumpFrames(t);
        await tapVisible(
          t,
          find.descendant(
            of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
            matching: find.text('Third thread'),
          ),
        );
        await pumpFrames(t);

        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, third.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: pane,
            matching: find.textContaining('Third body text'),
          ),
          findsOneWidget,
        );

        // Unknown thread ID fails closed without changing state.
        s.controller.setSplitSecondaryThread('non-existent-thread');
        expect(s.controller.splitSecondaryThreadId, third.id);

        // Close button exposes shellClose semantics label and closes split view.
        final closeBtn = find.descendant(
          of: pane,
          matching: find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.icon == BistreUiIcon.close &&
                w.semanticsLabel == s.t(L10nKey.shellClose),
          ),
        );
        expect(closeBtn, findsOneWidget);
        await tapVisible(t, closeBtn);
        await pumpFrames(t);
        expect(s.controller.splitViewOpen, isFalse);
        expect(find.byType(SplitSecondaryPane), findsNothing);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane renders Markdown with copy/save wiring, respects UiDisplayPrefs, and enables SelectableRegion',
    (t) async {
      await _ensureMathFont(t);
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>?;
              copied.add(args?['text'] as String? ?? '');
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final ref = gw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 1000);
      final userNode = gw.seedNode(
        threadId: ref.id,
        role: 'user',
        content: '**SQLITE_BUSY** question',
      );
      gw.seedNode(
        threadId: ref.id,
        parentId: userNode.id,
        role: 'assistant',
        content:
            '## Recommended WAL Configuration\n\n'
            '- Journal mode: WAL\n\n'
            'See [SQLite docs](https://sqlite.org/wal.html) and \$x^2\$.\n\n'
            '| Pragma | Value |\n|---|---|\n| mode | WAL |\n\n'
            '```sql\nPRAGMA journal_mode=WAL;\n```',
      );

      await withShell(t, gw: gw, (s) async {
        s.controller.setSplitSecondaryThread(ref.id);
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        final selectable = find.descendant(
          of: pane,
          matching: find.byType(SelectableRegion),
        );
        expect(selectable, findsOneWidget);
        expect(
          t.widget<SelectableRegion>(selectable).selectionControls,
          isA<BistreSelectionControls>(),
        );

        final mdFinder = find.descendant(
          of: pane,
          matching: find.byType(MarkdownFolioView),
        );
        expect(mdFinder, findsNWidgets(2));
        final firstMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(firstMd.renderMath, isTrue);
        expect(firstMd.foldCodeBlocks, isFalse);
        expect(firstMd.onSaveCode, isNotNull);
        expect(firstMd.onOpenLink, isNotNull);

        // Copy code button inside secondary pane copies the fenced SQL block.
        final copyCodeBtn = find.descendant(
          of: pane,
          matching: find.bySemanticsLabel(s.t(L10nKey.chatCodeCopy)),
        );
        expect(copyCodeBtn, findsOneWidget);
        await tapVisible(t, copyCodeBtn);
        await pumpFrames(t);
        expect(copied.last, contains('PRAGMA journal_mode=WAL;'));

        // Respect UiDisplayPrefs: renderUserMarkdown, renderMathFormulas, autoCollapseCodeBlocks.
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(
            renderUserMarkdown: false,
            renderMathFormulas: false,
            autoCollapseCodeBlocks: true,
          ),
        );
        await pumpFrames(t);

        expect(mdFinder, findsOneWidget);
        final assistantMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(assistantMd.renderMath, isFalse);
        expect(assistantMd.foldCodeBlocks, isTrue);
        expect(
          find.descendant(
            of: pane,
            matching: find.text('**SQLITE_BUSY** question'),
          ),
          findsOneWidget,
        );
        // Drain lazy NotoSansMath registration frame before unmounting.
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane stays overflow-free at 200% text scale, narrow split width, and RTL locale',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final rtlThread = gw.seedThread(
        title: 'A very long reference conversation title that must ellipsize cleanly without overflowing',
        updatedAtMs: 1000,
      );
      gw.seedNode(
        threadId: rtlThread.id,
        role: 'assistant',
        content: 'مرحبا بالعالم\n\n```sql\nSELECT 1;\n```',
      );

      await withShell(t, gw: gw, scale: 2.0, locale: 'ar', (s) async {
        t.view.physicalSize = const Size(980, 700);
        await pumpFrames(t);
        s.controller.setSplitSecondaryThread(rtlThread.id);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.byType(BistreDropdown<String>),
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ComposerNotice maps all 10 previously unmapped actionable diagnostic keys',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Diag Fixes');
      gw.seedNode(threadId: thread.id, role: 'user', content: 'Hi');
      gw.seedNode(threadId: thread.id, role: 'assistant', content: 'Partial');
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        for (final (diagKey, labelKey, expectedTab, expectedAnchor)
            in _kUnmappedDiagCases) {
          ctrl.session.setDiagnosticFor(null, diagKey);
          ctrl.notify();
          await t.pump();
          final btn = find.descendant(
            of: find.byType(ComposerNotice),
            matching: find.widgetWithText(EngravedButton, s.t(labelKey)),
          );
          expect(btn, findsOneWidget, reason: 'missing fix for $diagKey');
          await t.tap(btn);
          expect(
            '${ctrl.settingsOpen}:${ctrl.settingsTab.name}:${ctrl.prefs.pendingSettingsAnchorKey}',
            'true:${expectedTab.name}:$expectedAnchor',
            reason: 'wrong settings target for $diagKey',
          );
          await t.pump();
          ctrl.closeSettings();
          await t.pump();
        }
        ctrl.session.setDiagnosticFor(null, 'diag.run.step_limit_reached');
        ctrl.notify();
        await t.pump();
        final continueBtn = find.descendant(
          of: find.byType(ComposerNotice),
          matching: find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.chatActionContinue),
          ),
        );
        expect(continueBtn, findsOneWidget);
        await t.tap(continueBtn);
        await t.pump();
        expect(ctrl.lastDiagnosticKey, isNull);
      });
    },
  );

  testWidgets(
    'BootFailedPage offers Try again, redacted Copy details, desktop Open data folder, and support link',
    (t) async {
      final tempDir = Directory.systemTemp.createTempSync('bistre_boot_ui_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      CrashRecorder.recordSync(
        tempDir.path,
        StateError('boot failed bearer sk-proj-secret1234567890'),
        StackTrace.current,
      );
      final writes = mockClipboard(t);
      final hostCalls = <(String, Map<Object?, Object?>)>[];
      final folderOpened = Completer<void>();
      void recordHostCall(String name, Map<Object?, Object?> args) {
        hostCalls.add((name, args));
        if ((name == 'openFolder' || name == 'open_folder') &&
            !folderOpened.isCompleted) {
          folderOpened.complete();
        }
      }

      mockHostChannel(t, (call) {
        if (call.arguments is Map<Object?, Object?>) {
          recordHostCall(call.method, call.arguments as Map<Object?, Object?>);
        }
        return true;
      });
      BistreDesktopHost.debugLinuxHostCallOverride = (action, args) async {
        recordHostCall(action, args);
        return true;
      };
      addTearDown(() => BistreDesktopHost.debugLinuxHostCallOverride = null);
      var retried = false;
      final l10n = await pumpFresh(
        t,
        BootFailedPage(
          diagnosticKey: 'diag.storage.migration_failed',
          diagnosticDetail: 'schema_v18',
          bootDataDir: tempDir.path,
          isDesktopOverride: true,
          onRetry: () => retried = true,
        ),
      );
      await t.tap(
        find.widgetWithText(EngravedButton, l10n.t(L10nKey.bootTryAgain)),
      );
      await t.tap(
        find.widgetWithText(EngravedButton, l10n.t(L10nKey.bootCopyDetails)),
      );
      await t.tap(
        find.widgetWithText(EngravedButton, l10n.t(L10nKey.bootOpenDataFolder)),
      );
      await t.tap(find.text(l10n.t(L10nKey.bootSupportLink)));
      for (var i = 0; i < 40 && !folderOpened.isCompleted; i++) {
        await t.runAsync(() => Future<void>.delayed(Duration.zero));
        await t.pump();
      }

      expect(retried, isTrue);
      expect(writes.last, contains('diagnostic=diag.storage.migration_failed'));
      expect(writes.last, contains('detail=schema_v18'));
      expect(writes.last, contains('[REDACTED]'));
      expect(writes.last, isNot(contains('sk-proj-secret1234567890')));
      expect(
        hostCalls.any(
          (c) =>
              (c.$1 == 'openFolder' || c.$1 == 'open_folder') &&
              c.$2['path'] == tempDir.path,
        ),
        isTrue,
      );
      expect(
        hostCalls.any(
          (c) =>
              (c.$1 == 'openWebLink' || c.$1 == 'open_web_link') &&
              c.$2['url'] == BootFailedPage.supportUrl,
        ),
        isTrue,
      );

      await pumpFresh(
        t,
        BootFailedPage(
          diagnosticKey: 'diag.storage.migration_failed',
          bootDataDir: tempDir.path,
          isDesktopOverride: false,
          onRetry: () {},
        ),
      );
      expect(
        find.widgetWithText(EngravedButton, l10n.t(L10nKey.bootOpenDataFolder)),
        findsNothing,
      );
    },
  );

  testWidgets(
    'FolioShellScreen shows safe-mode banner after 3 startup crashes and Exit safe mode clears it',
    (t) async {
      final tempDir = Directory.systemTemp.createTempSync('bistre_safe_ui_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      for (var i = 0; i < CrashRecorder.safeModeCrashThreshold; i++) {
        CrashRecorder.recordStartupCrashSync(tempDir.path);
      }
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.bootstrap(tempDir.path);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(ctrl.safeMode, isTrue);
        expect(CrashRecorder.isSafeModeActive(tempDir.path), isTrue);

        final banner = find.byKey(const Key('shell.safe_mode_banner'));
        expect(banner, findsOneWidget);
        final exitBtn = find.descendant(
          of: banner,
          matching: find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.shellSafeModeExit),
          ),
        );
        expect(exitBtn, findsOneWidget);
        await t.tap(exitBtn);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(ctrl.safeMode, isFalse);
        expect(CrashRecorder.isSafeModeActive(tempDir.path), isFalse);
      });
    },
  );
}
