import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_search_registry.dart';
import 'package:bistre_app/features/settings/shell/snapshot_sync_controller.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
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
    'SpendBreakdownSection shows neutral -- badge and skeletons during delayed load, refreshes on range switch, and ignores stale responses',
    (tester) async {
      final initial = Completer<EngineWalletSpendBreakdown>();
      final todayReq = Completer<EngineWalletSpendBreakdown>();
      final weekReq = Completer<EngineWalletSpendBreakdown>();
      var callCount = 0;

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          callCount++;
          if (callCount == 1) return initial.future;
          if (callCount == 2) return todayReq.future;
          return weekReq.future;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_async');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
      );
      await tester.pump();

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      initial.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();
      expect(find.byType(FolioSkeletonRows), findsNothing);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_today')));
      await tester.pump();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_7d')));
      await tester.pump();
      weekReq.complete(EngineWalletSpendBreakdown.empty);
      await tester.pumpAndSettle();
      todayReq.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SpendBreakdownSection surfaces errors with inline Retry and recovers',
    (tester) async {
      var fail = true;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          if (fail) throw StateError('storage unavailable');
          return _kSampleBreakdown;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_retry');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
        settle: true,
      );

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.asyncPanelLoadFailed)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      fail = false;
      await tester.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await tester.pumpAndSettle();
      expect(find.text('test-reasoning-model'), findsOneWidget);
      expect(find.text(r'$1.25'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'McpRegistryBrowser debounces empty results and announces failures immediately',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = tester.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        var shouldFail = false;
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<EngineMcpRegistryPage>('searchMcpRegistry', (_) {
            if (shouldFail) throw StateError('diag.network.unreachable');
            return const EngineMcpRegistryPage(
              entries: <EngineMcpRegistryEntry>[],
            );
          });
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        final l10n = await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: 420,
              child: McpRegistryBrowser(controller: ctrl),
            ),
          ),
        );
        await tester.pump();
        final live = find.descendant(
          of: find.byType(McpRegistryBrowser),
          matching: find.byType(BistreLiveStatus),
        );
        expect(liveState(live), (true, ''));
        await tester.pump(BistreLiveStatus.defaultDebounce);
        expect(liveState(live), (
          true,
          l10n.t(L10nKey.settingsAgentMcpRegistryEmpty),
        ));

        shouldFail = true;
        final searchInput = find.descendant(
          of: find.byType(McpRegistryBrowser),
          matching: find.byType(EditableText),
        );
        await tester.tap(searchInput);
        await tester.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await tester.tap(
          find.text(l10n.t(L10nKey.settingsAgentMcpRegistryFind)),
        );
        await tester.pump();
        expect(liveState(live), (
          true,
          l10n.t(L10nKey.settingsAgentMcpRegistryFailed),
        ));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'buildProviderSidebarList and SpendBreakdownSection expose debounced live status on empty states',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = tester.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        final searchCtrl = TextEditingController();
        final searchFocus = FocusNode();
        addTearDown(() async {
          searchCtrl.dispose();
          searchFocus.dispose();
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        final l10n = await pumpFresh(
          tester,
          StatefulBuilder(
            builder: (context, setState) => Center(
              child: SizedBox(
                width: 320,
                child: buildProviderSidebarList(
                  theme: BistreTheme.of(context),
                  l10n: BistreLocalizations.of(context),
                  ctrl: ctrl,
                  searchCtrl: searchCtrl,
                  searchFocus: searchFocus,
                  creating: false,
                  subpage: 'list',
                  selectedId: ctrl.providers.first.id,
                  phone: false,
                  onSearchChanged: () => setState(() {}),
                  onOpenCreate: (_) {},
                  onOpenImport: () {},
                  onSelectProvider: (_) {},
                ),
              ),
            ),
          ),
        );
        final searchInput = find.descendant(
          of: find.byKey(const ValueKey<String>('providers_sidebar_search')),
          matching: find.byType(EditableText),
        );
        await tester.tap(searchInput);
        await tester.pump();
        await tester.enterText(searchInput, 'zzzz_no_match');
        await tester.pump();
        await tester.pump(BistreLiveStatus.defaultDebounce);
        expect(liveState(find.byType(BistreLiveStatus)), (
          true,
          l10n.t(L10nKey.commonNoMatches),
        ));
        expect(searchFocus.hasFocus, isTrue);

        await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: 480,
              child: SpendBreakdownSection(controller: ctrl),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(BistreLiveStatus.defaultDebounce);
        expect(
          liveState(
            find.descendant(
              of: find.byType(SpendBreakdownSection),
              matching: find.byType(BistreLiveStatus),
            ),
          ),
          (true, l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        );
      } finally {
        sem.dispose();
      }
    },
  );
}

const EngineWalletSpendBreakdown _kSampleBreakdown = EngineWalletSpendBreakdown(
  totalRequests: 4,
  totalInputTokens: 1500,
  totalOutputTokens: 500,
  totalCostMicros: 1250000,
  byModel: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'test-reasoning-model',
      requests: 1,
      inputTokens: 900,
      outputTokens: 300,
      costMicros: 900000,
    ),
    EngineSpendBreakdownRow(
      key: 'test-chat-model',
      requests: 3,
      inputTokens: 600,
      outputTokens: 200,
      costMicros: 350000,
    ),
  ],
  byProvider: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'openai',
      requests: 4,
      inputTokens: 1500,
      outputTokens: 500,
      costMicros: 1250000,
    ),
  ],
  byPurpose: <EnginePurposeUsage>[
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.chat,
      requests: 3,
      costMicros: 1100000,
      inputTokens: 1300,
      outputTokens: 450,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.title,
      requests: 1,
      costMicros: 150000,
      inputTokens: 200,
      outputTokens: 50,
    ),
  ],
);
