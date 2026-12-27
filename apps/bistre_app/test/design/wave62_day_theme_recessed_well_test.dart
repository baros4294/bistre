import 'dart:io';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/assistants/assistant_capability_picker.dart';
import 'package:bistre_app/features/settings/agent/mcp_directory_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_directory_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

double _lum(Color c) => BistreContrast.relativeLuminance(c.toARGB32());

double _cr(Color fg, Color bg) =>
    BistreContrast.contrastRatio(fg.toARGB32(), bg.toARGB32());

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    if (File('${dir.path}/docs/tokens/sepia_palettes.json').existsSync()) {
      return dir;
    }
    dir = dir.parent;
  }
  throw StateError('Could not locate repository root.');
}

void main() {
  test('Wave 62: Day warmSepia enforces archival luminance ladder, zero muddy cast, and WCAG AA/AAA', () {
    const t = BistreThemeData.warmSepia;
    final hoverSurf = Color(
      BistreContrast.alphaBlend(t.hoverTint.toARGB32(), t.bgSurface.toARGB32()),
    );
    final surfaces = <Color>[
      t.bgCanvas,
      t.bgSurface,
      t.bgElevated,
      hoverSurf,
      t.codeBg!,
      t.bgRecessed,
    ];

    expect(_lum(t.bgElevated), greaterThan(_lum(t.bgCanvas)));
    expect(_lum(t.bgCanvas), greaterThan(_lum(t.bgSurface)));
    expect(_lum(t.bgSurface), greaterThan(_lum(t.codeBg!)));
    expect(_lum(t.bgSurface), greaterThan(_lum(t.bgRecessed)));
    expect(_cr(t.bgSurface, t.bgCanvas), greaterThanOrEqualTo(1.08));
    expect(_cr(t.bgElevated, t.bgSurface), greaterThanOrEqualTo(1.12));

    // Keep Day surfaces in crisp warm archival stone (no muddy yellow-tan cast).
    for (final s in <Color>[t.bgCanvas, t.bgSurface, t.bgElevated]) {
      final r = (s.toARGB32() >> 16) & 0xFF;
      final b = s.toARGB32() & 0xFF;
      expect((r - b).abs(), lessThanOrEqualTo(12));
    }

    var minPri = 21.0;
    var minSec = 21.0;
    var minMuted = 21.0;
    var minAccent = 21.0;
    for (final bg in surfaces) {
      final pri = _cr(t.inkPrimary, bg);
      final sec = _cr(t.inkSecondary, bg);
      final mut = _cr(t.inkMuted, bg);
      if (pri < minPri) minPri = pri;
      if (sec < minSec) minSec = sec;
      if (mut < minMuted) minMuted = mut;
      for (final accent in <Color>[
        t.accentWax,
        t.accentBrass,
        t.statusOk,
        t.statusWarn,
        t.statusErr,
      ]) {
        final r = _cr(accent, bg);
        if (r < minAccent) minAccent = r;
      }
    }
    expect(minPri, greaterThanOrEqualTo(12.0));
    expect(minSec, greaterThanOrEqualTo(6.5));
    expect(minMuted, greaterThanOrEqualTo(4.5));
    expect(minAccent, greaterThanOrEqualTo(4.5));
    expect(_cr(t.onAccentWax, t.accentWax), greaterThanOrEqualTo(7.0));
    expect(_cr(t.borderControl, t.bgSurface), greaterThanOrEqualTo(3.5));

    final hc = BistreThemeData.resolve(
      isDark: false,
      themeId: 'day',
      highContrast: true,
      reducedEffects: true,
    );
    expect(_cr(hc.inkPrimary, hc.bgElevated), greaterThanOrEqualTo(10.0));
    expect(_cr(hc.inkMuted, hc.bgSurface), greaterThanOrEqualTo(7.0));
    expect(_cr(hc.borderControl, hc.bgSurface), greaterThanOrEqualTo(4.5));
  });

  test('Wave 62: recessedSurfaceOn stays strictly darker than host across all 4 presets with WCAG AA ink', () {
    var allDarker = true;
    var minPri = 21.0;
    var minSec = 21.0;
    var minMut = 21.0;
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      for (final host in <Color>[t.bgCanvas, t.bgSurface]) {
        final recessed = t.recessedSurfaceOn(host);
        if (_lum(recessed) >= _lum(host)) allDarker = false;
        final p = _cr(t.inkPrimary, recessed);
        final s = _cr(t.inkSecondary, recessed);
        final m = _cr(t.inkMuted, recessed);
        if (p < minPri) minPri = p;
        if (s < minSec) minSec = s;
        if (m < minMut) minMut = m;
      }
      final sw = ArchitecturalSwitchPainter(
        progress: 0.0,
        press: 0.0,
        theme: t,
        enabled: true,
        hovered: false,
        isRtl: false,
      );
      final (offTrack, onTrack) = sw.resolveTrackFills();
      expect(_lum(offTrack), lessThan(_lum(t.bgSurface)), reason: preset.id);
      expect(_cr(t.onAccentWax, onTrack), greaterThanOrEqualTo(4.5));
    }
    expect(allDarker, isTrue);
    expect(minPri, greaterThanOrEqualTo(10.0));
    expect(minSec, greaterThanOrEqualTo(6.0));
    expect(minMut, greaterThanOrEqualTo(4.5));
  });

  test('Wave 62: targeted widget sources contain zero inkPrimary.withValues recessed-well inversions', () {
    final root = _repoRoot();
    const guardedFiles = <String>[
      'apps/bistre_app/lib/features/sidebar/folio_sidebar.dart',
      'apps/bistre_app/lib/features/sidebar/assistant_directory_pane.dart',
      'apps/bistre_app/lib/features/assistants/assistant_capability_picker.dart',
      'apps/bistre_app/lib/features/settings/agent/mcp_server_row.dart',
      'apps/bistre_app/lib/features/settings/agent/mcp_directory_workspace.dart',
      'apps/bistre_app/lib/design/controls/bistre_switch.dart',
      'apps/bistre_app/lib/design/controls/bistre_segmented_control.dart',
    ];
    final bad = <String>[];
    for (final rel in guardedFiles) {
      final src = File('${root.path}/$rel').readAsStringSync();
      if (src.contains('inkPrimary.withValues')) bad.add(rel);
    }
    expect(bad, isEmpty, reason: 'Recessed-well inversion in: $bad');
  });

  testWidgets(
    'Wave 62: Sidebar, Assistant, Capability Picker, and MCP wells render recessed in Night & Pure Black and fit 320dp/200%/RTL/vi',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Archival Day Audit', updatedAtMs: 2000);
      final addFocus = FocusNode();
      addTearDown(addFocus.dispose);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');

      for (final themeId in const <String>['day', 'night', 'pure_black']) {
        final theme = BistreThemeData.resolve(
          isDark: themeId != 'day',
          themeId: themeId,
        );
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(
                  height: 360,
                  child: FolioSidebar(
                    controller: ctrl,
                    onSelectThreadComplete: () {},
                  ),
                ),
                SizedBox(
                  height: 240,
                  child: AssistantDirectoryPane(
                    controller: ctrl,
                    onSelectAssistant: (_) {},
                    onCreateAssistant: () {},
                    onEditAssistant: (_) {},
                    onDeleteAssistant: (_) {},
                  ),
                ),
                AssistantCapabilityPicker(
                  controller: ctrl,
                  config: AssistantToolConfig.empty,
                  onChanged: (_) {},
                ),
                McpDirectoryWorkspace(
                  controller: ctrl,
                  outcomes: const <String, McpDiscoveryOutcome>{},
                  discoveringBusy: false,
                  registryOpen: false,
                  addBtnFocus: addFocus,
                  onOpenAdd: () {},
                  onToggleRegistry: () {},
                  onDiscoverServer: (_) {},
                ),
              ],
            ),
          ),
          theme: theme,
          size: const Size(420, 900),
          settle: true,
        );
        final searchInput = find.byKey(const Key('sidebar_assistant_search'));
        final box =
            tester
                    .widget<DecoratedBox>(
                      find
                          .ancestor(
                            of: searchInput,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(_lum(box.color!), lessThan(_lum(theme.bgSurface)));
      }

      // Verify 320 dp narrow phone + 200% text scale across Arabic RTL and Vietnamese.
      for (final locale in const <String>['ar', 'vi']) {
        final l10n = BistreLocalizationController()..setLocale(locale);
        addTearDown(l10n.dispose);
        await pumpThemed(
          tester,
          SizedBox(
            width: 320,
            height: 640,
            child: FolioSidebar(
              controller: ctrl,
              onSelectThreadComplete: () {},
            ),
          ),
          locale: locale,
          size: const Size(320, 640),
          textScale: 2.0,
        );
        expect(tester.takeException(), isNull, reason: 'locale=$locale');
      }
      expect(find.byType(Opacity), findsNothing);
    },
  );
}
