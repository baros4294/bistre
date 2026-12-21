import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settings_fixtures.dart';
import 'shell_harness.dart';
import 'studio_fixtures.dart';

/// All 9 appearance preset keys verified in Appearance settings.
const kAllAppearancePresetKeys = <L10nKey>[
  L10nKey.settingsAppearancePresetWarmSepia,
  L10nKey.settingsAppearancePresetBlueCream,
  L10nKey.settingsAppearancePresetNightBlue,
  L10nKey.settingsAppearancePresetWarmIvory,
  L10nKey.settingsAppearancePresetDeepSepia,
  L10nKey.settingsAppearancePresetWarmDark,
  L10nKey.settingsAppearancePresetPureBlack,
  L10nKey.settingsAppearancePresetCleanPaper,
  L10nKey.settingsAppearancePresetDarkSlate,
];

/// Sample local stdio MCP server used by Agent tools settings tests.
const kStdioLocalFilesMcp = EngineMcpServerConfig(
  id: 'mcp_stdio_1',
  name: 'Local Files',
  transport: 'stdio',
  command: 'npx -y @modelcontextprotocol/server-filesystem',
);

/// Auto-compact percentage input-to-clamped-output table.
const kAutoCompactCases = <(String, int)>[
  ('70', 70),
  ('20', kAutoCompactMinPercent),
  ('120', kAutoCompactMaxPercent),
  ('abc', kAutoCompactMaxPercent),
];

/// Returns whether the [LabelControlLayout] inside [row] is stacked vertically.
bool isControlStacked(WidgetTester t, Finder row) => t
    .renderObject<RenderLabelControlLayout>(
      find.descendant(of: row, matching: find.byType(LabelControlLayout)),
    )
    .isStacked;

/// Opens [tab] in Settings (closing first when [reopen] is true) and settles.
Future<void> openSettingsTab(
  WidgetTester t,
  FolioController c,
  SettingsTab tab, {
  bool reopen = false,
  String? sectionKey,
}) async {
  if (reopen) {
    c.closeSettings();
    await t.pumpAndSettle(const Duration(milliseconds: 250));
  }
  if (sectionKey != null) {
    c.openSettingsAt(tab, sectionKey: sectionKey);
  } else {
    c.openSettings(tab);
  }
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

/// Creates a mouse gesture pointer with traditional focus highlighting for hover tests.
Future<TestGesture> createHoverMouse(WidgetTester t) async {
  FocusManager.instance.highlightStrategy =
      FocusHighlightStrategy.alwaysTraditional;
  addTearDown(
    () => FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.automatic,
  );
  final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
  addTearDown(mouse.removePointer);
  await mouse.addPointer(location: Offset.zero);
  return mouse;
}

/// Hovers a sidebar thread row named [title], opens its overflow menu, and clicks Delete.
Future<void> hoverAndClickThreadDelete(
  WidgetTester t,
  TestGesture mouse,
  ShellHarness s,
  String title,
) async {
  await mouse.moveTo(Offset.zero);
  await t.pump();
  final label = find.descendant(
    of: find.byType(FolioSidebar),
    matching: find.text(title),
  );
  await mouse.moveTo(t.getCenter(label));
  await t.pump(const Duration(milliseconds: 200));
  final tile = find.ancestor(of: label, matching: find.byType(ThreadListTile));
  await t.tap(
    find.descendant(
      of: tile,
      matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
    ),
  );
  await t.pump();
  await t.tap(find.text(s.t(L10nKey.threadDelete)));
  await t.pump();
}

/// Writes a 1x1 PNG into a temp directory registered for tear-down cleanup.
File createTempAvatarPng() {
  final tmp = Directory.systemTemp.createTempSync('bistre_avatar_test_');
  addTearDown(() => tmp.deleteSync(recursive: true));
  return File('${tmp.path}/me.png')
    ..writeAsBytesSync(base64Decode(kTinyPngB64));
}

/// Opens a modal dialog via [open], runs [body], then pops and settles.
Future<void> withNavigatorModal(
  WidgetTester t,
  Future<void> Function(BuildContext ctx) open,
  void Function() body,
) async {
  final ctx = t.element(find.byType(Navigator).first);
  final fut = open(ctx);
  await t.pumpAndSettle();
  body();
  Navigator.of(ctx).pop();
  await fut;
  await t.pumpAndSettle();
}

/// Scrolls the Updates & Storage view until [DiagnosticLogCard] is visible.
Future<Finder> scrollToDiagnosticLog(WidgetTester t) async {
  final lc = find.byType(DiagnosticLogCard);
  await t.scrollUntilVisible(
    lc,
    260,
    scrollable: find
        .descendant(
          of: find.byType(UpdatesStorageSettingsView),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await t.pumpAndSettle();
  return lc;
}

/// Builds a gateway stubbing OTA autoCheck=false plus diagnostic log read/clear.
(RecordingStubGateway, String Function()) wireOtaLogGateway() {
  var log =
      '2026-12-02T12:00:00Z [WARN] [provider] http_400_heal code=heal_gemini_step_list';
  final gw =
      wireOtaCheckGateway(
          check: makeOtaCheck('2.5.0', '2.5.0', available: false),
          autoCheck: false,
        )
        ..on<String>('getDiagnosticLog', (_) => log)
        ..on<void>('clearDiagnosticLog', (_) => log = '');
  return (gw, () => log);
}

/// Builds a gateway whose `searchMcpRegistry` fails with unreachable diagnostic.
RecordingStubGateway wireMcpRegistryErrorGateway() =>
    RecordingStubGateway(seedConnectedOpenAi: true)..on<EngineMcpRegistryPage>(
      'searchMcpRegistry',
      (_) => throw StateError('diag.mcp.registry_unreachable'),
    );
