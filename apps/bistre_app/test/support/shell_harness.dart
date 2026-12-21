import 'dart:io';

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'recording_stub_gateway.dart';

export 'fake_context.dart'
    show
        kTestChatModel,
        kTestChatModelName,
        kTestLocalModel,
        kTestMiniModel,
        kTestMiniModelName,
        kTestProModel,
        kTestReasoningModel,
        kTestTtsModel;
export 'recording_stub_gateway.dart';

/// The layouts every UI behaviour is checked at.
enum ShellLayout {
  /// Phone, below the 720 dp breakpoint.
  phone(Size(390, 844)),

  /// Desktop window.
  desktop(Size(1280, 820));

  const ShellLayout(this.size);

  final Size size;
}

/// A running app shell over a [RecordingStubGateway], driven by real key, pointer and IME events.
class ShellHarness {
  ShellHarness._(this.tester, this.gateway, this.controller, this.l10n);

  final WidgetTester tester;
  final RecordingStubGateway gateway;
  final FolioController controller;
  final BistreLocalizationController l10n;

  /// Pumps [BistreApp] at [layout], [textScale] and [locale] (`ar` is RTL).
  static Future<ShellHarness> pump(
    WidgetTester tester, {
    ShellLayout layout = ShellLayout.desktop,
    double textScale = 1.0,
    String locale = 'en',
    RecordingStubGateway? gateway,
    DateTime Function()? clock,
    bool settle = true,
  }) async {
    tester.view.physicalSize = layout.size;
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    BistreFontManager.debugSystemFontsOverride ??= const <LocalFontEntry>[];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final l10n = loadShellCatalogs();
    final gw = gateway ?? RecordingStubGateway(seedConnectedOpenAi: true);
    final controller = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
      onLocaleSynced: l10n.setLocale,
      isDevEnvironment: true,
      clock: clock ?? DateTime.now,
    );
    await controller.bootstrap('memory');
    l10n.setLocale(locale);
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: controller),
    );
    if (settle) {
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
    } else {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }
    return ShellHarness._(tester, gw, controller, l10n);
  }

  /// Localized text for [key] in the active locale.
  String t(
    L10nKey key, [
    Map<String, Object?> args = const <String, Object?>{},
  ]) => l10n.t(key, args);

  /// Cancels controller timers (toasts, debounces, undo deletes) cleanly without 9s fake waits.
  Future<void> dispose() async {
    controller.dispose();
    await gateway.shutdown();
  }
}

/// Pumps [child] inside themed `MediaQuery` + `Directionality` + `BistreLocalizations` + `Overlay`.
Future<BistreLocalizationController> pumpThemed(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1280, 820),
  double textScale = 1.0,
  String locale = 'en',
  BistreThemeData theme = BistreThemeData.warmSepia,
  EdgeInsets padding = EdgeInsets.zero,
  EdgeInsets viewInsets = EdgeInsets.zero,
  bool withOverlay = true,
  bool settle = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final l10n = loadShellCatalogs()..setLocale(locale);
  final body = withOverlay
      ? Overlay(
          initialEntries: <OverlayEntry>[OverlayEntry(builder: (_) => child)],
        )
      : child;
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
        padding: padding,
        viewInsets: viewInsets,
      ),
      child: Directionality(
        textDirection: locale == 'ar' ? TextDirection.rtl : TextDirection.ltr,
        child: BistreLocalizations(
          controller: l10n,
          child: BistreTheme(data: theme, child: body),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
  } else {
    await tester.pump();
  }
  return l10n;
}

/// Deterministic frame pump helper avoiding unbounded `pumpAndSettle()` loops.
Future<void> pumpFrames(WidgetTester tester, [int count = 3]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Map<String, BistreLocaleCatalog>? _cachedShellCatalogs;

/// The en, vi and ar catalogs cached once per test isolate (reads minified
/// `assets/l10n/$code.bistre-l10n.json`, falling back to `l10n/catalog/`).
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
        : File('${minifiedRoot.path}/$code.bistre-l10n.json');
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
  double delta = 520,
}) async {
  final targetScrollable = scrollable ?? _findVerticalPageScrollable();
  if (finder.evaluate().isEmpty) {
    try {
      await tester.scrollUntilVisible(
        finder,
        delta,
        scrollable: targetScrollable,
        maxScrolls: 30,
      );
    } on StateError {
      await tester.scrollUntilVisible(
        finder,
        -delta,
        scrollable: targetScrollable,
        maxScrolls: 30,
      );
    }
  }
  final target = finder.evaluate().length > 1 ? finder.first : finder;
  await tester.ensureVisible(target);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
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
  return candidates.isEmpty
      ? find.byType(Scrollable).last
      : find.byElementPredicate((e) => identical(e, candidates.last));
}

Future<void> pumpUntilFound(WidgetTester t, Finder f, [int n = 200]) async {
  while (n-- > 0 && f.evaluate().isEmpty) {
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pump();
  }
}
