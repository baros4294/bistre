import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _editableWithText(String value) => find.byWidgetPredicate(
  (w) => w is EditableText && w.controller.text == value,
);

void registerOnboardingVerifyAndPickerTests() {
  testWidgets(
    'ModelPickerPopover filters to ready providers, refreshes models inline, and deep-links unconfigured provider to Settings',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.providers.add(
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
      );
      gw.on<List<EngineProviderModel>>(
        'fetchProviderModels',
        (_) => const <EngineProviderModel>[
          EngineProviderModel(id: kTestChatModel, displayName: 'Test Chat'),
          EngineProviderModel(
            id: 'test-refreshed-model',
            displayName: 'Refreshed',
          ),
        ],
      );

      await withShell(t, gw: gw, (s) async {
        await tapVisible(t, find.textContaining(kTestChatModel).first);
        await pumpFrames(t, 4);

        expect(find.byType(ModelPickerPopover), findsOneWidget);
        expect(find.text('test-unconfigured-model'), findsNothing);
        expect(find.text('test-refreshed-model'), findsNothing);

        await tapVisible(t, find.byKey(const Key('model_picker_refresh')));
        await t.pumpAndSettle();

        expect(gw.callsTo('fetchProviderModels'), isNotEmpty);
        expect(find.byType(ModelPickerPopover), findsOneWidget);
        expect(find.text('test-refreshed-model'), findsOneWidget);

        await tapVisible(
          t,
          find.byKey(const Key('model_picker_unconfigured_toggle')),
        );
        await t.pumpAndSettle();
        await tapVisible(
          t,
          find.byKey(
            const ValueKey('model_picker_unconfigured_prov_unconfigured'),
          ),
        );
        await t.pumpAndSettle();

        expect(s.controller.settingsOpen, isTrue);
        expect(s.controller.settingsTab, SettingsTab.providers);
        expect(
          _editableWithText('https://api.example.invalid/v1'),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'local server presets prefill canonical URLs, roll back unreachable Ollama, and connect when reachable',
    (t) async {
      final gw = RecordingStubGateway();
      var reachable = false;
      gw.on<List<EngineProviderModel>>('fetchProviderModels', (_) {
        if (!reachable) {
          throw StateError('diag.network.unreachable');
        }
        return const <EngineProviderModel>[
          EngineProviderModel(
            id: 'test-ollama-model',
            displayName: 'Ollama Test',
          ),
        ];
      });

      await withShell(t, gw: gw, (s) async {
        String urlText() => t
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const Key('quick_setup_server_url_input')),
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text;

        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_chip_custom')),
        );
        expect(urlText(), 'http://127.0.0.1:11434/v1');
        expect(
          find.text(
            'Models are loaded automatically after connection is verified.',
          ),
          findsOneWidget,
        );

        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_preset_lmstudio')),
        );
        expect(urlText(), 'http://127.0.0.1:1234/v1');

        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_preset_vllm')),
        );
        expect(urlText(), 'http://127.0.0.1:8000/v1');

        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_preset_ollama')),
        );
        expect(urlText(), 'http://127.0.0.1:11434/v1');

        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteProvider'), isNotEmpty);
        expect(s.controller.hasConfiguredProvider, isFalse);
        expect(
          find.text(
            'Could not reach Ollama at 127.0.0.1:11434. Start Ollama and try again.',
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_setup_save_anyway')),
          findsOneWidget,
        );

        reachable = true;
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(s.controller.providers.last.dialect, 'custom_openai');
        expect(s.controller.providers.last.iconSlug, 'ollama');
        expect(s.controller.settings.activeModelId, 'test-ollama-model');
      });
    },
  );
}
