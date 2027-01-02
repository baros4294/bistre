import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

EngineProvider _localProvider({
  String id = 'ollama',
  String name = 'Ollama',
  String baseUrl = 'http://127.0.0.1:11434/v1',
  String defaultModel = 'test-chat-model',
  bool isEnabled = false,
}) => EngineProvider(
  id: id,
  name: name,
  dialect: 'custom_openai',
  baseUrl: baseUrl,
  defaultModel: defaultModel,
  keyHint: '',
  isLocal: true,
  requiresApiKey: false,
  hasApiKey: false,
  isEnabled: isEnabled,
  isBuiltin: true,
  useServerStateCache: false,
  iconSlug: 'server',
  createdAtMs: 1,
  updatedAtMs: 1,
);

FolioController _makeController(RecordingStubGateway gw) => FolioController(
  gateway: gw,
  defaultThreadTitle: 'New chat',
  isDevEnvironment: true,
);

Future<void> _selectDropdownOption(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('quick_setup_provider_dropdown')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('keyless local provider appears in onboarding dropdown', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    gw.providers.add(_localProvider());
    final ctrl = _makeController(gw);
    ctrl.catalog.providers = List.of(gw.providers);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    final dropdown = tester.widget<BistreDropdown<String>>(
      find.byKey(const ValueKey('quick_setup_provider_dropdown')),
    );
    final optionValues = dropdown.options.map((o) => o.value).toList();
    expect(optionValues, containsAll(<String>['openai', 'ollama']));

    await _selectDropdownOption(tester, 'Ollama');

    expect(find.byKey(const Key('quick_setup_api_key_input')), findsNothing);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_model_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_custom_api_key_input')), findsOne);
    final urlInput = tester.widget<QuillInput>(
      find.byKey(const Key('quick_setup_server_url_input')),
    );
    final modelInput = tester.widget<QuillInput>(
      find.byKey(const Key('quick_setup_model_input')),
    );
    expect(urlInput.controller.text, 'http://127.0.0.1:11434/v1');
    expect(modelInput.controller.text, 'test-chat-model');
  });

  testWidgets('keyless local starter verifies without duplicate provider', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    gw.providers.add(_localProvider());
    final ctrl = _makeController(gw);
    ctrl.catalog.providers = List.of(gw.providers);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    await _selectDropdownOption(tester, 'Ollama');
    await tester.tap(find.byKey(const Key('quick_setup_submit')));
    await tester.pumpAndSettle();

    expect(gw.callsTo('createProvider'), isEmpty);
    expect(gw.callsTo('setProviderApiKey'), isEmpty);
    expect(gw.callsTo('updateProvider'), isNotEmpty);
    expect(gw.callsTo('fetchProviderModels'), isNotEmpty);
    expect(ctrl.hasConfiguredProvider, isTrue);
    final updated = ctrl.providers.firstWhere((p) => p.id == 'ollama');
    expect(updated.isEnabled, isTrue);
    expect(updated.isReady, isTrue);
  });

  testWidgets('keyless local starter rolls back then saves unverified', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    gw.providers.add(_localProvider());
    gw.on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (_) => throw StateError('diag.network.unreachable'),
    );
    final ctrl = _makeController(gw);
    ctrl.catalog.providers = List.of(gw.providers);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    await _selectDropdownOption(tester, 'Ollama');
    await tester.tap(find.byKey(const Key('quick_setup_submit')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('quick_setup_error_banner')), findsOne);
    expect(find.byKey(const Key('quick_setup_save_anyway')), findsOne);
    expect(ctrl.hasConfiguredProvider, isFalse);

    await tester.tap(find.byKey(const Key('quick_setup_save_anyway')));
    await tester.pumpAndSettle();

    expect(gw.callsTo('createProvider'), isEmpty);
    expect(ctrl.hasConfiguredProvider, isTrue);
    final saved = ctrl.providers.firstWhere((p) => p.id == 'ollama');
    expect(saved.isEnabled, isTrue);
  });

  testWidgets('empty catalog hydrates selection to first starter', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    final ctrl = _makeController(gw);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_model_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_custom_api_key_input')), findsOne);

    ctrl.catalog.providers = List.of(gw.providers);
    ctrl.notify(StoreMask.provider);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('quick_setup_api_key_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual custom selection persists after catalog hydration', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    final ctrl = _makeController(gw);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    final l10n = await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    await tester.enterText(
      find.byKey(const Key('quick_setup_server_url_input')),
      'http://127.0.0.1:8080/v1',
    );
    await tester.pump();

    ctrl.catalog.providers = <EngineProvider>[
      ...gw.providers,
      _localProvider(),
    ];
    ctrl.notify(StoreMask.provider);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('quick_setup_api_key_input')), findsNothing);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_model_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_custom_api_key_input')), findsOne);

    await _selectDropdownOption(tester, 'OpenAI');
    await _selectDropdownOption(
      tester,
      l10n.t(L10nKey.providerSetupLocalOption),
    );
    ctrl.catalog.providers = <EngineProvider>[
      ...gw.providers,
      _localProvider(),
      _localProvider(id: 'lmstudio', name: 'LM Studio'),
    ];
    ctrl.notify(StoreMask.provider);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('quick_setup_api_key_input')), findsNothing);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mode transitions keep single inputs without focus collisions', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    final ctrl = _makeController(gw);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    final l10n = await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      settle: true,
    );

    ctrl.catalog.providers = <EngineProvider>[
      ...gw.providers,
      _localProvider(),
    ];
    ctrl.notify(StoreMask.provider);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(const Key('quick_setup_api_key_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsNothing);
    await tester.pumpAndSettle();

    await _selectDropdownOption(tester, 'Ollama');
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_model_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_custom_api_key_input')), findsOne);

    await _selectDropdownOption(
      tester,
      l10n.t(L10nKey.providerSetupLocalOption),
    );
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_model_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_custom_api_key_input')), findsOne);
    final urlInput = tester.widget<QuillInput>(
      find.byKey(const Key('quick_setup_server_url_input')),
    );
    expect(urlInput.controller.text, isEmpty);

    await _selectDropdownOption(tester, 'OpenAI');
    expect(find.byKey(const Key('quick_setup_api_key_input')), findsOne);
    expect(find.byKey(const Key('quick_setup_server_url_input')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('escape clears validation errors in rtl at 200 percent scale', (
    tester,
  ) async {
    final gw = RecordingStubGateway();
    final ctrl = _makeController(gw);
    ctrl.catalog.providers = List.of(gw.providers);
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
      ),
      locale: 'ar',
      textScale: 2.0,
      settle: true,
    );

    await tester.tap(find.byKey(const Key('quick_setup_submit')));
    await tester.pumpAndSettle();
    expect(find.byType(QuillInlineError), findsOne);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(QuillInlineError), findsNothing);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
