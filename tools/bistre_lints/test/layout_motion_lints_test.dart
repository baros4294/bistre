import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('resolves import prefixes across geometry, timer, animation rules', () {
    final res = analyzeLintSource('''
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
''', filePath: '/repo/apps/bistre_app/lib/design/test_motion.dart');
    expect(res.byRule('bistre_forbid_non_directional_geometry'), hasLength(3));
    expect(res.byRule('bistre_forbid_layout_animations'), hasLength(3));
  });

  test('bans physical EdgeInsets and BorderRadius.horizontal', () {
    final res = analyzeLintSource('''
void f() {
  final a = EdgeInsets.all(8);
  final b = EdgeInsets.symmetric(horizontal: 12, vertical: 6);
  final c = EdgeInsets.only(top: 4);
  final d = EdgeInsets.fromLTRB(1, 2, 3, 4);
  final e = BorderRadius.horizontal(left: Radius.circular(8));
  final f = BorderRadius.only(topLeft: Radius.circular(4));
  final ok1 = EdgeInsetsDirectional.all(8);
  final ok2 = EdgeInsetsDirectional.symmetric(horizontal: 12);
  final ok3 = EdgeInsetsDirectional.only(top: 4, start: 8);
  final ok4 = BorderRadiusDirectional.horizontal(start: Radius.circular(8));
}
''');
    expect(res.byRule('bistre_forbid_non_directional_geometry'), hasLength(6));
  });

  test(
    'bans list Intrinsics, shrinkWrap lists, and Markdown inline closures',
    () {
      final res = analyzeLintSource('''
Widget bad(dynamic rec) {
  final pic = rec.endRecording();
  return IntrinsicWidth(
    child: IntrinsicWidth(
      child: ListView(
        shrinkWrap: true,
        children: [
          IntrinsicHeight(child: Row()),
          CodeBlockSurface(code: 'a', onCopy: () => print('x')),
          MarkdownTableCard(block: null, onCopyCode: (s) => print(s)),
          MarkdownFolioView(markdown: 'b', onCopyCode: (s) => print(s)),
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
      expect(res.byRule('bistre_forbid_perf_slop_widgets'), hasLength(6));
      expect(res.byRule('bistre_forbid_undisposed_resources'), hasLength(1));

      final customMarkdownCallback = analyzeLintSource(
        '''
Widget customMd() => CustomMdCard(onCopyCode: (s) => print(s));
''',
        filePath:
            '/repo/apps/bistre_app/lib/features/chat/markdown/custom_md.dart',
      );
      expect(
        customMarkdownCallback.byRule('bistre_forbid_perf_slop_widgets'),
        hasLength(1),
      );
    },
  );

  test('bans unbounded or large dynamic shrinkWrap while allowing bounded small popovers', () {
    final res = analyzeLintSource('''
Widget lists(List<String> items, bool compact, int limit, dynamic metrics) {
  return Column(
    children: [
      ListView(shrinkWrap: true),
      ListView.builder(shrinkWrap: compact, itemBuilder: (_, __) => SizedBox()),
      ListView.separated(
        shrinkWrap: !compact,
        itemBuilder: (_, __) => SizedBox(),
        separatorBuilder: (_, __) => SizedBox(),
        itemCount: items.length,
      ),
      GridView.builder(
        shrinkWrap: compact || items.length <= 5,
        gridDelegate: null,
        itemBuilder: (_, __) => SizedBox(),
      ),
      CustomScrollView(shrinkWrap: items.length <= 11),
      ListView.builder(shrinkWrap: items.length < 12, itemBuilder: (_, __) => SizedBox()),
      ListView.builder(shrinkWrap: items.length <= limit, itemBuilder: (_, __) => SizedBox()),
      ListView.builder(shrinkWrap: items.length <= metrics.visibleRows, itemBuilder: (_, __) => SizedBox()),
      // Allowed forms:
      ListView(shrinkWrap: false),
      ListView.builder(shrinkWrap: items.length <= 6, itemBuilder: (_, __) => SizedBox()),
      ListView.builder(shrinkWrap: items.length < 11, itemBuilder: (_, __) => SizedBox()),
      CustomScrollView(shrinkWrap: !compact && items.length <= 10),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/sample_list.dart');
    expect(res.byRule('bistre_forbid_perf_slop_widgets'), hasLength(8));

    final auditedTriggerMenu = analyzeLintSource(
      '''
Widget triggerMenu(List<String> entries, dynamic metrics, bool compact) {
  return Column(
    children: [
      ListView.builder(
        shrinkWrap: entries.length <= metrics.visibleRows,
        itemBuilder: (_, __) => SizedBox(),
      ),
      ListView.builder(
        shrinkWrap: compact,
        itemBuilder: (_, __) => SizedBox(),
      ),
    ],
  );
}
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/composer/composer_trigger_menu.dart',
    );
    expect(
      auditedTriggerMenu.byRule('bistre_forbid_perf_slop_widgets'),
      hasLength(1),
    );
  });

  test('forbids static FadeTransition and raw OverlayEntry outside design', () {
    const snippet = '''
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
''';
    expect(
      analyzeLintSource(snippet).byRule('bistre_forbid_layout_animations'),
      hasLength(4),
    );
    expect(
      analyzeLintSource(
        snippet,
        filePath: '/repo/apps/bistre_app/lib/design/overlays/custom.dart',
      ).byRule('bistre_forbid_layout_animations'),
      hasLength(2),
    );
  });

  test('bans horizontal extensible chip rows, dynamic segments', () {
    final res = analyzeLintSource('''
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
      if (useDropdown)
        BistreDropdown<String>(searchable: true, options: [])
      else
        bistreWrap([
          for (final item in items) InkChip(label: item),
        ]),
      bistreWrap([
        if (useDropdown) ...[
          InkChip(label: 'Bearer'),
          InkChip(label: 'OAuth'),
        ],
      ]),
      BistreSegmentedControl<String>(
        options: [
          BistreSegmentedOption(value: 'a', label: 'A'),
          BistreSegmentedOption(value: 'b', label: 'B'),
          BistreSegmentedOption(value: 'c', label: 'C'),
        ],
      ),
      ListView.builder(
        itemBuilder: (_, __) => InkChip(label: 'A'),
      ),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/some_view.dart');
    expect(
      res.byRule('bistre_forbid_horizontal_extensible_chips'),
      hasLength(13),
    );

    final allowedScroller = analyzeLintSource(
      '''
Widget buildScroller() => SingleChildScrollView(
  scrollDirection: Axis.horizontal,
  child: Row(children: []),
);
''',
      filePath: '/repo/apps/bistre_app/lib/design/controls/focusable_horizontal_scroller.dart',
    );
    expect(
      allowedScroller.byRule('bistre_forbid_horizontal_extensible_chips'),
      isEmpty,
    );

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
    expect(
      allowedSchemaSegmented.byRule(
        'bistre_forbid_horizontal_extensible_chips',
      ),
      isEmpty,
    );
  });

  test('bistre_forbid_settings_multi_column flags GridView and side-by-side sections', () {
    final bad = analyzeLintSource('''
Widget buildBad() {
  return Column(children: [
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
    expect(bad.byRule('bistre_forbid_settings_multi_column'), hasLength(3));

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
    expect(good.byRule('bistre_forbid_settings_multi_column'), isEmpty);
  });

  test(
    'bans un-animated dialogs and unconditional zero-duration transitions',
    () {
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
  final zeroMsRoute = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: const Duration(milliseconds: 0),
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  final bareRoute = PageRouteBuilder(pageBuilder: (_, __, ___) => child);
  return Column(
    children: [
      AnimatedSwitcher(duration: Duration.zero, child: child),
      FolioSwitchTransition(duration: const Duration(), child: child),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_motion.dart');
      expect(bad.byRule('bistre_forbid_instant_transitions'), hasLength(8));

      final good = analyzeLintSource('''
Widget buildSmooth(BuildContext context, Widget child, bool reduceMotion) {
  final route = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.resolve(context, BistreMotion.open),
    reverseTransitionDuration: BistreMotion.resolve(context, BistreMotion.close),
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  return FolioSwitchTransition(
    duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 140),
    child: child,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_motion.dart');
      expect(good.byRule('bistre_forbid_instant_transitions'), isEmpty);
    },
  );

  test('bans bouncing or ad-hoc non-smooth scroll physics overrides', () {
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
    expect(resCount(bad, 'bistre_forbid_non_smooth_scroll'), 4);

    final canonical = analyzeLintSource(
      '''
class BistreScrollBehavior extends ScrollBehavior {
  ScrollPhysics buildPhysics() => const ClampingScrollPhysics();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/controls/bistre_scrollbar.dart',
    );
    expect(canonical.byRule('bistre_forbid_non_smooth_scroll'), isEmpty);
  });

  test('bans direct or cascaded canvas.saveLayer calls in lib/', () {
    final bad = analyzeLintSource(
      '''
void paintBad(Canvas canvas, Rect rect, Paint paint) {
  canvas.saveLayer(rect, paint);
  canvas
    ..saveLayer(rect, paint)
    ..restore();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/primitives/sample_painter.dart',
    );
    expect(resCount(bad, 'bistre_forbid_layout_animations'), 2);

    final good = analyzeLintSource(
      '''
void paintGood(Canvas canvas, Path path, Paint paint) {
  canvas
    ..save()
    ..drawPath(path, paint)
    ..restore();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/primitives/sample_painter.dart',
    );
    expect(good.byRule('bistre_forbid_layout_animations'), isEmpty);
  });
}

int resCount(LintResult res, String rule) => res.byRule(rule).length;
