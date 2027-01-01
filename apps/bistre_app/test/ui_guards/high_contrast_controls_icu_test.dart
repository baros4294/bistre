import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/command_palette_entries.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/host_bridge.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/test_helpers.dart';

BistreLocalizationController _loadLocaleSync(String code) {
  final bytes = File('assets/l10n/$code.bin.gz').readAsBytesSync();
  final catalog = decodeLocaleCatalogBinGz(code, bytes);
  return BistreLocalizationController(
    catalogs: <String, BistreLocaleCatalog>{
      'en': BistreLocalizationController.embeddedEnglishCatalog,
      code: catalog,
    },
    initialLocale: code,
  );
}

void main() {
  test('High contrast presets keep borders, fills, scrims opaque', () {
    for (final id in <String>['day', 'night']) {
      final isDark = id == 'night';
      final theme = BistreThemeData.resolve(
        isDark: isDark,
        themeId: id,
        highContrast: true,
      );
      final surfaces = <int>[
        theme.bgCanvas.toARGB32(),
        theme.bgSurface.toARGB32(),
        theme.bgElevated.toARGB32(),
        theme.hoverTint.toARGB32(),
      ];
      expect(theme.hoverTint.a, 1.0, reason: '$id hoverTint opaque');
      expect(theme.selectionFill.a, 1.0, reason: '$id selectionFill opaque');
      expect(theme.scrim.a, 1.0, reason: '$id scrim opaque');
      expect(theme.borderHairline.a, 1.0, reason: '$id borderHairline opaque');
      expect(theme.borderControl.a, 1.0, reason: '$id borderControl opaque');
      expect(
        hoverPressTint(theme, pressed: true).a,
        1.0,
        reason: '$id pressed hoverPressTint opaque',
      );
      expect(
        BistreContrast.minContrastAcross(
          theme.borderHairline.toARGB32(),
          surfaces,
        ),
        greaterThanOrEqualTo(3.0),
        reason: '$id borderHairline WCAG 1.4.11 >= 3:1',
      );
      expect(
        BistreContrast.minContrastAcross(
          theme.borderControl.toARGB32(),
          surfaces,
        ),
        greaterThanOrEqualTo(7.0),
        reason: '$id borderControl HC >= 7:1',
      );
      final hoverBorder = Color(
        BistreContrast.resolveHoverBorder(
          inkPrimary: theme.inkPrimary.toARGB32(),
          inkSecondary: theme.inkSecondary.toARGB32(),
          isDark: theme.isDark,
          reducedEffects: theme.reducedEffects,
        ),
      );
      expect(hoverBorder.a, 1.0, reason: '$id dropdown hoverBorder opaque');
      expect(
        BistreContrast.minContrastAcross(hoverBorder.toARGB32(), surfaces),
        greaterThanOrEqualTo(7.0),
        reason: '$id dropdown hoverBorder HC >= 7:1',
      );
    }
  });

  test('deriveSecondaryAccent enforces APCA Lc 60 across themes', () {
    const customAccents = <int>[
      0xFF8A7A6A,
      0xFF2B6CB0,
      0xFFB7791F,
      0xFF2F855A,
      0xFFD69E2E,
    ];
    for (final preset in BistreThemePreset.presets) {
      for (final hc in <bool>[false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: hc,
        );
        final surfaces = <int>[
          theme.bgCanvas.toARGB32(),
          theme.bgSurface.toARGB32(),
          theme.bgElevated.toARGB32(),
        ];
        final minRatio = hc ? 7.0 : 4.5;
        for (final seed in customAccents) {
          final derived = BistreContrast.deriveSecondaryAccent(
            seed,
            surfaces,
            isDark: theme.isDark,
            minRatio: minRatio,
          );
          expect(
            BistreContrast.minContrastAcross(derived, surfaces),
            greaterThanOrEqualTo(minRatio),
            reason: '${preset.id} hc=$hc seed=$seed WCAG >= $minRatio',
          );
          expect(
            BistreContrast.minApcaAcross(derived, surfaces),
            greaterThanOrEqualTo(60.0),
            reason: '${preset.id} hc=$hc seed=$seed APCA |Lc| >= 60',
          );
        }
      }
    }
  });

  testWidgets('High contrast dropdown hover border stays opaque', (
    tester,
  ) async {
    final theme = BistreThemeData.resolve(
      isDark: false,
      themeId: 'day',
      highContrast: true,
    );
    await pumpFresh(
      tester,
      BistreTheme(
        data: theme,
        child: Center(
          child: BistreDropdown<String>(
            options: const <BistreDropdownOption<String>>[
              BistreDropdownOption<String>(value: 'a', label: 'Alpha'),
              BistreDropdownOption<String>(value: 'b', label: 'Beta'),
            ],
            selected: 'a',
            onSelected: (_) {},
          ),
        ),
      ),
    );
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(find.text('Alpha')));
    await tester.pump();
    final deco = tester
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .map((w) => w.decoration)
        .whereType<BoxDecoration>()
        .firstWhere((d) => d.border != null);
    final borderColor = (deco.border! as Border).top.color;
    expect(borderColor.a, 1.0);
    expect(
      BistreContrast.contrastRatio(
        borderColor.toARGB32(),
        theme.bgSurface.toARGB32(),
      ),
      greaterThanOrEqualTo(7.0),
    );
  });

  testWidgets('High contrast phone popover backdrop uses opaque scrim', (
    tester,
  ) async {
    final theme = BistreThemeData.resolve(
      isDark: false,
      themeId: 'day',
      highContrast: true,
    );
    final link = LayerLink();
    await pumpFresh(
      tester,
      BistreTheme(
        data: theme,
        child: Builder(
          builder: (anchorCtx) => Stack(
            children: <Widget>[
              CompositedTransformTarget(
                link: link,
                child: const SizedBox(width: 40, height: 32),
              ),
              BistreAnchoredPopover(
                anchorContext: anchorCtx,
                link: link,
                onDismiss: () {},
                preferredWidth: 200,
                child: const Text('Popover body'),
              ),
            ],
          ),
        ),
      ),
      size: const Size(390, 844),
    );
    final colored = tester
        .widgetList<ColoredBox>(find.byType(ColoredBox))
        .where((b) => b.color == theme.scrim);
    expect(colored, isNotEmpty);
    expect(colored.first.color.a, 1.0);
  });

  testWidgets('Dropdown minTriggerWidth scales at 200% on 320dp', (
    tester,
  ) async {
    await pumpFresh(
      tester,
      Align(
        alignment: Alignment.topLeft,
        child: BistreDropdown<String>(
          minTriggerWidth: 112,
          options: const <BistreDropdownOption<String>>[
            BistreDropdownOption<String>(
              value: 'long',
              label: 'Extended Label',
            ),
          ],
          selected: 'long',
          onSelected: (_) {},
        ),
      ),
      size: const Size(320, 480),
      textScale: 2.0,
    );
    expect(tester.takeException(), isNull);
    final box = tester.getSize(find.byType(BistreDropdown<String>));
    expect(box.width, greaterThan(112.0));
    expect(box.width, lessThanOrEqualTo(320.0));
  });

  testWidgets('SegmentedControl scales height at 200% on 320dp', (
    tester,
  ) async {
    await pumpFresh(
      tester,
      IntrinsicHeight(
        child: BistreSegmentedControl<String>(
          options: const <BistreSegmentedOption<String>>[
            BistreSegmentedOption<String>(value: 'a', label: 'Day'),
            BistreSegmentedOption<String>(value: 'b', label: 'Night'),
          ],
          selected: 'a',
          onSelected: (_) {},
        ),
      ),
      size: const Size(320, 480),
      textScale: 2.0,
    );
    expect(tester.takeException(), isNull);
    final box = tester.getSize(find.byType(BistreSegmentedControl<String>));
    expect(box.height, greaterThan(33.0));
  });

  testWidgets('SelectableModelRow renders isolated displayName', (
    tester,
  ) async {
    final l10n = BistreLocalizationController();
    addTearDown(l10n.dispose);
    const named = EngineProviderModel(
      id: 'acme/alpha-70b',
      displayName: 'Alpha 70B',
    );
    const unnamed = EngineProviderModel(id: 'acme/raw-id', displayName: '');
    String? tappedId;
    await pumpFresh(
      tester,
      BistreLocalizations(
        controller: l10n,
        child: Column(
          children: <Widget>[
            SelectableModelRow(
              model: named,
              selected: true,
              onTap: () => tappedId = named.id,
              onConfigure: () {},
              onHide: () {},
            ),
            SelectableModelRow(
              model: unnamed,
              selected: false,
              onTap: () => tappedId = unnamed.id,
              onConfigure: () {},
              onHide: () {},
            ),
          ],
        ),
      ),
    );
    expect(find.text(bidiIsolateLtr('Alpha 70B')), findsOneWidget);
    expect(find.text('acme/alpha-70b'), findsNothing);
    expect(find.text(bidiIsolateLtr('acme/raw-id')), findsOneWidget);
    await tester.tap(find.text(bidiIsolateLtr('Alpha 70B')));
    await tester.pump();
    expect(tappedId, 'acme/alpha-70b');
  });

  test('Command palette model entries use isolated displayName', () async {
    final l10n = BistreLocalizationController();
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'Spec',
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      l10n.dispose();
      await gw.shutdown();
    });
    const provider = EngineProvider(
      id: 'prov_1',
      name: 'TestLab',
      dialect: 'openai_compatible',
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'acme/alpha-70b',
      keyHint: '****',
      hasApiKey: true,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 0,
      updatedAtMs: 0,
    );
    ctrl.catalog.providers = const <EngineProvider>[provider];
    ctrl.catalog.modelsByProvider['prov_1'] = const <EngineProviderModel>[
      EngineProviderModel(id: 'acme/alpha-70b', displayName: 'Alpha 70B'),
      EngineProviderModel(id: 'acme/fallback-1', displayName: ''),
    ];
    final entries = buildCommandPaletteModelEntries(
      ctrl,
      l10n.t(L10nKey.paletteSectionModels),
      provider.id,
      provider.name,
      provider.defaultModel,
    );
    final labels = entries.map((e) => e.label).toList();
    expect(labels, <String>[
      bidiIsolateLtr('Alpha 70B'),
      bidiIsolateLtr('acme/fallback-1'),
    ]);
    expect(labels, isNot(contains('acme/alpha-70b')));
    await ctrl.threadController.createNewFolio();
    entries.first.onRun();
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeThread?.modelIdOverride, 'acme/alpha-70b');
  });

  test('Parameterized ICU templates isolate bidi across en, vi, ar', () {
    final en = BistreLocalizationController();
    final vi = _loadLocaleSync('vi');
    final ar = _loadLocaleSync('ar');
    addTearDown(() {
      en.dispose();
      vi.dispose();
      ar.dispose();
    });
    final alertAr = HostAlertBridge.formatAlertBody(
      kind: 'complete',
      threadTitle: 'Spec',
      masked: false,
      translateKey: ar.t,
    );
    expect(alertAr, '${bidiIsolateAuto('Spec')}: الرد جاهز');
    expect(
      en.t(L10nKey.composerAttachmentsSummarySized, <String, Object?>{
        'count': bidiIsolateLtr('2'),
        'size': bidiIsolateLtr('4.2 MB'),
      }),
      'Attach file: ${bidiIsolateLtr('2')} (${bidiIsolateLtr('4.2 MB')})',
    );
    expect(
      ar.t(L10nKey.composerAttachmentsSummarySized, <String, Object?>{
        'count': bidiIsolateLtr('2'),
        'size': bidiIsolateLtr('4.2 MB'),
      }),
      'إرفاق ملف: ${bidiIsolateLtr('2')} (${bidiIsolateLtr('4.2 MB')})',
    );
    expect(
      vi.t(L10nKey.studioPromptToolCount, const <String, Object?>{'count': 3}),
      '3 công cụ',
    );
    expect(
      ar.t(L10nKey.studioPromptToolCount, const <String, Object?>{'count': 2}),
      'أداتان',
    );
    expect(
      ar.t(L10nKey.audioSpeedAnnouncement, <String, Object?>{
        'speed': bidiIsolateLtr('1.5x'),
      }),
      'سرعة التشغيل ${bidiIsolateLtr('1.5x')}',
    );
  });
}
