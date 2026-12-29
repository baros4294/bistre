import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test(
    'resolves import prefixes across geometry, timer, and animation rules',
    () {
      final collector = analyzeLintSource('''
import 'dart:async' as a;
import 'package:flutter/widgets.dart' as w;

w.Widget sneak() {
  final e = w.EdgeInsets.only(left: 8);
  final al = w.Alignment.centerLeft;
  final ta = w.TextAlign.left;
  final t = a.Timer.periodic(Duration.zero, (_) {});
  return w.Opacity(
    opacity: 0.5,
    child: w.ClipRect(
      clipBehavior: w.Clip.antiAliasWithSaveLayer,
      child: w.SizedBox(),
    ),
  );
}
''');
      expect(collector.nonDirectionalGeometry, hasLength(3));
      expect(collector.designTimers, hasLength(1));
      expect(collector.layoutAnimations, <String>[
        'Opacity',
        'Clip.antiAliasWithSaveLayer',
      ]);
    },
  );

  test('forbids EdgeInsets.all, EdgeInsets.symmetric, EdgeInsets.only, and EdgeInsets.fromLTRB while allowing EdgeInsetsDirectional', () {
    final collector = analyzeLintSource('''
void f() {
  final a = EdgeInsets.all(8);
  final b = EdgeInsets.symmetric(horizontal: 12, vertical: 6);
  final c = EdgeInsets.only(top: 4);
  final d = EdgeInsets.fromLTRB(1, 2, 3, 4);
  final ok1 = EdgeInsetsDirectional.all(8);
  final ok2 = EdgeInsetsDirectional.symmetric(horizontal: 12);
  final ok3 = EdgeInsetsDirectional.only(top: 4, start: 8);
}
''');
    expect(collector.nonDirectionalGeometry, hasLength(4));
  });

  test('forbids nested IntrinsicWidth, shrinkWrap lists, inline Markdown closures, and undisposed Picture', () {
    final collector = analyzeLintSource('''
import 'dart:ui' as ui;

Widget bad(dynamic rec) {
  final pic = rec.endRecording();
  return IntrinsicWidth(
    child: IntrinsicWidth(
      child: ListView(
        shrinkWrap: true,
        children: [
          FencedCodeCard(
            code: 'a',
            onCopy: () => print('x'),
          ),
          MarkdownFolioView(
            markdown: 'b',
            onCopyCode: (s) => print(s),
          ),
        ],
      ),
    ),
  );
}

Widget good(dynamic rec, void Function(String) copy) {
  final pic = rec.endRecording();
  try {
    return MarkdownFolioView(markdown: 'ok', onCopyCode: copy);
  } finally {
    pic.dispose();
  }
}
''');
    expect(collector.perfSlopWidgets, hasLength(4));
    expect(collector.undisposedResources, hasLength(1));
  });

  test('forbids static FadeTransition(opacity: AlwaysStoppedAnimation(...)) and raw OverlayEntry', () {
    final collector = analyzeLintSource('''
import 'package:flutter/widgets.dart' as w;

Widget buildBad(Animation<double> anim) {
  final e1 = OverlayEntry(builder: (_) => SizedBox());
  final e2 = w.OverlayEntry(builder: (_) => w.SizedBox());
  return Column(
    children: [
      FadeTransition(
        opacity: const AlwaysStoppedAnimation<double>(0.65),
        child: SizedBox(),
      ),
      w.FadeTransition(
        opacity: w.AlwaysStoppedAnimation(0.5),
        child: w.SizedBox(),
      ),
      FadeTransition(
        opacity: anim,
        child: SizedBox(),
      ),
    ],
  );
}
''');
    expect(collector.staticFadeTransitions, hasLength(2));
    expect(collector.rawOverlayEntries, hasLength(2));
  });

  test('forbids horizontal extensible chip/wrap rows, unapproved Axis.horizontal scrollers, and dynamic/oversized segmented controls while allowing fixed 2-3 item enums and narrow allowlists', () {
    final collector = analyzeLintSource('''
Widget buildBad(List<String> items, bool useDropdown) {
  return Column(
    children: [
      Wrap(
        children: [
          for (final item in items) InkChip(label: item),
        ],
      ),
      Wrap(
        children: items.map((e) => InkChip(label: e)).toList(),
      ),
      bistreWrap([
        ...items.map((e) => InkChip(label: e)),
      ]),
      bistreWrap(
        List.generate(items.length, (i) => InkChip(label: items[i])),
      ),
      Row(
        children: [
          InkChip(label: 'A'),
          InkChip(label: 'B'),
          InkChip(label: 'C'),
          InkChip(label: 'D'),
        ],
      ),
      bistreRow([
        InkChip(label: 'A'),
        InkChip(label: 'B'),
        InkChip(label: 'C'),
        InkChip(label: 'D'),
      ]),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [EngravedButton(label: 'A')]),
      ),
      ListView.builder(
        scrollDirection: Axis.horizontal,
        itemBuilder: (_, __) => EngravedButton(label: 'A'),
      ),
      BistreSegmentedControl<String>(
        options: [
          BistreSegmentedOption(value: 'a', label: 'A'),
          BistreSegmentedOption(value: 'b', label: 'B'),
          BistreSegmentedOption(value: 'c', label: 'C'),
          BistreSegmentedOption(value: 'd', label: 'D'),
        ],
      ),
      BistreSegmentedControl<String>(
        options: settingsSegmentedOptions(l10n, const [
          ('a', k1),
          ('b', k2),
          ('c', k3),
          ('d', k4),
        ]),
      ),
      BistreSegmentedControl<String>(
        options: [
          for (final item in items)
            BistreSegmentedOption(value: item, label: item),
        ],
      ),
      BistreSegmentedControl<String>(
        options: items.map((e) => BistreSegmentedOption(value: e, label: e)).toList(),
      ),
      // Non-allowlisted fallback branch must still fail
      if (useDropdown)
        BistreDropdown<String>(searchable: true, options: [])
      else
        bistreWrap([
          for (final item in items) InkChip(label: item),
        ]),
      // Allowed: fixed 2-item chip pair (including static conditional spread)
      bistreWrap([
        if (useDropdown) ...[
          InkChip(label: 'Bearer'),
          InkChip(label: 'OAuth'),
        ],
      ]),
      // Allowed: fixed 3-item segmented control
      BistreSegmentedControl<String>(
        options: [
          BistreSegmentedOption(value: 'a', label: 'A'),
          BistreSegmentedOption(value: 'b', label: 'B'),
          BistreSegmentedOption(value: 'c', label: 'C'),
        ],
      ),
      // Allowed: vertical ListView.builder
      ListView.builder(
        itemBuilder: (_, __) => InkChip(label: 'A'),
      ),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/some_view.dart');
    expect(collector.horizontalExtensibleChips, hasLength(13));

    final allowedScroller = analyzeLintSource(
      '''
Widget buildScroller() => SingleChildScrollView(
  scrollDirection: Axis.horizontal,
  child: Row(children: []),
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/shell/chrome/global_search_modal.dart',
    );
    expect(allowedScroller.horizontalExtensibleChips, isEmpty);

    final allowedFallback = analyzeLintSource(
      '''
Widget buildFallback(List<String> items, bool useDropdown) => Column(
  children: [
    if (useDropdown)
      BistreDropdown<String>(searchable: true, options: [])
    else
      bistreWrap([
        for (final item in items) InkChip(label: item),
      ]),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
    );
    expect(allowedFallback.horizontalExtensibleChips, isEmpty);

    final unsearchableFallback = analyzeLintSource(
      '''
Widget buildFallback(List<String> items, bool useDropdown) => Column(
  children: [
    if (useDropdown)
      BistreDropdown<String>(options: [])
    else
      bistreWrap([
        for (final item in items) InkChip(label: item),
      ]),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
    );
    expect(unsearchableFallback.horizontalExtensibleChips, hasLength(1));

    final allowedSchemaSegmented = analyzeLintSource(
      '''
Widget buildSchema(List<dynamic> choices) => BistreSegmentedControl<String>(
  options: [
    for (final c in choices) BistreSegmentedOption(value: c, label: c),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/settings/shared/schema_settings_sheet.dart',
    );
    expect(allowedSchemaSegmented.horizontalExtensibleChips, isEmpty);
  });

  test('bistre_forbid_settings_multi_column flags two-column bands, master-detail panes, grids, and side-by-side section rows', () {
    final bad = analyzeLintSource('''
Widget buildBad() {
  return Column(children: [
    SettingsTwoColumnBand(start: a(), end: b()),
    SettingsTwoColumnGrid(children: [a(), b()]),
    SettingsMasterDetailPane(master: a(), detail: b()),
    GridView.count(crossAxisCount: 2, children: [a(), b()]),
    Row(children: [
      Expanded(child: BistreSettingsSection(children: [a()])),
      Expanded(child: BistreSettingsSection(children: [b()])),
    ]),
    bistreRow([
      SchemaSettingsSheet(sectionIds: const ['a']),
      SchemaSettingsSheet(sectionIds: const ['b']),
    ]),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad.dart');
    expect(bad.settingsMultiColumn, hasLength(6));

    final good = analyzeLintSource('''
Widget buildGood() {
  return bistreColumn([
    SettingsSubpageHeader(onBack: () {}, title: 'Provider settings'),
    BistreSettingsSection(children: [
      SettingsDrilldownRow(label: 'OpenAI', onTap: () {}),
      SettingsDrilldownRow(label: 'Anthropic', onTap: () {}),
      Row(children: [Text('Label'), Button()]),
    ]),
    SchemaSettingsSheet(sectionIds: const ['a', 'b']),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/good.dart');
    expect(good.settingsMultiColumn, isEmpty);
  });

  test('forbids un-animated dialogs, instant PageRouteBuilder, and unconditional Duration.zero switch transitions', () {
    final bad = analyzeLintSource('''
Widget buildRoutes(BuildContext context, Widget child) {
  showDialog(context: context, builder: (_) => child);
  showGeneralDialog(context: context, pageBuilder: (_, __, ___) => child);
  final raw = RawDialogRoute(pageBuilder: (_, __, ___) => child);
  final instantRoute = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.instant,
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  final bareRoute = PageRouteBuilder(pageBuilder: (_, __, ___) => child);
  return AnimatedSwitcher(
    duration: Duration.zero,
    child: child,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_motion.dart');
    expect(bad.instantTransitions, hasLength(6));

    final good = analyzeLintSource('''
Widget buildSmooth(BuildContext context, Widget child, bool reduceMotion) {
  final route = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.resolve(context, BistreMotion.open),
    reverseTransitionDuration: BistreMotion.resolve(context, BistreMotion.close),
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  return FolioSwitchTransition(
    duration: reduceMotion ? Duration.zero : BistreMotion.open,
    child: child,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_motion.dart');
    expect(good.instantTransitions, isEmpty);

    final enforcedRootShell = analyzeLintSource('''
Route<void> buildLegacy(Widget child) {
  return PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.instant,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/app/bistre_root_app_shell.dart');
    expect(enforcedRootShell.instantTransitions, hasLength(1));
  });

  test('forbids BouncingScrollPhysics, direct ClampingScrollPhysics, and ad-hoc ScrollBehavior subclasses', () {
    final bad = analyzeLintSource('''
class CustomScroll extends ScrollBehavior {}

Widget buildLists() {
  return Column(children: [
    ListView(physics: const BouncingScrollPhysics()),
    ListView(physics: const ClampingScrollPhysics()),
    ScrollConfiguration(behavior: const ScrollBehavior(), child: SizedBox()),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_scroll.dart');
    expect(bad.nonSmoothScroll, hasLength(4));

    final canonical = analyzeLintSource(
      '''
class BistreScrollBehavior extends ScrollBehavior {
  ScrollPhysics buildPhysics() => const ClampingScrollPhysics();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/controls/bistre_scrollbar.dart',
    );
    expect(canonical.nonSmoothScroll, isEmpty);

    final enforcedCompare = analyzeLintSource(
      '''
Widget buildLegacyCompare() {
  return ListView(physics: const ClampingScrollPhysics());
}
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/feed/branch_compare_views.dart',
    );
    expect(enforcedCompare.nonSmoothScroll, hasLength(1));
  });
}
