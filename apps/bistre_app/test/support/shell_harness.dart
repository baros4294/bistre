import 'dart:io';

import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_engine_gateway.dart';

/// The layouts every UI behaviour is checked at (AGENTS section 2).
enum ShellLayout {
  /// Phone, below the 720 dp breakpoint.
  phone(Size(390, 844)),

  /// Desktop window.
  desktop(Size(1280, 820));

  const ShellLayout(this.size);

  final Size size;
}

/// A running app shell over a [FakeEngineGateway], driven by real key, pointer and IME events.
class ShellHarness {
  ShellHarness._(this.tester, this.gateway, this.controller, this.l10n);

  final WidgetTester tester;
  final FakeEngineGateway gateway;
  final FolioController controller;
  final BistreLocalizationController l10n;

  /// Pumps [BistreApp] at [layout], [textScale] and [locale] (`ar` is RTL).
  static Future<ShellHarness> pump(
    WidgetTester tester, {
    ShellLayout layout = ShellLayout.desktop,
    double textScale = 1.0,
    String locale = 'en',
    FakeEngineGateway? gateway,
    DateTime Function()? clock,
  }) async {
    tester.view.physicalSize = layout.size;
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final l10n = loadShellCatalogs();
    final gw = gateway ?? FakeEngineGateway(seedConnectedOpenAi: true);
    final controller = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
      onLocaleSynced: l10n.setLocale,
      isDevEnvironment: true,
      clock: clock ?? DateTime.now,
    );
    await controller.bootstrap('memory');
    // Bootstrap syncs the saved locale; the requested one is applied after it.
    l10n.setLocale(locale);
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: controller),
    );
    await tester.pumpAndSettle();
    return ShellHarness._(tester, gw, controller, l10n);
  }

  /// Localized text for [key] in the active locale.
  String t(
    L10nKey key, [
    Map<String, Object?> args = const <String, Object?>{},
  ]) => l10n.t(key, args);
}

Map<String, BistreLocaleCatalog>? _cachedShellCatalogs;

/// The en, vi and ar catalogs cached once per test isolate (reads minified `assets/l10n/`
/// when present, falling back to `l10n/catalog/`).
BistreLocalizationController loadShellCatalogs() {
  final cached = _cachedShellCatalogs;
  if (cached != null) {
    return BistreLocalizationController(catalogs: cached);
  }
  final minifiedRoot = Directory('assets/l10n').existsSync()
      ? Directory('assets/l10n')
      : Directory('apps/bistre_app/assets/l10n').existsSync()
      ? Directory('apps/bistre_app/assets/l10n')
      : null;
  final fallbackRoot = Directory('../../l10n/catalog').existsSync()
      ? Directory('../../l10n/catalog')
      : Directory('l10n/catalog');
  final catalogs = <String, BistreLocaleCatalog>{};
  for (final code in const <String>['en', 'vi', 'ar']) {
    final minFile = minifiedRoot == null
        ? null
        : File('${minifiedRoot.path}/$code.json');
    final file = minFile != null && minFile.existsSync()
        ? minFile
        : File('${fallbackRoot.path}/$code.bistre-l10n.json');
    catalogs[code] = BistreLocaleCatalog.fromJsonString(
      file.readAsStringSync(),
    );
  }
  _cachedShellCatalogs = Map<String, BistreLocaleCatalog>.unmodifiable(
    catalogs,
  );
  return BistreLocalizationController(catalogs: _cachedShellCatalogs!);
}

/// Scrolls the active vertical page scrollable (excluding text-field internals) until [finder]
/// is built and visible inside a lazy `ListView` / `CustomScrollView`, then settles.
Future<void> scrollSettingsTo(
  WidgetTester tester,
  Finder finder, {
  Finder? scrollable,
  double delta = 260,
}) async {
  final targetScrollable = scrollable ?? _findVerticalPageScrollable();
  if (finder.evaluate().isEmpty) {
    try {
      await tester.scrollUntilVisible(
        finder,
        delta,
        scrollable: targetScrollable,
        maxScrolls: 45,
      );
    } on StateError {
      await tester.scrollUntilVisible(
        finder,
        -delta,
        scrollable: targetScrollable,
        maxScrolls: 45,
      );
    }
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Finder _findVerticalPageScrollable() {
  final candidates = find.byType(Scrollable).evaluate().where((e) {
    final s = e.widget as Scrollable;
    if (s.axisDirection != AxisDirection.down) return false;
    if (e.findAncestorWidgetOfExactType<EditableText>() != null) return false;
    final state = (e as StatefulElement).state as ScrollableState;
    return state.position.hasContentDimensions &&
        state.position.maxScrollExtent > 0;
  }).toList();
  if (candidates.isEmpty) {
    return find.byType(Scrollable).last;
  }
  return find.byElementPredicate((e) => identical(e, candidates.last));
}
