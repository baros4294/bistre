import 'dart:io';

import 'package:bistre_app/app/bistre_app_bootstrap.dart';
import 'package:bistre_app/app/bistre_root_app_shell.dart';
import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_screen.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

const int _kMinProdSloc = 30;
const int _kMaxProdSloc = 450;

int _countProdSloc(String source) {
  var count = 0;
  for (final raw in source.split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('//')) continue;
    count++;
  }
  return count;
}

Directory _resolveLibDir(String subDir) {
  final direct = Directory('lib/$subDir');
  if (direct.existsSync()) return direct;
  return Directory('apps/bistre_app/lib/$subDir');
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
  });

  group('App shell bootstrap, locale switching, motion, and SLOC alignment', () {
    testWidgets(
      'root shell honors two-phase boot gate and mounts WidgetsApp on ready',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        gw.seedThread(title: 'Boot Check', updatedAtMs: 2000);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() {
          ctrl.dispose();
          l10n.dispose();
        });

        await tester.pumpWidget(
          BistreRootAppShell(
            l10nController: l10n,
            folioController: ctrl,
            appTitle: () => l10n.t(L10nKey.appTitle),
            debugUseTwoPhaseBootGate: true,
            home: const Text('ShellReady'),
          ),
        );
        expect(ctrl.bootState, BootState.loading);
        expect(find.byType(ColoredBox), findsOneWidget);
        expect(find.byType(WidgetsApp), findsNothing);

        await ctrl.lifecycleController.bootstrap('memory');
        await tester.pumpAndSettle();

        expect(ctrl.bootState, BootState.ready);
        expect(find.byType(WidgetsApp), findsOneWidget);
        expect(find.text('ShellReady'), findsOneWidget);
      },
    );

    testWidgets(
      'clock format change does not rebuild root WidgetsApp or retrigger onLanguageChanged',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() {
          ctrl.dispose();
          l10n.dispose();
        });
        await ctrl.lifecycleController.bootstrap('memory');

        var languageCallbacks = 0;
        var titleReads = 0;
        await tester.pumpWidget(
          BistreAppShellHost(
            l10nController: l10n,
            folioController: ctrl,
            onLanguageChanged: () => languageCallbacks++,
            home: Builder(
              builder: (ctx) {
                final active = BistreLocalizations.of(ctx);
                titleReads++;
                return Text(
                  active.formatClockTime(DateTime(2026, 3, 14, 14, 5)),
                );
              },
            ),
          ),
        );
        await tester.pump();
        expect(languageCallbacks, 1);
        expect(find.text('14:05'), findsOneWidget);

        l10n.setClockFormat('12h');
        await tester.pump();
        expect(languageCallbacks, 1);
        expect(find.text('2:05 PM'), findsOneWidget);
        expect(titleReads, 2);

        l10n.setLocale('ar');
        await tester.pump();
        expect(languageCallbacks, 2);
      },
    );

    testWidgets(
      'locale switching toggles LTR/RTL directionality and isolates RTL numeric tokens',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() {
          ctrl.dispose();
          l10n.dispose();
        });
        await ctrl.lifecycleController.bootstrap('memory');

        TextDirection? observedDir;
        await tester.pumpWidget(
          BistreRootAppShell(
            l10nController: l10n,
            folioController: ctrl,
            appTitle: () => l10n.t(L10nKey.appTitle),
            debugUseTwoPhaseBootGate: false,
            home: Builder(
              builder: (ctx) {
                observedDir = Directionality.of(ctx);
                return Text(BistreLocalizations.of(ctx).t(L10nKey.appTitle));
              },
            ),
          ),
        );
        expect(observedDir, TextDirection.ltr);
        expect(l10n.compactCount(-1500), '-1.5k');

        l10n.setLocale('ar');
        await tester.pump();
        expect(observedDir, TextDirection.rtl);
        expect(
          l10n.formatClockTime(DateTime(2026, 4, 6, 14, 5)),
          '\u206614:05\u2069',
        );
        expect(
          l10n.formatIsoDate(DateTime(2026, 4, 6)),
          '\u20662026-04-06\u2069',
        );
        expect(l10n.fileSize(1536), startsWith('\u20661.5\u2069'));
        expect(
          l10n.formatDuration(400, showMilliseconds: true),
          startsWith('\u2066400\u2069'),
        );

        l10n.setLocale('en');
        await tester.pump();
        expect(observedDir, TextDirection.ltr);
      },
    );

    testWidgets(
      '200% text scale renders root shell in English LTR and Arabic RTL with zero overflow',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        gw.seedThread(title: 'Scale Audit', updatedAtMs: 2000);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          ctrl.dispose();
          l10n.dispose();
        });
        await ctrl.lifecycleController.bootstrap('memory');

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(1280, 800),
              textScaler: TextScaler.linear(2.0),
            ),
            child: BistreRootAppShell(
              l10nController: l10n,
              folioController: ctrl,
              appTitle: () => l10n.t(L10nKey.appTitle),
              debugUseTwoPhaseBootGate: false,
              home: FolioShellScreen(controller: ctrl),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        l10n.setLocale('ar');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'disableAnimations: true settles BistrePageRoute transitions in 0 ms',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() {
          ctrl.dispose();
          l10n.dispose();
        });
        await ctrl.lifecycleController.bootstrap('memory');

        late BuildContext navCtx;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(800, 600),
              disableAnimations: true,
            ),
            child: BistreRootAppShell(
              l10nController: l10n,
              folioController: ctrl,
              appTitle: () => l10n.t(L10nKey.appTitle),
              debugUseTwoPhaseBootGate: false,
              home: Builder(
                builder: (ctx) {
                  navCtx = ctx;
                  return const Text('RootPage');
                },
              ),
            ),
          ),
        );
        await tester.pump();

        final app = tester.widget<WidgetsApp>(find.byType(WidgetsApp));
        final route = app.pageRouteBuilder!<void>(
          const RouteSettings(name: '/detail'),
          (_) => const Text('DetailPage'),
        ) as BistrePageRoute<void>;
        expect(route.transitionDuration, Duration.zero);
        expect(route.reverseTransitionDuration, Duration.zero);

        Navigator.of(navCtx).push<void>(route);
        await tester.pump();
        expect(find.text('DetailPage'), findsOneWidget);
      },
    );

    test('SearchNotifier deduplicates empty-list updates', () {
      final notifier = SearchNotifier();
      addTearDown(notifier.dispose);
      var notifications = 0;
      notifier.addListener(() => notifications++);

      notifier.update(
        query: '',
        hits: <EngineSearchHit>[],
        matches: const [],
        activeMatchIndex: -1,
      );
      expect(notifications, 0);

      notifier.update(query: 'alpha');
      expect(notifications, 1);

      notifier.clear();
      expect(notifications, 2);
      notifier.clear();
      expect(notifications, 2);
    });

    testWidgets(
      'BistreAppShellHost defers platform listener and language sync until post-frame',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
          translateKey: l10n.t,
        );
        addTearDown(() {
          ctrl.dispose();
          l10n.dispose();
        });

        var attachCalls = 0;
        var detachCalls = 0;
        var langCalls = 0;
        int? attachDuringFirstBuild;
        int? langDuringFirstBuild;

        await tester.pumpWidget(
          BistreAppShellHost(
            l10nController: l10n,
            folioController: ctrl,
            onLanguageChanged: () => langCalls++,
            onAttachPlatformListeners: (_) {
              attachCalls++;
              return () => detachCalls++;
            },
            home: Builder(
              builder: (_) {
                attachDuringFirstBuild ??= attachCalls;
                langDuringFirstBuild ??= langCalls;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        expect(attachDuringFirstBuild, 0);
        expect(langDuringFirstBuild, 0);
        expect(attachCalls, 1);
        expect(langCalls, 1);
        expect(detachCalls, 0);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(detachCalls, 1);
      },
    );

    test('all hand-written production files in lib/app and lib/l10n stay within 30..=450 prod SLOC', () {
      for (final subDir in const <String>['app', 'l10n']) {
        final dir = _resolveLibDir(subDir);
        expect(dir.existsSync(), isTrue, reason: 'lib/$subDir must exist');
        final files = dir
            .listSync()
            .whereType<File>()
            .where(
              (f) => f.path.endsWith('.dart') && !f.path.endsWith('.g.dart'),
            )
            .toList();
        expect(files, isNotEmpty, reason: 'lib/$subDir must have Dart files');
        for (final file in files) {
          final content = file.readAsStringSync();
          final sloc = _countProdSloc(content);
          expect(
            sloc,
            inInclusiveRange(_kMinProdSloc, _kMaxProdSloc),
            reason:
                '${file.path} has $sloc prod SLOC (budget $_kMinProdSloc..=$_kMaxProdSloc)',
          );
          expect(
            content.contains('\u2014'),
            isFalse,
            reason: '${file.path} must not contain em dashes',
          );
        }
      }
    });
  });
}
