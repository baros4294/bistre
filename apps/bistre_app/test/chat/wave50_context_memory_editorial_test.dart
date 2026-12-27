import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_budget_bar.dart';
import 'package:bistre_app/features/chat/composer/context_mcp_page.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart';
import '../support/shell_harness.dart';

List<int> _meterFlexes(WidgetTester t) => t
    .widgetList<Expanded>(
      find.descendant(
        of: find.byType(ContextBudgetMeter),
        matching: find.byType(Expanded),
      ),
    )
    .map((e) => e.flex)
    .toList();

EngineContextBreakdown _richBreakdown() => const EngineContextBreakdown(
  categories: [
    EngineContextCategory(kind: 'system_prompt', tokens: 6000),
    EngineContextCategory(kind: 'tools', tokens: 12000),
    EngineContextCategory(kind: 'messages', tokens: 32000),
  ],
  totalSent: 50000,
  limitTokens: 100000,
  mcp: [
    EngineMcpServerUsage(
      serverId: 'git',
      label: 'Git',
      tools: [
        EngineMcpToolUsage(name: 'git_diff', tokens: 2400, deferred: false),
        EngineMcpToolUsage(name: 'git_status', tokens: 1200, deferred: false),
      ],
    ),
    EngineMcpServerUsage(
      serverId: 'fs',
      label: 'Filesystem',
      tools: [
        EngineMcpToolUsage(name: 'read_file', tokens: 1800, deferred: false),
        EngineMcpToolUsage(name: 'write_patch', tokens: 2100, deferred: false),
        EngineMcpToolUsage(name: 'query_ledger', tokens: 1500, deferred: true),
      ],
    ),
  ],
);

List<EngineSkillStateEntry> _skippedSkills() => const [
  EngineSkillStateEntry(
    slug: 'architecture-audit',
    name: 'architecture-audit',
    description: 'audit',
    source: 'workspace',
    enabledGlobal: true,
    effectiveEnabled: true,
    loaded: false,
    notSent: true,
    readOnly: true,
    disableModelInvocation: false,
  ),
  EngineSkillStateEntry(
    slug: 'release-checklist',
    name: 'release-checklist',
    description: 'release',
    source: 'workspace',
    enabledGlobal: true,
    effectiveEnabled: true,
    loaded: false,
    notSent: true,
    readOnly: true,
    disableModelInvocation: false,
  ),
  EngineSkillStateEntry(
    slug: 'rust-profiler',
    name: 'rust-profiler',
    description: 'perf',
    source: 'workspace',
    enabledGlobal: true,
    effectiveEnabled: true,
    loaded: false,
    notSent: true,
    readOnly: true,
    disableModelInvocation: false,
  ),
  EngineSkillStateEntry(
    slug: 'arabic-rtl-qa',
    name: 'arabic-rtl-qa',
    description: 'rtl',
    source: 'workspace',
    enabledGlobal: true,
    effectiveEnabled: true,
    loaded: false,
    notSent: true,
    readOnly: true,
    disableModelInvocation: false,
  ),
];

