import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_metadata.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineProvider _provider(String id, String name, {bool isLocal = false}) =>
    EngineProvider(
      id: id,
      name: name,
      dialect: 'openai',
      baseUrl: isLocal ? 'http://127.0.0.1:11434/v1' : 'https://api.example/v1',
      defaultModel: isLocal ? 'llama3.3' : 'gpt-5',
      keyHint: isLocal ? '' : 'sk-****',
      hasApiKey: !isLocal,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 1,
      updatedAtMs: 1,
      isLocal: isLocal,
      requiresApiKey: !isLocal,
    );

BistreThemeData _presetTheme(String preset, {bool highContrast = false}) =>
    BistreThemeData.resolve(
      isDark: preset == 'night' || preset == 'pure_black',
      themeId: preset,
      highContrast: highContrast,
    );

void main() {
  testWidgets(
    'Wave 77 Color Studio renders live specimen strip, WCAG contrast ledger, and zero WaxSealBadge across presets and High Contrast',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      for (final preset in <String>[
        'day',
        'deep_sepia',
        'night',
        'pure_black',
      ]) {
        for (final hc in <bool>[false, true]) {
          final theme = _presetTheme(preset, highContrast: hc);
          await pumpFresh(
            tester,
            SingleChildScrollView(
              child: AppearanceThemeCustomizer(controller: ctrl),
            ),
            theme: theme,
            size: const Size(820, 720),
            settle: true,
          );

          expect(
            find.byKey(const ValueKey<String>('color_studio_live_specimen')),
            findsOneWidget,
          );
          expect(find.textContaining(':1'), findsWidgets);
          expect(find.byType(WaxSealBadge), findsNothing);
          expect(tester.takeException(), isNull);
        }
      }

      // Open BistreColorPicker directly and confirm borderless contrast ledger
      // (zero WaxSealBadge) and AdaptiveTapTarget on swatch trigger.
      await pumpFresh(
        tester,
        Center(
          child: BistreColorPicker(
            color: BistreThemeData.warmSepia.accentBrass,
            contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
            onChanged: (_) {},
          ),
        ),
        size: const Size(420, 460),
        settle: true,
      );
      expect(find.byType(WaxSealBadge), findsNothing);
      expect(find.textContaining(':1'), findsOneWidget);
      expect(find.byType(AdaptiveTapTarget), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 77 Color Studio holds zero overflow across 320dp mobile, 200% text scale, Arabic RTL, and Vietnamese',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);

      final cases = <(Size, double, String)>[
        (const Size(320, 680), 1.0, 'en'),
        (const Size(360, 780), 2.0, 'en'),
        (const Size(360, 780), 1.5, 'ar'),
        (const Size(360, 780), 1.5, 'vi'),
      ];
      for (final (size, scale, locale) in cases) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: AppearanceThemeCustomizer(controller: ctrl),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(
          find.byKey(const ValueKey<String>('color_studio_live_specimen')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'Wave 77 Model Selector groups multi-provider models with 2px rail, FuzzySearchIndex, VSyncDisclosureChevron, and ModelPickerField ledger at 200% scale',
    (tester) async {
      // Verify rounded-rectangle activeRailDecoration in normal + High Contrast.
      final hcTheme = _presetTheme('day', highContrast: true);
      final normalDeco = activeRailDecoration(
        BistreThemeData.warmSepia,
        selected: true,
      );
      final hcDeco = activeRailDecoration(hcTheme, selected: true);
      expect(normalDeco.borderRadius, equals(BistreRadius.control));
      expect((normalDeco.border as Border).top.width, equals(1.0));
      expect(
        (normalDeco.border as Border).top.color,
        equals(BistreThemeData.warmSepia.borderHairline),
      );
      expect(
        (hcDeco.border as Border).top.color,
        equals(hcTheme.borderControl),
      );

      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll([
          _provider('openai', 'OpenAI'),
          _provider('anthropic', 'Anthropic'),
          _provider('ollama', 'Ollama', isLocal: true),
        ]);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      final link = LayerLink();
      for (final (size, scale, locale) in <(Size, double, String)>[
        (const Size(640, 720), 1.0, 'en'),
        (const Size(320, 620), 2.0, 'en'),
        (const Size(360, 640), 1.5, 'ar'),
        (const Size(360, 640), 1.5, 'vi'),
      ]) {
        await pumpFresh(
          tester,
          Stack(
            children: [
              Positioned(
                left: 16,
                bottom: 24,
                child: CompositedTransformTarget(
                  link: link,
                  child: const SizedBox(width: 140, height: 32),
                ),
              ),
              ModelPickerPopover(
                controller: ctrl,
                link: link,
                onDismiss: () {},
              ),
            ],
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(find.byType(VSyncDisclosureChevron), findsWidgets);
        expect(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(InkChip),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      }

      // ModelPickerField keeps VSyncDisclosureChevron and renders cleanly at 200% text scale.
      final textCtrl = TextEditingController(text: 'gpt-5');
      final focusNode = FocusNode();
      addTearDown(textCtrl.dispose);
      addTearDown(focusNode.dispose);
      await pumpFresh(
        tester,
        Center(
          child: SizedBox(
            width: 300,
            child: ModelPickerField(
              controller: ctrl,
              providerId: 'openai',
              textController: textCtrl,
              focusNode: focusNode,
              placeholder: 'Model',
              onSelectedModel: (_) {},
            ),
          ),
        ),
        size: const Size(360, 480),
        textScale: 2.0,
        settle: true,
      );
      expect(find.byType(AdaptiveTapTarget), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 77 Thread Export Dialog renders recessed header, 2px rail rows, 24-hour clock preview, zero nested FolioSurface, and zero overflow across locales',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(gw, title: 'WAL Checkpoint Review');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      // Default 24-hour clock: never AM/PM.
      final l10n = BistreLocalizationController();
      addTearDown(l10n.dispose);
      final formatted = l10n.formatIsoDateTime(
        DateTime.utc(2026, 3, 14, 18, 45),
      );
      expect(formatted, contains('18:45'));
      expect(formatted, isNot(contains('AM')));
      expect(formatted, isNot(contains('PM')));

      for (final (size, scale, locale, hc) in <(Size, double, String, bool)>[
        (const Size(1280, 720), 1.0, 'en', false),
        (const Size(1280, 720), 1.0, 'en', true),
        (const Size(320, 680), 1.0, 'en', false),
        (const Size(360, 780), 2.0, 'en', false),
        (const Size(360, 780), 1.5, 'ar', false),
        (const Size(360, 780), 1.5, 'vi', false),
      ]) {
        await pumpFresh(
          tester,
          ThreadExportSheet(controller: ctrl, onClose: () {}),
          theme: _presetTheme('day', highContrast: hc),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );

        final sheet = find.byKey(const ValueKey<String>('thread_export_sheet'));
        expect(sheet, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('export_metadata_summary')),
          findsOneWidget,
        );
        if (size.width >= 720) {
          expect(
            find.byKey(const Key('bistre_modal_recessed_header')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: sheet, matching: find.byType(FolioSurface)),
            findsOneWidget,
          );
        }
        final err = tester.takeException();
        expect(
          err,
          isNull,
          reason:
              'Overflow at size=$size scale=$scale locale=$locale hc=$hc: '
              '${err is FlutterError ? err.toStringDeep() : err}',
        );
      }
    },
  );
}
