import 'dart:typed_data';

import 'package:bistre_app/design/bistre_controls.dart';
import 'package:bistre_app/design/label_control_layout.dart';
import 'package:bistre_app/features/settings/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/auto_compact_row.dart';
import 'package:bistre_app/features/settings/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/calm_chime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  test(
    'CalmChime generates a cached, click-free, calm 16-bit mono PCM WAV',
    () {
      final wav = CalmChime.wavBytes();
      expect(identical(wav, CalmChime.wavBytes()), isTrue);
      const expectedSamples =
          (CalmChime.sampleRateHz * CalmChime.durationMs) ~/ 1000;
      expect(wav.length, 44 + expectedSamples * 2);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');

      final hdr = ByteData.sublistView(wav, 0, 44);
      expect(hdr.getUint16(20, Endian.little), 1); // PCM
      expect(hdr.getUint16(22, Endian.little), 1); // mono
      expect(hdr.getUint32(24, Endian.little), CalmChime.sampleRateHz);
      expect(hdr.getUint16(34, Endian.little), 16);

      final samples = ByteData.sublistView(wav, 44);
      expect(samples.getInt16(0, Endian.little), 0);
      expect(
        samples.getInt16((expectedSamples - 1) * 2, Endian.little).abs(),
        lessThanOrEqualTo(4),
      );
      var peak = 0;
      for (var i = 0; i < expectedSamples; i++) {
        final amp = samples.getInt16(i * 2, Endian.little).abs();
        if (amp > peak) peak = amp;
      }
      // Audible yet calm: strictly between 5% and 35% of full scale.
      expect(peak, greaterThan((32767 * 0.05).round()));
      expect(peak, lessThan((32767 * 0.35).round()));
    },
  );

  testWidgets(
    'HistoryLimitRow uses a compact vertical dropdown beside the label on phone',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      shell.controller.openSettings();
      await tester.pumpAndSettle();
      // On phone, opening Providers lands on the Settings root list first.
      await tester.tap(find.text(shell.t(L10nKey.settingsTabProviders)).first);
      await tester.pumpAndSettle();

      final historyRow = find.byType(HistoryLimitRow);
      await tester.ensureVisible(historyRow);
      await tester.pumpAndSettle();

      final dropdown = find.byKey(
        const ValueKey<String>('history_limit_dropdown'),
      );
      expect(dropdown, findsOneWidget);
      expect(
        find.descendant(
          of: historyRow,
          matching: find.byType(BistreSegmentedControl<int>),
        ),
        findsNothing,
      );

      final layout = tester.renderObject<RenderLabelControlLayout>(
        find.descendant(
          of: historyRow,
          matching: find.byType(LabelControlLayout),
        ),
      );
      expect(layout.isStacked, isFalse);

      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('20').last);
      await tester.pumpAndSettle();
      expect(shell.controller.historyMessageLimit, 20);
      expect(await shell.gateway.getKvMeta(kHistoryLimitKvKey), '20');
    },
  );

  testWidgets(
    'BistreDropdown supports keyboard navigation, RTL, and 200% text',
    (tester) async {
      for (final (locale, scale) in const <(String, double)>[
        ('en', 1.0),
        ('ar', 1.0),
        ('en', 2.0),
      ]) {
        final shell = await ShellHarness.pump(
          tester,
          layout: ShellLayout.phone,
          locale: locale,
          textScale: scale,
        );
        shell.controller.openSettings();
        await tester.pumpAndSettle();
        await tester.tap(
          find.text(shell.t(L10nKey.settingsTabProviders)).first,
        );
        await tester.pumpAndSettle();
        final dropdown = find.byKey(
          const ValueKey<String>('history_limit_dropdown'),
        );
        await tester.ensureVisible(dropdown);
        await tester.pumpAndSettle();
        await tester.tap(dropdown);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(shell.controller.historyMessageLimit, 10);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ShortcutsSettingsView keeps keycaps aligned on one trailing column on phone with zero zig-zag',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      shell.controller.openSettings(SettingsTab.appearance);
      await tester.pumpAndSettle();

      final shortcuts = find.byType(ShortcutsSettingsView);
      await tester.ensureVisible(shortcuts);
      await tester.pumpAndSettle();

      final ids = <String>['palette', 'theme', 'layout', 'escape'];
      final rightEdges = <double>[];
      for (final id in ids) {
        final row = find.byKey(ValueKey<String>('shortcut_row_$id'));
        await tester.ensureVisible(row);
        await tester.pumpAndSettle();
        final rowBox = tester.getRect(row);
        // Keycap strip sits on the trailing half of the row, never wrapped to the left edge.
        final keycapTexts = find.descendant(
          of: row,
          matching: find.byType(DecoratedBox),
        );
        expect(keycapTexts, findsWidgets);
        var maxRight = 0.0;
        for (final elem in keycapTexts.evaluate()) {
          final box = elem.renderObject;
          if (box is RenderBox && box.hasSize) {
            final r = box.localToGlobal(Offset(box.size.width, 0)).dx;
            if (r < rowBox.right && r > maxRight) maxRight = r;
          }
        }
        expect(
          maxRight,
          greaterThan(rowBox.left + rowBox.width * 0.55),
          reason: 'shortcut $id keycaps must stay on the trailing edge',
        );
        rightEdges.add(maxRight);
      }
      for (final edge in rightEdges) {
        expect((edge - rightEdges.first).abs(), lessThan(2.0));
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'AgentToolsSettingsView keeps Ask/Allow/Off inline on desktop and switches to compact inline dropdown on phone',
    (tester) async {
      // Desktop: segmented control sits beside the tool label.
      final desktop = await ShellHarness.pump(tester);
      desktop.controller.openSettings(SettingsTab.agent);
      await tester.pumpAndSettle();

      final desktopRow = find.byKey(
        const ValueKey<String>('tool_perm_row_read_file'),
      );
      await tester.ensureVisible(desktopRow);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: desktopRow,
          matching: find.byType(BistreSegmentedControl<String>),
        ),
        findsOneWidget,
      );
      final desktopLayout = tester.renderObject<RenderLabelControlLayout>(
        find.descendant(
          of: desktopRow,
          matching: find.byType(LabelControlLayout),
        ),
      );
      expect(desktopLayout.isStacked, isFalse);

      // Phone: segmented control cannot fit beside every label, so the whole section switches
      // uniformly to compact vertical dropdowns sitting beside each label (not stacked below).
      final phone = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      phone.controller.openSettings(SettingsTab.agent);
      await tester.pumpAndSettle();

      final phoneRow = find.byKey(
        const ValueKey<String>('tool_perm_row_web_search'),
      );
      await tester.ensureVisible(phoneRow);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AgentToolsSettingsView),
          matching: find.byKey(
            const ValueKey<String>('tool_perm_dropdown_read_file'),
          ),
        ),
        findsOneWidget,
      );
      final phoneDropdown = find.byKey(
        const ValueKey<String>('tool_perm_dropdown_web_search'),
      );
      expect(phoneDropdown, findsOneWidget);
      final phoneLayout = tester.renderObject<RenderLabelControlLayout>(
        find.descendant(
          of: phoneRow,
          matching: find.byType(LabelControlLayout),
        ),
      );
      expect(phoneLayout.isStacked, isFalse);

      await tester.tap(phoneDropdown);
      await tester.pumpAndSettle();
      final menuOff = find.descendant(
        of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
        matching: find.text(phone.t(L10nKey.settingsAgentPermOff)),
      );
      expect(menuOff, findsOneWidget);
      await tester.tap(menuOff);
      await tester.pumpAndSettle();
      expect(phone.controller.toolPermissions['web_search'], 'off');
    },
  );

  testWidgets(
    'Phone use switch stays on the trailing edge and Unattended policy uses compact dropdown on phone',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      shell.controller.openSettings(SettingsTab.agent);
      await tester.pumpAndSettle();

      final unattended = find.byKey(
        const ValueKey<String>('agent_unattended_policy_dropdown'),
      );
      await tester.ensureVisible(unattended);
      await tester.pumpAndSettle();
      expect(unattended, findsOneWidget);

      final phoneUseRow = find.byKey(
        const ValueKey<String>('agent_phone_use_row'),
      );
      await tester.ensureVisible(phoneUseRow);
      await tester.pumpAndSettle();
      final rowLayout = tester.renderObject<RenderLabelControlLayout>(
        find.descendant(
          of: phoneUseRow,
          matching: find.byType(LabelControlLayout),
        ),
      );
      expect(
        rowLayout.isStacked,
        isFalse,
        reason: 'Phone/Computer use switch must stay on the trailing edge',
      );
      final switchRect = tester.getRect(
        find.descendant(of: phoneUseRow, matching: find.byType(BistreSwitch)),
      );
      final rowRect = tester.getRect(phoneUseRow);
      expect(switchRect.right, greaterThan(rowRect.left + rowRect.width * 0.7));
    },
  );

  testWidgets(
    'Code syntax theme uses a compact dropdown beside the label above the preview',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      shell.controller.openSettings(SettingsTab.appearance);
      await tester.pumpAndSettle();

      final moreToggle = find.text(
        shell.t(L10nKey.settingsAppearanceMoreOptions),
      );
      await tester.ensureVisible(moreToggle);
      await tester.pumpAndSettle();
      await tester.tap(moreToggle);
      await tester.pumpAndSettle();

      final syntaxDropdown = find.byKey(
        const ValueKey<String>('prefs_syntax_theme_dropdown'),
      );
      await tester.ensureVisible(syntaxDropdown);
      await tester.pumpAndSettle();
      expect(syntaxDropdown, findsOneWidget);

      await tester.tap(syntaxDropdown);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
          matching: find.text('github light'),
        ),
      );
      await tester.pumpAndSettle();
      expect(shell.controller.uiPrefs.codeSyntaxThemeLight, 'github_light');
    },
  );

  testWidgets(
    'Add provider shows no search boxes over 4-item lists and uses API format dropdown',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      shell.controller.openSettings();
      await tester.pumpAndSettle();

      await tester.tap(find.text(shell.t(L10nKey.providerAddButton)).first);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('provider_add_format_dropdown')),
        findsOneWidget,
      );
      expect(
        find.text(shell.t(L10nKey.settingsProviderApiFormat)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('provider_template_search')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('provider_protocol_search')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'Composer Tools popover uses compact Tool access dropdown and Escape closes only the dropdown',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      await tester.tap(find.text(shell.t(L10nKey.chatToolsButton)).first);
      await tester.pumpAndSettle();

      final toolAccess = find.byKey(
        const ValueKey<String>('composer_tool_access_dropdown'),
      );
      expect(toolAccess, findsOneWidget);
      await tester.tap(toolAccess);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
        findsOneWidget,
      );

      // Escape closes the nested dropdown while keeping the Tools popover open.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
        findsNothing,
      );
      expect(toolAccess, findsOneWidget);
    },
  );
}
