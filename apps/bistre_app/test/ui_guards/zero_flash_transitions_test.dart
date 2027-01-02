import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main_android.dart';
import 'package:bistre_app/main_desktop.dart';
import 'package:bistre_app/platform/font_manager.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const List<int> _kSampleDeltasMs = <int>[0, 16, 16, 16, 16, 32, 64];
const double _kMaxNearBlackFraction = 0.005;
const double _kMinLumaRatio = 0.85;

typedef _FrameStats = ({double nearBlackFraction, double meanLuma});
typedef _ShellCtx = ({
  FolioController ctrl,
  RecordingStubGateway gw,
  BistreLocalizationController l10n,
  GlobalKey key,
});

Future<_FrameStats> _sampleBoundary(WidgetTester tester, GlobalKey key) async =>
    (await tester.runAsync(() async {
      final ro =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await ro.toImage(pixelRatio: 0.25);
      try {
        final data = (await img.toByteData())!;
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        var pixels = 0, nearBlack = 0;
        var lumaSum = 0.0;
        for (var i = 0; i < bytes.length; i += 4) {
          final r = bytes[i], g = bytes[i + 1], b = bytes[i + 2];
          if (r < 16 && g < 16 && b < 16) nearBlack++;
          lumaSum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
          pixels++;
        }
        return (
          nearBlackFraction: pixels == 0 ? 1.0 : nearBlack / pixels,
          meanLuma: pixels == 0 ? 0.0 : lumaSum / pixels,
        );
      } finally {
        img.dispose();
      }
    }))!;

Future<void> _audit(
  WidgetTester tester,
  GlobalKey key,
  List<String> out,
  String label,
  Future<void> Function() trigger,
) async {
  final start = await _sampleBoundary(tester, key);
  await trigger();
  final samples = <(String, _FrameStats)>[];
  var elapsed = 0;
  for (final dt in _kSampleDeltasMs) {
    elapsed += dt;
    await tester.pump(Duration(milliseconds: dt));
    samples.add(('t=${elapsed}ms', await _sampleBoundary(tester, key)));
  }
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  final end = await _sampleBoundary(tester, key);
  samples.add(('settled', end));
  final floor = _kMinLumaRatio * math.min(start.meanLuma, end.meanLuma);
  for (final (tag, s) in samples) {
    if (s.nearBlackFraction > _kMaxNearBlackFraction) {
      out.add(
        '$label@$tag nearBlack=${s.nearBlackFraction.toStringAsFixed(4)}',
      );
    }
    if (s.meanLuma < floor) {
      out.add(
        '$label@$tag luma=${s.meanLuma.toStringAsFixed(1)} < ${floor.toStringAsFixed(1)}',
      );
    }
  }
}

Future<void> _runThemes(
  WidgetTester tester, {
  required bool desktop,
  required Future<void> Function(
    _ShellCtx app,
    String themeId,
    List<String> out,
  )
  body,
}) async {
  final violations = <String>[];
  BistreFontManager.debugSystemFontsOverride ??= const <LocalFontEntry>[];
  for (final themeId in const <String>['day', 'night']) {
    configureTestView(
      tester,
      desktop ? const Size(1024, 700) : const Size(390, 844),
    );
    final l10n = loadShellCatalogs();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.settings = gw.settings.copyWith(theme: themeId);
    gw.assistants.add(
      const EngineAssistant(
        id: 'ast-1',
        name: 'Systems Reviewer',
        roleSubtitle: 'Architecture',
        systemPrompt: 'Check invariants.',
        defaultMode: 'act',
        badgeCode: 'SR',
        isBuiltin: false,
        createdAtMs: 1000,
      ),
    );
    for (var i = 0; i < 36; i++) {
      final t = gw.seedThread(
        title: 'Archive topic $i',
        updatedAtMs: 1700000000000 - i * 10000,
      );
      if (i == 0) {
        gw.threads[gw.threads.length - 1] = EngineThread(
          id: t.id,
          workspaceId: t.workspaceId,
          title: t.title,
          mode: t.mode,
          isPinned: true,
          createdAtMs: t.createdAtMs,
          updatedAtMs: t.updatedAtMs,
        );
      }
    }
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
      onLocaleSynced: l10n.setLocale,
      onClockFormatSynced: l10n.setClockFormat,
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    l10n.setLocale('en');
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: desktop
            ? BistreDesktopApp(l10nController: l10n, folioController: ctrl)
            : BistreAndroidApp(l10nController: l10n, folioController: ctrl),
      ),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    try {
      await body(
        (ctrl: ctrl, gw: gw, l10n: l10n, key: key),
        themeId,
        violations,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
      await gw.shutdown();
    }
  }
  expect(violations, isEmpty, reason: violations.join('\n'));
}

Future<void> _sendCtrlB(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

void main() {
  testWidgets(
    'Zero-flash desktop transitions in Light and Dark preserve sidebar scroll',
    (tester) => _runThemes(
      tester,
      desktop: true,
      body: (app, themeId, out) async {
        Future<void> step(String tag, Future<void> Function() run) =>
            _audit(tester, app.key, out, '$themeId:$tag', run);
        await step(
          'settings_open',
          () async =>
              app.ctrl.settingsController.openSettings(SettingsTab.general),
        );
        await step(
          'settings_tab',
          () async =>
              app.ctrl.settingsController.openSettings(SettingsTab.appearance),
        );
        await step(
          'settings_close',
          () async => app.ctrl.settingsController.closeSettings(),
        );
        await step('sidebar_ctrl_b_close', () => _sendCtrlB(tester));
        await step('sidebar_ctrl_b_open', () => _sendCtrlB(tester));
        final chatScrollable = find.descendant(
          of: find.byType(FolioSidebar),
          matching: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          ),
        );
        final chatPos = tester
            .state<ScrollableState>(chatScrollable.first)
            .position;
        expect(chatPos.maxScrollExtent, greaterThan(120.0));
        chatPos.jumpTo(120.0);
        await tester.pump();
        await step(
          'sidebar_assistant',
          () async =>
              app.ctrl.settingsController.setSidebarTab(SidebarTab.assistant),
        );
        await step(
          'sidebar_pinned',
          () async =>
              app.ctrl.settingsController.setSidebarTab(SidebarTab.pinned),
        );
        await step(
          'sidebar_chat_return',
          () async =>
              app.ctrl.settingsController.setSidebarTab(SidebarTab.chat),
        );
        expect(chatPos.pixels, closeTo(120.0, 1.0));
      },
    ),
  );

  testWidgets(
    'Zero-flash mobile BistreAndroidApp transitions in Light and Dark',
    (tester) => _runThemes(
      tester,
      desktop: false,
      body: (app, themeId, out) async {
        Future<void> step(String tag, Future<void> Function() run) =>
            _audit(tester, app.key, out, '$themeId:$tag', run);
        await step(
          'mobile_settings_open',
          () async => app.ctrl.settingsController.openSettings(),
        );
        await step(
          'mobile_settings_close',
          () async => app.ctrl.settingsController.closeSettings(),
        );
        final drawerBtn = find.bySemanticsLabel(
          app.l10n.t(L10nKey.sidebarToggle),
        );
        await step('mobile_drawer_open', () => tester.tap(drawerBtn));
        await step(
          'mobile_sidebar_assistant',
          () async =>
              app.ctrl.settingsController.setSidebarTab(SidebarTab.assistant),
        );
        await step(
          'mobile_sidebar_chat',
          () async =>
              app.ctrl.settingsController.setSidebarTab(SidebarTab.chat),
        );
      },
    ),
  );
}
