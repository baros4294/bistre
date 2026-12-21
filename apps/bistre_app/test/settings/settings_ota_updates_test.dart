import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/appearance/appearance_font_picker_row.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_search_registry.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/settings/shell/snapshot_sync_controller.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets('OTA auto-check, reinstall, and App log copy/show/clear', (
    t,
  ) async {
    final copied = mockClipboard(t);
    final (gw, readLog) = wireOtaLogGateway();
    await withShell(t, gw: gw, (s) async {
      Finder f(L10nKey k) => find.text(s.t(k));
      expect(gw.callsTo('checkForUpdates'), isEmpty);
      expect(
        kSettingsSearchRegistry.any(
          (e) =>
              e.tab == SettingsTab.updates &&
              e.labelKey == L10nKey.settingsStorageAppLogTitle,
        ),
        isTrue,
      );
      await openSettingsTab(t, s.controller, SettingsTab.updates);
      await tapVisible(t, switchByLabel(s.t(L10nKey.settingsOtaAutoCheck)));
      expect(s.controller.settings.otaAutoCheck, isTrue);
      await s.controller.checkForUpdates();
      await t.pumpAndSettle();
      await tapVisible(t, f(L10nKey.settingsOtaReinstall));
      expect(gw.callsTo('reinstallUpdate'), hasLength(1));
      final lc = await scrollToDiagnosticLog(t);
      Finder inLc(Finder m) => find.descendant(of: lc, matching: m);
      await tapVisible(t, inLc(f(L10nKey.settingsStorageAppLogCopy)));
      expect(
        copied.last,
        allOf(contains('Bistre app log'), contains('heal_gemini_step_list')),
      );
      await tapVisible(t, inLc(f(L10nKey.settingsStorageAppLogShow)));
      expect(
        inLc(find.textContaining('heal_gemini_step_list')),
        findsOneWidget,
      );
      await tapVisible(t, inLc(f(L10nKey.settingsStorageAppLogClear)));
      expect(readLog(), isEmpty);
      expect(inLc(find.textContaining('heal_gemini_step_list')), findsNothing);
    });
  });

  testWidgets('OTA download progress, staged ready, and integrity error UI', (
    t,
  ) async {
    final liveGw = wireOtaCheckGateway(check: makeOtaCheck('1.2.0', '1.3.0'));
    await withShell(t, gw: liveGw, (s) async {
      Finder f(L10nKey k, [Map<String, Object?> a = const {}]) =>
          find.text(s.t(k, a));
      expect(liveGw.callsTo('checkForUpdates'), hasLength(1));
      liveGw.gate('stageUpdate');
      await t.tap(f(L10nKey.settingsUpdatesStage));
      await t.pump();
      liveGw.emit(makeOtaProgress(5, 'downloading'));
      await t.pump(const Duration(milliseconds: 200));
      for (final x in [
        find.byType(FolioProgressBar),
        find.textContaining('50%'),
        find.textContaining('5.0 MB'),
      ]) {
        expect(x, findsOneWidget);
      }
      liveGw.emit(makeOtaProgress(10, 'verifying'));
      await t.pump(const Duration(milliseconds: 50));
      expect(
        f(L10nKey.settingsOtaVerifying, {'version': '1.3.0'}),
        findsOneWidget,
      );
      liveGw.release('stageUpdate');
      await t.pumpAndSettle();
      expect(f(L10nKey.settingsOtaInstall), findsOneWidget);
      expect(s.controller.toastKey, isNull);
      expect(
        f(L10nKey.settingsOtaStagedReady, {'version': '1.3.0'}),
        findsOneWidget,
      );
    });

    final intGw = wireOtaCheckGateway(
      error: 'diag.ota.integrity_failed:asset_mismatch',
    );
    await withShell(t, gw: intGw, (s) async {
      final c = s.controller;
      await c.checkForUpdates();
      await t.pump();
      expect(
        (c.lastDiagnosticKey, c.lastOtaDiagnostic, c.lastOtaDetail),
        (null, 'diag.ota.integrity_failed', 'asset_mismatch'),
      );
      await openSettingsTab(t, c, SettingsTab.updates);
      final msg = s.l10n.tRawKey('diag.ota.integrity_failed');
      expect(find.text(msg), findsOneWidget);
      expect(find.textContaining('diag.ota.'), findsNothing);
      expect(find.text('asset_mismatch'), findsNothing);
      await tapVisible(t, find.text(s.t(L10nKey.settingsOtaTechnicalDetails)));
      expect(find.textContaining('asset_mismatch'), findsOneWidget);
      c.showToast(L10nKey.toastCopied);
      await t.pump();
      final toast = t.widget<FolioToastBanner>(find.byType(FolioToastBanner));
      expect(toast.dismissLabel, s.t(L10nKey.shellDismiss));
    });
  });

  testWidgets('OTA install failures and safety-loosening import confirmation', (
    t,
  ) async {
    final dlGw = wireOtaFailureGateway();
    await withShell(t, gw: dlGw, (s) async {
      final c = s.controller;
      Finder f(L10nKey k, [Map<String, Object?> a = const {}]) =>
          find.text(s.t(k, a));
      expect(c.pendingUpdateVersion, '9.0.0');
      await c.checkForUpdates();
      await c.stageAvailableUpdate();
      await t.pump();
      final tv = c.toast.value;
      expect(
        (c.lastDiagnosticKey, tv?.key, tv?.actionKey),
        (null, L10nKey.toastUpdateStageFailed, L10nKey.settingsOtaOpenUpdates),
      );
      await openSettingsTab(t, c, SettingsTab.updates);
      expect(
        f(L10nKey.settingsOtaStagedReady, {'version': '9.0.0'}),
        findsOneWidget,
      );
      await tapVisible(t, f(L10nKey.settingsOtaInstall));
      expect(dlGw.callsTo('installStagedUpdate'), hasLength(1));
      expect(f(L10nKey.diagOtaInstallFailed), findsOneWidget);
      expect(c.pendingUpdateVersion, '9.0.0');
    });

    for (final layout in ShellLayout.values) {
      final impGw = wireSafetyImportGateway();
      await withShell(t, layout: layout, gw: impGw, (s) async {
        expect(await s.controller.importSettingsJson('{}'), isFalse);
        await t.pump();
        expect(find.text(s.t(L10nKey.diagImportLoosensSafety)), findsOneWidget);
        await tapSettled(t, find.text(s.t(L10nKey.settingsImportAnyway)));
        final allow = impGw
            .callsTo('importSettingsJson')
            .map((c) => c.args['allowLoosening']);
        expect(allow, [false, true]);
      });
    }
  });

  test('parseUsdToMicros validates decimals and rejects comma decimals or overflow', () {
    expect(FolioController.parseUsdToMicros('12.50'), 12500000);
    expect(FolioController.parseUsdToMicros(r'$0.75'), 750000);
    expect(FolioController.parseUsdToMicros('1,250.50'), 1250500000);
    expect(FolioController.parseUsdToMicros('1000000000'), 1000000000000000);
    expect(FolioController.parseUsdToMicros('0.000001'), 1);
    for (final bad in const [
      '1,50',
      '12,5',
      '-5.00',
      '1000000000.01',
      '999999999999999',
      'abc',
      '',
      '1.2.3',
    ]) {
      expect(FolioController.parseUsdToMicros(bad), isNull, reason: bad);
    }
  });

  testWidgets(
    'Budget view validates amounts inline, syncs chat cap revert, and toggles privacy masking',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        if (c.activeThread == null) await c.createNewFolio();
        await openSettingsTab(t, c, SettingsTab.trust);
        final unlimited = switchByLabel(
          s.t(L10nKey.settingsBudgetUnlimitedToggle),
        );
        expect(c.settings.walletDailyCeilingMicros, 5000000);
        await tapVisible(t, unlimited);
        expect(c.settings.walletDailyCeilingMicros, isNull);
        await tapVisible(t, unlimited);
        expect(c.settings.walletDailyCeilingMicros, 5000000);

        final inputs = find.descendant(
          of: find.byType(BudgetSafetySettingsView),
          matching: find.byType(EditableText),
        );
        final applies = find.text(s.t(L10nKey.settingsBudgetApplyAmount));
        await t.enterText(inputs.first, '1,50');
        await tapVisible(t, applies.first);
        expect(
          find.text(s.t(L10nKey.settingsBudgetInvalidAmount)),
          findsOneWidget,
        );
        expect(c.settings.walletDailyCeilingMicros, 5000000);

        await t.enterText(inputs.first, '25.00');
        await tapVisible(t, applies.first);
        expect(
          find.text(s.t(L10nKey.settingsBudgetInvalidAmount)),
          findsNothing,
        );
        expect(c.settings.walletDailyCeilingMicros, 25000000);

        final maskSwitch = switchByLabel(s.t(L10nKey.settingsTrustMaskTitles));
        expect(c.settings.maskWindowTitleAndNotifications, isFalse);
        await tapScrolled(t, maskSwitch);
        expect(c.settings.maskWindowTitleAndNotifications, isTrue);

        c.closeSettings();
        c.toggleInspector();
        await t.pumpAndSettle();
        final drawer = find.byType(ChatInspectorDrawer);
        final chatLimitInput = find
            .descendant(of: drawer, matching: find.byType(EditableText))
            .at(1);
        final chatApply = find.descendant(
          of: drawer,
          matching: find.text(s.t(L10nKey.settingsBudgetApplyAmount)),
        );
        await t.enterText(chatLimitInput, '4.50');
        await tapVisible(t, chatApply);
        expect(c.activeChatSpendLimitMicros, 4500000);
        await t.enterText(chatLimitInput, '99.00');
        await t.pump();
        await c.setActiveChatSpendLimitMicros(2000000);
        await t.pumpAndSettle();
        expect(t.widget<EditableText>(chatLimitInput).controller.text, '2.00');
      });
    },
  );

  testWidgets(
    'Settings validation helpers and inline forms reject malformed URLs, commands, and limits',
    (t) async {
      expect(isValidSettingsHttpUrl('https://api.example.com/v1'), isTrue);
      expect(isValidSettingsHttpUrl('http://127.0.0.1:8080/mcp'), isTrue);
      expect(isValidSettingsHttpUrl('http://remote.example/mcp'), isFalse);
      expect(isValidOtaFeedInput('owner/repo'), isTrue);
      expect(isValidOtaFeedInput('not a url'), isFalse);
      expect(parsePositiveSettingsInt('4096'), 4096);
      expect(parsePositiveSettingsInt('0'), isNull);
      expect(tokenizeCommandArgs('npx -y "my server" --flag=1'), const [
        'npx',
        '-y',
        'my server',
        '--flag=1',
      ]);
      expect(tokenizeCommandArgs('npx "unclosed'), isNull);
      expect(uniqueSettingsId('mcp', const ['mcp_1']), isNot('mcp_1'));

      Finder inputByPlaceholder(String ph) => find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is QuillInput && w.placeholder == ph,
        ),
        matching: find.byType(EditableText),
      );
      await withShell(t, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.updates);
        final feedInput = inputByPlaceholder(s.t(L10nKey.placeholderOwnerRepo));
        await scrollSettingsTo(t, feedInput);
        final checksBefore = s.gateway.callsTo('checkForUpdates').length;
        await t.enterText(feedInput, 'bad feed url');
        await tapScrolled(t, find.text(s.t(L10nKey.settingsOtaCheckButton)));
        expect(
          find.text(s.t(L10nKey.settingsOtaInvalidFeedUrl)),
          findsOneWidget,
        );
        expect(s.gateway.callsTo('checkForUpdates'), hasLength(checksBefore));

        await openSettingsTab(t, c, SettingsTab.agent);
        final nameIn = inputByPlaceholder(
          s.t(L10nKey.settingsAgentMcpServerPlaceholder),
        );
        final urlIn = inputByPlaceholder(s.t(L10nKey.placeholderServerUrl));
        await scrollSettingsTo(t, nameIn);
        await t.enterText(nameIn, 'Remote');
        await t.enterText(urlIn, 'http://remote.example/mcp');
        await tapScrolled(t, find.text(s.t(L10nKey.settingsAgentMcpAdd)));
        expect(find.text(s.t(L10nKey.settingsAgentInvalidUrl)), findsOneWidget);

        await tapScrolled(
          t,
          find.text(s.t(L10nKey.settingsAgentTransportStdio)),
        );
        final cmdIn = inputByPlaceholder(s.t(L10nKey.placeholderMcpCommand));
        await t.enterText(cmdIn, 'npx "unclosed');
        await tapScrolled(t, find.text(s.t(L10nKey.settingsAgentMcpAdd)));
        expect(
          find.text(s.t(L10nKey.settingsAgentMcpInvalidCmd)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets('WebDAV/S3 snapshot sync config save and test connection', (
    t,
  ) async {
    var saved = const EngineSyncConfig();
    final gw = RecordingStubGateway();
    gw.on<EngineSyncConfig>('getSyncConfig', (_) => saved);
    gw.on<EngineSyncConfig>('saveSyncConfig', (c) {
      final i = c.arg(0)! as EngineSyncConfigInput;
      return saved = EngineSyncConfig(
        backend: i.backend,
        endpoint: i.endpoint,
        remotePrefix: i.remotePrefix,
        username: i.username,
        bucket: i.bucket,
        region: i.region,
        hasCredentials: (i.secret ?? '').isNotEmpty,
        deviceId: 'dev-local',
      );
    });
    gw.on<EngineSyncTestResult>(
      'testSyncConnection',
      (_) =>
          const EngineSyncTestResult(reachable: true, hasRemoteSnapshot: false),
    );
    await withShell(t, gw: gw, (s) async {
      await openSettingsTab(t, s.controller, SettingsTab.updates);
      final scroller = find
          .descendant(
            of: find.byType(UpdatesStorageSettingsView),
            matching: find.byType(Scrollable),
          )
          .first;
      await t.scrollUntilVisible(
        find.text(s.t(L10nKey.settingsSyncBackendS3)),
        300,
        scrollable: scroller,
      );
      await tapVisible(t, find.text(s.t(L10nKey.settingsSyncBackendS3)));
      expect(find.byKey(const Key('sync.bucket')), findsOneWidget);
      await tapVisible(t, find.text(s.t(L10nKey.settingsSyncBackendWebdav)));
      expect(find.byKey(const Key('sync.bucket')), findsNothing);
      await t.enterText(
        find.byKey(const Key('sync.endpoint')),
        'https://dav.example.com/remote',
      );
      await t.enterText(find.byKey(const Key('sync.secret')), 'dav-secret');
      await t.scrollUntilVisible(
        find.byKey(const Key('sync.test')),
        250,
        scrollable: scroller,
      );
      await tapVisible(t, find.byKey(const Key('sync.save')));
      expect(s.controller.toastKey, L10nKey.toastSyncSaved);
      await tapVisible(t, find.byKey(const Key('sync.test')));
      expect(s.controller.toastKey, L10nKey.toastSyncTestOk);
    });
  });

  testWidgets(
    'Snapshot sync conflict force-overwrite, pull confirm, and local restore',
    (t) async {
      const remote = EngineRemoteSyncManifest(
        formatVersion: 1,
        revision: 4,
        deviceId: 'dev-other',
        timestampMs: 1700000000000,
        schemaVersion: 18,
        snapshotObject: 'snapshot-r4.bistre-sync',
        contentHash: 'abc123',
        ciphertextBytes: 1024,
        includesProviders: false,
      );
      final gw = RecordingStubGateway();
      gw.on<EngineSyncConfig>(
        'getSyncConfig',
        (_) => const EngineSyncConfig(
          backend: 'webdav',
          endpoint: 'https://dav.example.com/remote',
          hasCredentials: true,
          hasCachedPassphrase: true,
          deviceId: 'dev-local',
        ),
      );
      gw.on<EngineSyncPushResult>('pushSyncSnapshot', (c) {
        final force = (c.named['forceOverwrite'] as bool?) ?? false;
        return force
            ? const EngineSyncPushResult(status: 'pushed', manifest: remote)
            : const EngineSyncPushResult(
                status: 'conflict',
                remoteManifest: remote,
              );
      });
      gw.on<EngineSyncPullResult>(
        'pullSyncSnapshot',
        (_) => const EngineSyncPullResult(
          manifest: remote,
          restore: EngineRestoreDatabaseResult(
            safetyBackupPath: '/tmp/pre.bak',
            schemaVersion: 18,
            threadCount: 1,
            nodeCount: 2,
          ),
        ),
      );
      gw.on<EngineRestoreDatabaseResult>(
        'restoreDatabase',
        (_) => const EngineRestoreDatabaseResult(
          safetyBackupPath: '/tmp/pre.bak',
          schemaVersion: 18,
          threadCount: 1,
          nodeCount: 2,
        ),
      );
      await withShell(t, gw: gw, (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.updates);
        final scroller = find
            .descendant(
              of: find.byType(UpdatesStorageSettingsView),
              matching: find.byType(Scrollable),
            )
            .first;
        await t.scrollUntilVisible(
          find.byKey(const Key('sync.pull')),
          300,
          scrollable: scroller,
        );
        await tapVisible(t, find.byKey(const Key('sync.push')));
        expect(find.byKey(const Key('sync.conflict.force')), findsOneWidget);
        await tapVisible(t, find.byKey(const Key('sync.conflict.force')));
        expect(s.controller.toastKey, L10nKey.toastSyncPushed);
        await tapVisible(t, find.byKey(const Key('sync.pull')));
        expect(gw.callsTo('pullSyncSnapshot'), isEmpty);
        await tapVisible(t, find.byKey(const Key('sync.pull')));
        expect(gw.callsTo('pullSyncSnapshot'), hasLength(1));
        expect(s.controller.toastKey, L10nKey.toastSyncPulled);
        final syncCtrl = SnapshotSyncController(s.controller);
        addTearDown(syncCtrl.dispose);
        expect(
          await syncCtrl.restoreDatabaseFrom('/tmp/backup.sqlite3'),
          isTrue,
        );
        expect(s.controller.toastKey, L10nKey.toastDatabaseRestored);
      });
    },
  );

  testWidgets('OTA failure SettingsNoticeBox exposes live-region semantics', (
    t,
  ) async {
    final sem = t.ensureSemantics();
    try {
      final gw = wireOtaCheckGateway(
        error: 'diag.ota.integrity_failed:asset_mismatch',
      );
      await withShell(t, gw: gw, (s) async {
        await s.controller.checkForUpdates();
        await t.pump();
        await openSettingsTab(t, s.controller, SettingsTab.updates);
        final node = t.getSemantics(find.byType(SettingsNoticeBox));
        expect(node.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
        expect(node.label, contains(s.t(L10nKey.settingsOtaCheckErrorTitle)));
      });
    } finally {
      sem.dispose();
    }
  });

  testWidgets(
    'Settings font picker and provider icon row expose expanded semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          var fontOpen = false;
          var iconOpen = false;
          final filterCtrl = TextEditingController();
          final filterFocus = FocusNode();
          addTearDown(() {
            filterCtrl.dispose();
            filterFocus.dispose();
          });

          final l10n = await pumpFresh(
            tester,
            StatefulBuilder(
              builder: (_, setState) => SingleChildScrollView(
                child: Column(
                  children: [
                    AppearanceFontPickerRow(
                      controller: shell.controller,
                      isMono: false,
                      open: fontOpen,
                      filterCtrl: filterCtrl,
                      filterFocus: filterFocus,
                      filter: '',
                      onToggleOpen: () => setState(() => fontOpen = !fontOpen),
                      onFilterChanged: (_) {},
                      onBrowse: () {},
                    ),
                    ProviderIconRow(
                      searchFieldKey: const Key('provider_icon_search'),
                      iconSlug: '',
                      open: iconOpen,
                      onToggle: () => setState(() => iconOpen = !iconOpen),
                      onSelected: (_) {},
                    ),
                  ],
                ),
              ),
            ),
            size: const Size(900, 760),
          );

          final fontBtn = find.descendant(
            of: find.byType(AppearanceFontPickerRow),
            matching: find.byType(EngravedButton),
          );
          expect(
            _settingsButtonFlags(tester, fontBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(fontBtn);
          await tester.pumpAndSettle();
          expect(
            _settingsButtonFlags(tester, fontBtn).isExpanded,
            Tristate.isTrue,
          );

          final iconBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.providerIconChange),
          );
          expect(
            _settingsButtonFlags(tester, iconBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(iconBtn);
          await tester.pumpAndSettle();
          expect(
            _settingsButtonFlags(tester, iconBtn).isExpanded,
            Tristate.isTrue,
          );
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'SettingsWorkspace searchable sub-items expose selected semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          shell.controller.openSettings();
          await tester.pumpAndSettle();
          final l10n = shell.l10n;
          final searchField = find
              .descendant(
                of: find.byType(SettingsWorkspace),
                matching: find.byType(EditableText),
              )
              .first;
          await tester.enterText(
            searchField,
            l10n.t(L10nKey.settingsLanguageHeading),
          );
          await tester.pumpAndSettle();

          final subItem = find.byWidgetPredicate(
            (w) =>
                w is PressableArea &&
                w.label == l10n.t(L10nKey.settingsLanguageHeading),
          );
          expect(subItem, findsOneWidget);
          expect(
            _settingsButtonFlags(tester, subItem).isSelected,
            Tristate.isFalse,
          );
          await tester.tap(subItem);
          await tester.pumpAndSettle();
          expect(
            _settingsButtonFlags(tester, subItem).isSelected,
            Tristate.isTrue,
          );
        });
      } finally {
        handle.dispose();
      }
    },
  );
}

SemanticsFlags _settingsButtonFlags(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData().flagsCollection;
}
