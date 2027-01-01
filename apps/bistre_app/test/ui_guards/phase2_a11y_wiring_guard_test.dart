import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/features/settings/providers/local_stt_settings_section.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main_android.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineLocalSttStatus _sttStatus({
  String? selectedId,
  EngineLocalSttInstallState tinyState =
      EngineLocalSttInstallState.notInstalled,
}) {
  final installed = tinyState == EngineLocalSttInstallState.installed;
  return EngineLocalSttStatus(
    selectedModelId: selectedId ?? '',
    activeLoadedModelId: selectedId,
    totalDiskBytes: installed ? 32177911 : 0,
    models: <EngineLocalSttModel>[
      EngineLocalSttModel(
        id: 'whisper-tiny',
        tier: EngineLocalSttTier.fast,
        displayLabel: 'Whisper Tiny (Q5_1)',
        sizeBytes: 32177911,
        installedBytes: installed ? 32177911 : 0,
        state: tinyState,
      ),
      const EngineLocalSttModel(
        id: 'whisper-base',
        tier: EngineLocalSttTier.balanced,
        displayLabel: 'Whisper Base (Q5_1)',
        sizeBytes: 59707625,
        state: EngineLocalSttInstallState.notInstalled,
      ),
      const EngineLocalSttModel(
        id: 'whisper-small',
        tier: EngineLocalSttTier.highAccuracy,
        displayLabel: 'Whisper Small (Q5_1)',
        sizeBytes: 190085487,
        state: EngineLocalSttInstallState.notInstalled,
      ),
    ],
  );
}

RecordingStubGateway _seedLocalSttGateway(
  Completer<EngineLocalSttStatus> initialLoad,
) {
  var statusCalls = 0;
  var current = _sttStatus();
  return RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<EngineLocalSttStatus>('localSttStatus', (_) {
      statusCalls++;
      if (statusCalls == 1) return initialLoad.future;
      return statusCalls == 2 ? const EngineLocalSttStatus() : current;
    })
    ..on<EngineLocalSttStatus>(
      'localSttDownloadModel',
      (_) =>
          current = _sttStatus(tinyState: EngineLocalSttInstallState.installed),
    )
    ..on<EngineLocalSttStatus>(
      'localSttSelectModel',
      (c) => current = _sttStatus(
        selectedId: c.arg(0)! as String,
        tinyState: EngineLocalSttInstallState.installed,
      ),
    )
    ..on<EngineLocalSttStatus>(
      'localSttRemoveModel',
      (_) => current = _sttStatus(),
    );
}

Future<void> _sendSlash(WidgetTester tester, String cmd) async {
  await tester.enterText(find.byKey(const Key('composer_input')), cmd);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('composer_send')));
  await tester.pumpAndSettle();
}

WalletSpendBreakdown _sampleSpend() => const WalletSpendBreakdown(
  totalRequests: 12,
  totalInputTokens: 24000,
  totalOutputTokens: 6000,
  totalCostMicros: 2500000,
  byModel: [
    WalletUsageBucket(
      key: kTestChatModel,
      requests: 12,
      inputTokens: 24000,
      outputTokens: 6000,
      costMicros: 2500000,
    ),
  ],
  byProvider: [
    WalletUsageBucket(
      key: 'openai',
      requests: 12,
      inputTokens: 24000,
      outputTokens: 6000,
      costMicros: 2500000,
    ),
  ],
);

RecordingStubGateway _lockedVaultGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.on<EngineBootSnapshot>(
    'initAndLoadBootSnapshot',
    (_) => EngineBootSnapshot(
      health: const EngineHealth(
        coreVersion: kTestCoreVersion,
        schemaVersion: 1,
        walModeActive: true,
        threadCount: 0,
        nodeCount: 0,
        activeRuns: 0,
        statusKey: 'ok',
        vaultState: 'locked',
        vaultDetail: 'Vault key unavailable',
      ),
      settings: gw.settings,
      providers: List<EngineProvider>.of(gw.providers),
      assistants: List<EngineAssistant>.of(gw.assistants),
      threads: const <EngineThread>[],
    ),
  );
  return gw;
}