void main() {
  testWidgets(
    'ContextBudgetMeter interpolates over 16 ms VSYNC frames and snaps under reduced motion',
    (t) async {
      const theme = BistreThemeData.warmSepia;
      final segments = ValueNotifier<List<ContextBudgetSegment>>([
        (tokens: 20, color: theme.inkPrimary),
        (tokens: 80, color: theme.accentBrass),
      ]);
      addTearDown(segments.dispose);

      await pumpThemed(
        t,
        SizedBox(
          width: 300,
          child: ValueListenableBuilder<List<ContextBudgetSegment>>(
            valueListenable: segments,
            builder: (_, s, _) => ContextBudgetMeter(
              segments: s,
              trackColor: theme.borderHairline,
            ),
          ),
        ),
        withOverlay: false,
      );
      expect(_meterFlexes(t), [2000, 8000]);

      segments.value = [
        (tokens: 80, color: theme.inkPrimary),
        (tokens: 20, color: theme.accentBrass),
      ];
      await t.pump();
      await t.pump(const Duration(milliseconds: 64));
      final mid = _meterFlexes(t);
      expect(mid.first, greaterThan(2500));
      expect(mid.first, lessThan(7800));

      await t.pumpAndSettle();
      expect(_meterFlexes(t), [8000, 2000]);

      segments.value = [
        (tokens: 25, color: theme.inkPrimary),
        (tokens: 75, color: theme.accentBrass),
      ];
      await pumpThemed(
        t,
        SizedBox(
          width: 300,
          child: ValueListenableBuilder<List<ContextBudgetSegment>>(
            valueListenable: segments,
            builder: (_, s, _) => ContextBudgetMeter(
              segments: s,
              trackColor: theme.borderHairline,
            ),
          ),
        ),
        theme: BistreThemeData.resolve(isDark: false, reducedEffects: true),
        withOverlay: false,
      );
      segments.value = [
        (tokens: 75, color: theme.inkPrimary),
        (tokens: 25, color: theme.accentBrass),
      ];
      await t.pump();
      expect(_meterFlexes(t), [7500, 2500]);
    },
  );

  testWidgets(
    'ContextMcpPage and skills section support instant fuzzy filtering with empty state',
    (t) async {
      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SizedBox(
            width: 340,
            child: ContextBreakdownPanel(
              breakdown: _richBreakdown(),
              limitTokens: 100000,
              sessionSpendMicros: 0,
              uploadedFilesCount: 0,
              skillsState: _skippedSkills(),
              onClose: () {},
            ),
          ),
        ),
      );

      final skillsSearch = find.byKey(const Key('context_skills_search_input'));
      expect(skillsSearch, findsOneWidget);
      await t.enterText(skillsSearch, 'rtlqa');
      await t.pump();
      expect(find.textContaining('arabic-rtl-qa'), findsOneWidget);
      expect(find.textContaining('rust-profiler'), findsNothing);
    },
  );

  testWidgets(
    'ContextMcpPage supports instant fuzzy filtering with empty state',
    (t) async {
      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SizedBox(
            width: 340,
            child: ContextMcpPage(breakdown: _richBreakdown(), onBack: () {}),
          ),
        ),
      );
      final mcpSearch = find.byKey(const Key('context_mcp_search_input'));
      expect(mcpSearch, findsOneWidget);
      await t.enterText(mcpSearch, 'gdiff');
      await t.pump();
      expect(find.textContaining('git_diff'), findsOneWidget);
      expect(find.textContaining('read_file'), findsNothing);

      await t.enterText(mcpSearch, 'zzznomatch');
      await t.pump();
      expect(find.textContaining('git_diff'), findsNothing);
    },
  );

  testWidgets(
    'ContextBreakdownPanel survives all presets, High Contrast, 320 dp, 200% text, vi, and ar RTL',
    (t) async {
      final breakdown = _richBreakdown();
      final skills = _skippedSkills();
      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
        );
        await pumpThemed(
          t,
          SizedBox(
            width: 320,
            child: ContextBreakdownPanel(
              breakdown: breakdown,
              limitTokens: 100000,
              sessionSpendMicros: 0,
              uploadedFilesCount: 0,
              skillsState: skills,
              onClose: () {},
            ),
          ),
          theme: theme,
          withOverlay: false,
        );
        expect(t.takeException(), isNull);
      }

      for (final locale in ['vi', 'ar']) {
        await pumpThemed(
          t,
          SingleChildScrollView(
            child: SizedBox(
              width: 320,
              child: ContextBreakdownPanel(
                breakdown: breakdown,
                limitTokens: 100000,
                sessionSpendMicros: 0,
                uploadedFilesCount: 0,
                skillsState: skills,
                onClose: () {},
              ),
            ),
          ),
          size: const Size(320, 720),
          textScale: 2.0,
          locale: locale,
          theme: BistreThemeData.resolve(
            isDark: false,
            reducedEffects: true,
            highContrast: true,
          ),
        );
        expect(t.takeException(), isNull);
      }
    },
  );

  test('formatMemoryTimestamp honors 24h default, 12h preference, Nd, ISO, and RTL', () {
    final now = DateTime(2026, 6, 15, 16, 45);
    final en = loadShellCatalogs()..setLocale('en');
    final ar = loadShellCatalogs()..setLocale('ar');

    final todayMs = DateTime(2026, 6, 15, 14, 5).millisecondsSinceEpoch;
    final threeDaysAgoMs = DateTime(2026, 6, 12, 9).millisecondsSinceEpoch;
    final archiveMs = DateTime(2026, 3, 4, 8, 30).millisecondsSinceEpoch;

    expect(formatMemoryTimestamp(120, now: now, l10n: en), isNull);
    expect(formatMemoryTimestamp(todayMs, now: now, l10n: en), '14:05');
    expect(
      formatMemoryTimestamp(todayMs, now: now, l10n: en, use24Hour: false),
      contains('2:05'),
    );
    expect(formatMemoryTimestamp(threeDaysAgoMs, now: now, l10n: en), '3d');
    expect(formatMemoryTimestamp(archiveMs, now: now, l10n: en), '2026-03-04');
    expect(
      formatMemoryTimestamp(archiveMs, now: now, l10n: ar),
      contains('2026-03-04'),
    );
  });

  testWidgets(
    'SharedMemoryList renders directional rails, quiet desktop hover reveal, and instant fuzzy search',
    (t) async {
      final gw = GalleryGateway(connected: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final entries = <EngineMemoryEntry>[
        EngineMemoryEntry(
          id: 'm1',
          scope: 'global',
          scopeId: 'default',
          key: 'k1',
          content: 'Prefer Warm Sepia editorial hairlines',
          pinned: true,
          updatedAtMs: nowMs,
        ),
        EngineMemoryEntry(
          id: 'm2',
          scope: 'global',
          scopeId: 'default',
          key: 'k2',
          content: 'Use universal 24-hour timestamps in ledgers',
          updatedAtMs: nowMs - 2 * Duration.millisecondsPerDay,
        ),
      ];

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SizedBox(
            width: 640,
            child: SharedMemoryList(
              controller: ctrl,
              entries: entries,
              placeholder: 'Add memory',
              emptyMessage: 'Empty',
              withDividers: true,
            ),
          ),
        ),
        size: const Size(1024, 720),
      );

      final railLtr = find.byKey(const ValueKey<String>('memory_rail_m1'));
      expect(railLtr, findsOneWidget);
      final rowBox = t.getRect(
        find.byKey(const ValueKey<String>('memory_pinned_row_m1')),
      );
      expect(t.getRect(railLtr).left, closeTo(rowBox.left, 1.0));

      final unpinnedFinder = find.text(
        'Use universal 24-hour timestamps in ledgers',
      );
      final heightBefore = t.getSize(find.byType(MemoryLedgerRow).last).height;
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(t.getCenter(unpinnedFinder));
      await t.pumpAndSettle();
      final heightAfter = t.getSize(find.byType(MemoryLedgerRow).last).height;
      expect(heightAfter, closeTo(heightBefore, 0.5));
      expect(
        find.byKey(const ValueKey<String>('memory_rail_m2')),
        findsOneWidget,
      );

      final search = find.byKey(const Key('memory_search_input'));
      expect(search, findsOneWidget);
      await t.enterText(search, 'sepia');
      await t.pump();
      expect(
        find.text('Prefer Warm Sepia editorial hairlines'),
        findsOneWidget,
      );
      expect(unpinnedFinder, findsNothing);

      await pumpThemed(
        t,
        SingleChildScrollView(
          child: SizedBox(
            width: 320,
            child: SharedMemoryList(
              controller: ctrl,
              entries: entries,
              placeholder: 'Add memory',
              emptyMessage: 'Empty',
              withDividers: true,
            ),
          ),
        ),
        size: const Size(320, 720),
        textScale: 2.0,
        locale: 'ar',
      );
      final rtlRow = t.getRect(
        find.byKey(const ValueKey<String>('memory_pinned_row_m1')),
      );
      final rtlRail = t.getRect(
        find.byKey(const ValueKey<String>('memory_rail_m1')),
      );
      expect(rtlRail.right, closeTo(rtlRow.right, 1.0));
      expect(t.takeException(), isNull);
    },
  );
}
