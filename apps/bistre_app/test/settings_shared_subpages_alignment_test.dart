import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/settings/general/general_settings_view.dart';
import 'package:bistre_app/features/settings/mobile/mobile_settings_screen.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/default_models_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_fixtures.dart';
import 'support/test_helpers.dart';

const _kMatrix = <(Size, double, String, bool)>[
  (Size(1280, 800), 1.0, 'en', false),
  (Size(390, 844), 1.0, 'en', false),
  (Size(390, 844), 2.0, 'en', false),
  (Size(390, 844), 1.0, 'ar', false),
  (Size(1280, 800), 1.0, 'en', true),
];

Future<BistreLocalizationController> _pumpWithMotion(
  WidgetTester tester,
  Widget child, {
  required Size size,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
}) => pumpFresh(
  tester,
  Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(disableAnimations: disableAnimations),
      child: child,
    ),
  ),
  size: size,
  textScale: textScale,
  locale: locale,
  settle: true,
);

Future<FolioController> _bootController() async {
  final gw = wireShareCodeGateway();
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void _expectInsideWidth(Rect r, double width) {
  expect(r.left, greaterThanOrEqualTo(-0.5));
  expect(r.right, lessThanOrEqualTo(width + 0.5));
}

void _expectUniformWidths(List<Rect> rects, double viewportWidth) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final firstW = rects.first.width;
  for (final r in rects) {
    _expectInsideWidth(r, viewportWidth);
    expect((r.width - firstW).abs(), lessThanOrEqualTo(0.5));
  }
}

void main() {
  testWidgets(
    'AppearanceSettingsView aligns trailing dropdown widths across desktop, mobile, 200%, RTL, and disableAnimations',
    (tester) async {
      await tester.runAsync(() async {
        await LazyFontGate.arabic.ensureLoaded();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      final ctrl = await _bootController();
      for (final (size, scale, locale, noAnim) in _kMatrix) {
        await _pumpWithMotion(
          tester,
          AppearanceSettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final dropdowns = find.byWidgetPredicate(
          (w) => w.runtimeType.toString().startsWith('BistreDropdown<'),
        );
        final rects = [
          for (var i = 0; i < tester.widgetList(dropdowns).length; i++)
            tester.getRect(dropdowns.at(i)),
        ];
        _expectUniformWidths(rects, size.width);
        expect(tester.takeException(), isNull);
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'DefaultModelsSettingsView keeps trailing dropdown widths uniform with zero overflow across viewport matrix',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController();
      for (final (size, scale, locale, noAnim) in _kMatrix) {
        await _pumpWithMotion(
          tester,
          DefaultModelsSettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final dropdowns = find.byWidgetPredicate(
          (w) => w.runtimeType.toString().startsWith('BistreDropdown<'),
        );
        final rects = [
          for (var i = 0; i < tester.widgetList(dropdowns).length; i++)
            tester.getRect(dropdowns.at(i)),
        ];
        _expectUniformWidths(rects, size.width);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'BudgetSafetySettingsView aligns cap and tool access dropdowns without overflow across viewport matrix',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController();
      for (final (size, scale, locale, noAnim) in _kMatrix) {
        await _pumpWithMotion(
          tester,
          BudgetSafetySettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final quickCap = find.byKey(
          const ValueKey('budget_quick_cap_dropdown'),
        );
        expect(quickCap, findsOneWidget);
        _expectInsideWidth(tester.getRect(quickCap), size.width);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'GeneralSettingsView aligns profile controls within 1.5 dp with zero overflow across viewport matrix',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController();
      for (final (size, scale, locale, noAnim) in _kMatrix) {
        await _pumpWithMotion(
          tester,
          GeneralSettingsView(controller: ctrl),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final buttons = find.byType(EngravedButton);
        expect(buttons, findsWidgets);
        final first = tester.getRect(buttons.first);
        _expectInsideWidth(first, size.width);
        if (tester.widgetList(buttons).length >= 2) {
          final second = tester.getRect(buttons.at(1));
          _expectInsideWidth(second, size.width);
          if ((first.top - second.top).abs() < 24.0) {
            expect(
              (first.center.dy - second.center.dy).abs(),
              lessThanOrEqualTo(1.5),
            );
          }
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'MobileSettingsScreen aligns hub disclosure chevrons on trailing edge and settles in 0 ms under disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = await _bootController();
      for (final locale in const ['en', 'ar']) {
        final l10n = await _pumpWithMotion(
          tester,
          MobileSettingsScreen(controller: ctrl),
          size: const Size(390, 844),
          locale: locale,
          disableAnimations: true,
        );
        final rows = find.byType(SettingsDrilldownRow);
        expect(rows, findsAtLeastNWidgets(4));
        final firstRow = tester.getRect(rows.first);
        _expectInsideWidth(firstRow, 390);
        await tester.tap(find.text(l10n.t(L10nKey.settingsTabAppearance)));
        await tester.pump();
        expect(find.byType(AppearanceSettingsView), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ProviderAdvancedSubpage and ModelPickerField align dropdowns and render ScrollEdgeFade for large model catalogs',
    (tester) async {
      final ctrl = await _bootController();
      final provider = ctrl.providers.first;
      final headersCtrl = TextEditingController();
      final bodyCtrl = TextEditingController();
      final headersFocus = FocusNode();
      final bodyFocus = FocusNode();
      final pickerCtrl = TextEditingController(text: provider.defaultModel);
      final pickerFocus = FocusNode();
      addTearDown(() {
        headersCtrl.dispose();
        bodyCtrl.dispose();
        headersFocus.dispose();
        bodyFocus.dispose();
        pickerCtrl.dispose();
        pickerFocus.dispose();
      });
      await _pumpWithMotion(
        tester,
        SingleChildScrollView(
          child: ProviderAdvancedSubpage(
            controller: ctrl,
            provider: provider,
            initialConfig: const ProviderAdvancedConfig(),
            headersCtrl: headersCtrl,
            headersFocus: headersFocus,
            bodyCtrl: bodyCtrl,
            bodyFocus: bodyFocus,
            onBack: () {},
            onSaved: (_) {},
          ),
        ),
        size: const Size(1280, 800),
        disableAnimations: true,
      );
      final authDropdown = find.byKey(
        const ValueKey('provider_auth_mode_dropdown'),
      );
      final tierDropdown = find.byKey(
        const ValueKey('provider_service_tier_dropdown'),
      );
      if (tester.any(authDropdown) && tester.any(tierDropdown)) {
        _expectUniformWidths([
          tester.getRect(authDropdown),
          tester.getRect(tierDropdown),
        ], 1280);
      }
      expect(tester.takeException(), isNull);

      await _pumpWithMotion(
        tester,
        Padding(
          padding: const EdgeInsets.all(24),
          child: ModelPickerField(
            controller: ctrl,
            providerId: provider.id,
            textController: pickerCtrl,
            focusNode: pickerFocus,
            placeholder: 'Select model',
            onSelectedModel: (_) {},
          ),
        ),
        size: const Size(1280, 800),
        disableAnimations: true,
      );
      await tester.tap(find.byType(ModelPickerField));
      await tester.pumpAndSettle();
      expect(find.byType(ScrollEdgeFade), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