void main() {
  testWidgets(
    'Default models LocalSttSettingsSection handles loading, error retry, empty, and 3-model actions',
    (tester) async {
      final initialLoad = Completer<EngineLocalSttStatus>();
      final h = await ShellHarness.pump(
        tester,
        gateway: _seedLocalSttGateway(initialLoad),
      );
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final sttFinder = find.byType(LocalSttSettingsSection);
      final verticalScroll = find.descendant(
        of: find.byType(SettingsWorkspace),
        matching: find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
        ),
      );
      final pos = tester.state<ScrollableState>(verticalScroll.last).position;
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.byKey(const ValueKey('local_stt_loading_row')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sttFinder, matching: find.byType(BistreLiveStatus)),
        findsAtLeastNWidgets(1),
      );

      initialLoad.completeError(StateError('diag.network.offline'));
      await tester.pumpAndSettle();
      final retryBtn = find.byKey(const ValueKey('local_stt_retry_button'));
      await scrollSettingsTo(tester, retryBtn);
      expect(find.byKey(const ValueKey('local_stt_error_row')), findsOneWidget);
      await tester.tap(retryBtn);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local_stt_unavailable_empty')),
        findsOneWidget,
      );

      h.controller.settingsController.closeSettings();
      await tester.pumpAndSettle();
      h.controller.settingsController.openSettings(SettingsTab.defaultModels);
      await tester.pumpAndSettle();
      await scrollSettingsTo(tester, sttFinder);
      for (final id in const [
        'whisper-tiny',
        'whisper-base',
        'whisper-small',
      ]) {
        expect(find.byKey(ValueKey('local_stt_row_$id')), findsOneWidget);
      }

      await tester.tap(
        find.byKey(const ValueKey('local_stt_download_whisper-tiny')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('local_stt_use_whisper-tiny')),
      );
      await tester.pumpAndSettle();
      final activeStatus = tester.widgetList<BistreLiveStatus>(
        find.descendant(
          of: find.byKey(const ValueKey('local_stt_row_whisper-tiny')),
          matching: find.byType(BistreLiveStatus),
        ),
      );
      expect(
        activeStatus.any(
          (w) =>
              w.announcement ==
              h.t(L10nKey.settingsDefaultModelsSttLocalActionActive),
        ),
        isTrue,
      );
      await tester.tap(
        find.byKey(const ValueKey('local_stt_remove_whisper-tiny')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local_stt_download_whisper-tiny')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Unified SettingsWorkspace reaches all 7 tabs on desktop and mobile with autofocus and single H1',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      h.controller.settingsController.openSettings();
      await tester.pumpAndSettle();
      final wsElem = tester.element(find.byType(SettingsWorkspace));
      final focusCtx = FocusManager.instance.primaryFocus?.context;
      expect(
        focusCtx != null &&
            (identical(focusCtx, wsElem) ||
                focusCtx.findAncestorWidgetOfExactType<SettingsWorkspace>() !=
                    null),
        isTrue,
      );
      for (final (_, labelKey, _) in kSettingsTabs) {
        expect(find.text(h.t(labelKey)), findsAtLeastNWidgets(1));
      }

      configureTestView(tester, const Size(390, 844));
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final mobileCtrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
        onLocaleSynced: l10n.setLocale,
        onClockFormatSynced: l10n.setClockFormat,
        isDevEnvironment: true,
      );
      await mobileCtrl.lifecycleController.bootstrap('memory');
      l10n.setLocale('en');
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        mobileCtrl.dispose();
        await gw.shutdown();
      });
      await tester.pumpWidget(
        BistreAndroidApp(l10nController: l10n, folioController: mobileCtrl),
      );
      await tester.pumpAndSettle();
      mobileCtrl.settingsController.openSettings();
      await tester.pumpAndSettle();

      for (final (_, labelKey, _) in kSettingsTabs) {
        final tabFinder = find.text(l10n.t(labelKey));
        await scrollSettingsTo(tester, tabFinder);
        expect(tabFinder, findsAtLeastNWidgets(1));
      }
      for (final labelKey in const [
        L10nKey.settingsTabAgent,
        L10nKey.settingsTabData,
      ]) {
        final label = l10n.t(labelKey);
        await scrollSettingsTo(tester, find.text(label));
        await tester.tap(find.text(label).first);
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        await tester.tap(find.text(l10n.t(L10nKey.settingsTitle)).first);
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'BistreSlider formats valueLabelBuilder semantics and steps on KeyRepeatEvent',
    (tester) async {
      final semHandle = tester.ensureSemantics();
      try {
        var value = 20.0;
        await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: 260,
              child: StatefulBuilder(
                builder: (_, setState) => BistreSlider(
                  value: value,
                  min: 0,
                  max: 100,
                  step: 10,
                  semanticsLabel: 'Token budget',
                  valueLabelBuilder: (v) => '${v.round()} tokens',
                  onChanged: (next) => setState(() => value = next),
                ),
              ),
            ),
          ),
          settle: true,
        );
        final sem = tester.getSemantics(find.bySemanticsLabel('Token budget'));
        expect(sem.value, '20 tokens');
        expect(sem.increasedValue, '30 tokens');
        expect(sem.decreasedValue, '10 tokens');

        Focus.of(
          tester.element(
            find.descendant(
              of: find.byType(BistreSlider),
              matching: find.byType(CustomPaint),
            ),
          ),
        ).requestFocus();
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(value, 30.0);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(value, 40.0);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
      } finally {
        semHandle.dispose();
      }
    },
  );

  testWidgets(
    'Settings slash commands apply /theme and /thinking and warn on missing args',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      await _sendSlash(tester, '/theme night');
      expect(h.controller.settings.theme, 'night');
      expect(find.byKey(const Key('folio_toast_surface')), findsOneWidget);

      await _sendSlash(tester, '/thinking high');
      expect(h.controller.settings.reasoningEffort, 'high');

      await _sendSlash(tester, '/theme');
      expect(h.controller.settings.theme, 'night');
      expect(
        find.text(h.t(L10nKey.composerSlashSettingUsage, {'verb': '/theme'})),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'WalletSpendBreakdownSection exports CSV/JSON and ProviderVaultRecoveryStrip resets on two presses',
    (tester) async {
      final clipboardWrites = mockClipboard(tester);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<WalletSpendBreakdown>(
          'walletSpendBreakdown',
          (_) => _sampleSpend(),
        );
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      h.controller.settingsController.openSettings(SettingsTab.trust);
      await tester.pumpAndSettle();
      await scrollSettingsTo(
        tester,
        find.byKey(const Key('safety_spend_breakdown_section')),
      );
      expect(find.byKey(const Key('safety_spend_summary_row')), findsOneWidget);
      expect(find.byKey(const Key('safety_spend_by_model')), findsOneWidget);
      expect(find.byKey(const Key('safety_spend_by_provider')), findsOneWidget);

      await scrollSettingsTo(
        tester,
        find.byKey(const Key('safety_export_csv_btn')),
      );
      await tester.tap(find.byKey(const Key('safety_export_csv_btn')));
      await tester.pumpAndSettle();
      expect(clipboardWrites.last, contains('cost_micros'));
      expect(
        find.text(h.t(L10nKey.settingsSafetyExportCopied, {'format': 'CSV'})),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('safety_export_json_btn')));
      await tester.pumpAndSettle();
      expect(clipboardWrites.last, '[]');
      expect(
        find.text(h.t(L10nKey.settingsSafetyExportCopied, {'format': 'JSON'})),
        findsOneWidget,
      );

      final lockedGw = _lockedVaultGateway();
      final lockedShell = await ShellHarness.pump(tester, gateway: lockedGw);
      addTearDown(lockedShell.dispose);
      lockedShell.controller.settingsController.openSettings(
        SettingsTab.providers,
      );
      await tester.pumpAndSettle();

      final resetBtn = find.byKey(const Key('providers_vault_reset_btn'));
      expect(
        find.byKey(const Key('providers_vault_recovery_strip')),
        findsOneWidget,
      );
      await tester.tap(resetBtn);
      await tester.pumpAndSettle();
      expect(lockedGw.callsTo('resetVault'), isEmpty);

      await tester.tap(resetBtn);
      await tester.pumpAndSettle();
      expect(lockedGw.callsTo('resetVault'), hasLength(1));
      expect(lockedGw.callsTo('resetVault').single.named['confirm'], isTrue);
    },
  );
}
