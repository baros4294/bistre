import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/shell/settings_search.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/power_guard_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Set<String> _parseRustSettingUiKeys() {
  final keyRe = RegExp(r'#\[setting\(ui_key\s*=\s*"([^"]+)"\)\]');
  final keys = <String>{};
  for (final rel in const <String>[
    '../../crates/bistre-protocol/src/settings.rs',
    '../../crates/bistre-protocol/src/settings_ui/schema.rs',
  ]) {
    final text = File(rel).readAsStringSync();
    for (final m in keyRe.allMatches(text)) {
      keys.add(m.group(1)!);
    }
  }
  return keys;
}

Finder _tappableTargetFor(Finder root) {
  for (final candidate in <Finder>[
    find.descendant(of: root, matching: find.byType(BistreSwitch)),
    find.descendant(of: root, matching: find.byType(BistreDropdown)),
    find.descendant(of: root, matching: find.byType(BistreColorPickerButton)),
    find.descendant(of: root, matching: find.byType(EngravedButton)),
    find.descendant(of: root, matching: find.byType(EditableText)),
    find.descendant(of: root, matching: find.byType(PressableArea)),
    find.descendant(of: root, matching: find.byType(GestureDetector)),
  ]) {
    final hit = candidate.hitTestable();
    if (hit.evaluate().isNotEmpty) return hit.first;
  }
  return root.hitTestable().first;
}

Future<void> _verifyVisibleKeys(
  WidgetTester tester,
  FolioController ctrl,
  SettingsTab tab,
  String? sectionKey,
  Set<String> remaining,
) async {
  await openSettingsTab(tester, ctrl, tab, sectionKey: sectionKey);
  final mounted = [
    for (final key in remaining)
      if (find.byKey(ValueKey<String>(key)).evaluate().isNotEmpty) key,
  ];
  for (final key in mounted) {
    final finder = find.byKey(ValueKey<String>(key));
    if (finder.evaluate().isEmpty) {
      await openSettingsTab(tester, ctrl, tab, sectionKey: sectionKey);
    }
    await tester.ensureVisible(finder.first);
    await tester.pumpAndSettle(const Duration(milliseconds: 120));
    final target = _tappableTargetFor(finder.first);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle(const Duration(milliseconds: 80));
    await tester.tap(target);
    await tester.pumpAndSettle(const Duration(milliseconds: 120));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle(const Duration(milliseconds: 120));
    expect(tester.takeException(), isNull, reason: 'Tapping $key threw');
    remaining.remove(key);
  }
}

void main() {
  testWidgets(
    'Every Rust #[setting(ui_key = ...)] is mounted and tappable in Settings UI',
    (tester) async {
      final declaredKeys = _parseRustSettingUiKeys();
      expect(declaredKeys, isNotEmpty);
      final remaining = Set<String>.from(declaredKeys);

      addTearDown(() {
        SettingsPlatformEnv.testOverride = null;
        BistrePowerGuardHost.isAndroidOverride = null;
      });

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EnginePowerGuardStatus>(
          'powerGuardStatus',
          (_) => const EnginePowerGuardStatus(daemonConnected: true),
        );

      await withShell(tester, (s) async {
        final ctrl = s.controller;
        SettingsPlatformEnv.testOverride = const SettingsPlatformEnv(
          isLinux: true,
        );
        BistrePowerGuardHost.isAndroidOverride = false;

        for (final (tab, sec) in const <(SettingsTab, String?)>[
          (SettingsTab.general, null),
          (SettingsTab.appearance, null),
          (SettingsTab.appearance, 'custom_surfaces'),
          (SettingsTab.defaultModels, null),
          (SettingsTab.trust, null),
          (SettingsTab.agent, 'workspace'),
          (SettingsTab.agent, 'mcp'),
          (SettingsTab.data, 'updates'),
        ]) {
          await _verifyVisibleKeys(tester, ctrl, tab, sec, remaining);
        }

        SettingsPlatformEnv.testOverride = const SettingsPlatformEnv(
          isWindows: true,
        );
        await openSettingsTab(tester, ctrl, SettingsTab.general);
        await _verifyVisibleKeys(
          tester,
          ctrl,
          SettingsTab.agent,
          'mcp',
          remaining,
        );

        SettingsPlatformEnv.testOverride = const SettingsPlatformEnv(
          isAndroid: true,
        );
        BistrePowerGuardHost.isAndroidOverride = true;
        await openSettingsTab(tester, ctrl, SettingsTab.general);
        await _verifyVisibleKeys(
          tester,
          ctrl,
          SettingsTab.agent,
          'mcp',
          remaining,
        );
      }, gw: gw);

      expect(
        remaining,
        isEmpty,
        reason:
            'Rust setting ui_keys not mounted/tappable in Settings UI: $remaining',
      );
    },
  );
}
