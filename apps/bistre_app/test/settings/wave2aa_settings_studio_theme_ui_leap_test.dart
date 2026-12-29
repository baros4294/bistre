import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_settings_section.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_telemetry_widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineProvider _provider({
  required String id,
  required String name,
  required bool hasApiKey,
}) => EngineProvider(
  id: id,
  name: name,
  dialect: 'openai',
  baseUrl: 'https://api.openai.com/v1',
  defaultModel: 'test-chat-model',
  isEnabled: true,
  hasApiKey: hasApiKey,
  keyHint: '',
  isBuiltin: false,
  useServerStateCache: false,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

void main() {
  test('Wave 2AA: activeSelectionFill, disabledInk, and Studio selection stay coherent across all presets', () {
    for (final (themeId, isDark) in const <(String, bool)>[
      ('day', false),
      ('sepia', false),
      ('night', true),
      ('pure_black', true),
    ]) {
      final normal = BistreThemeData.resolve(isDark: isDark, themeId: themeId);
      final hc = BistreThemeData.resolve(
        isDark: isDark,
        themeId: themeId,
        highContrast: true,
      );
      expect(
        normal.activeSelectionFill(normal.bgSurface),
        isNot(normal.bgSurface),
      );
      expect(
        studioActiveSelectionFill(normal),
        normal.activeSelectionFill(normal.bgSurface),
      );
      expect(hc.activeSelectionFill(hc.bgSurface), hc.bgElevated);
      expect(
        BistreAccentOption.apcaAbsLc(normal.disabledInk, normal.bgCanvas),
        greaterThanOrEqualTo(30.0),
      );
    }
  });

  testWidgets(
    'Wave 2AA: ProviderListRow pairs BistreStatusMark with localized status label and aligns vertically',
    (tester) async {
      final active = _provider(id: 'p1', name: 'OpenAI', hasApiKey: true);
      final ready = _provider(id: 'p2', name: 'Gemini', hasApiKey: true);
      final nokey = _provider(id: 'p3', name: 'Anthropic', hasApiKey: false);

      await pumpFresh(
        tester,
        SizedBox(
          width: 640,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ProviderListRow(
                provider: active,
                selected: false,
                isActiveGlobal: true,
                cardRow: true,
                onTap: () {},
              ),
              ProviderListRow(
                provider: ready,
                selected: false,
                isActiveGlobal: false,
                cardRow: true,
                onTap: () {},
              ),
              ProviderListRow(
                provider: nokey,
                selected: false,
                isActiveGlobal: false,
                cardRow: true,
                onTap: () {},
              ),
            ],
          ),
        ),
      );

      expect(find.byType(BistreStatusMark), findsNWidgets(3));
      expect(find.text('Active'), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('No key'), findsOneWidget);

      final markRect = tester.getRect(find.byType(BistreStatusMark).first);
      final labelRect = tester.getRect(find.text('Active'));
      expect(
        (markRect.center.dy - labelRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
    },
  );

  testWidgets(
    'Wave 2AA: AgentToolsSettingsView uses SettingsPageHeader and omits duplicate Workspace heading',
    (tester) async {
      final controller = FolioController(
        gateway: RecordingStubGateway(),
        defaultThreadTitle: 'New chat',
      );
      addTearDown(controller.dispose);

      await pumpFresh(
        tester,
        SizedBox(
          width: 860,
          height: 700,
          child: AgentToolsSettingsView(controller: controller),
        ),
      );

      expect(
        find.descendant(
          of: find.byType(SettingsPageHeader),
          matching: find.text('Agent'),
        ),
        findsOneWidget,
      );
      expect(find.text('Workspace'), findsOneWidget);
    },
  );

  testWidgets(
    'Wave 2AA: BistreColorPicker renders Aa contrast preview and OKLCH readout',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      await pumpFresh(
        tester,
        SizedBox(
          width: 340,
          child: BistreColorPicker(
            color: theme.inkPrimary,
            contrastAgainst: theme.bgCanvas,
            onChanged: (_) {},
          ),
        ),
      );

      expect(find.text('Aa'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('color_picker_contrast_ledger')),
        findsOneWidget,
      );
      final oklchFinder = find.byKey(
        const ValueKey<String>('color_picker_oklch_readout'),
      );
      expect(oklchFinder, findsOneWidget);
      final oklchText = tester.widget<Text>(
        find.descendant(of: oklchFinder, matching: find.byType(Text)),
      );
      expect(oklchText.data, startsWith('OKLCH'));
    },
  );

  testWidgets(
    'Wave 2AA: AppearanceThemeCustomizer specimen aligns Background, Panels, and Elevated surfaces',
    (tester) async {
      final controller = FolioController(
        gateway: RecordingStubGateway(),
        defaultThreadTitle: 'New chat',
      );
      addTearDown(controller.dispose);

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SizedBox(
            width: 680,
            child: AppearanceThemeCustomizer(controller: controller),
          ),
        ),
      );

      final bgRect = tester.getRect(find.text('Background').first);
      final panelRect = tester.getRect(find.text('Panels').first);
      final elevRect = tester.getRect(find.text('Elevated surfaces').first);
      expect(
        (bgRect.center.dy - panelRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(
        (panelRect.center.dy - elevRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
    },
  );
}
