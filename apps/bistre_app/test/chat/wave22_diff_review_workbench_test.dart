import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/overlays/diff_review_workbench.dart';
import 'package:bistre_app/features/chat/timeline/tool_diff_blocks.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kMultiHunkDiff =
    '--- a/crates/bistre-storage/src/wal.rs\n'
    '+++ b/crates/bistre-storage/src/wal.rs\n'
    '@@ -38,16 +38,18 @@ pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
    ' pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
    '     conn.pragma_update(None, "journal_mode", "WAL")?;\n'
    '-    conn.pragma_update(None, "synchronous", "NORMAL")?;\n'
    '+    conn.pragma_update(None, "synchronous", "FULL")?;\n'
    '+    conn.pragma_update(None, "wal_autocheckpoint", 1000)?;\n'
    '     conn.pragma_update(None, "busy_timeout", 5000)?;\n'
    '     conn.pragma_update(None, "foreign_keys", "ON")?;\n'
    '     conn.pragma_update(None, "temp_store", "MEMORY")?;\n'
    '     conn.pragma_update(None, "cache_size", -16384)?;\n'
    '     conn.pragma_update(None, "mmap_size", 134217728)?;\n'
    '     conn.pragma_update(None, "journal_size_limit", 67108864)?;\n'
    '     conn.pragma_update(None, "secure_delete", "OFF")?;\n'
    '     conn.pragma_update(None, "locking_mode", "NORMAL")?;\n'
    '     conn.pragma_update(None, "read_uncommitted", "OFF")?;\n'
    '-    tracing::debug!("wal configured");\n'
    '+    tracing::info!(mode = "WAL", "wal configured");\n'
    '     Ok(())\n'
    ' }\n'
    '@@ -92,5 +94,7 @@ pub fn checkpoint_passive(conn: &Connection) -> Result<WalStats> {\n'
    '     let mut stmt = conn.prepare("PRAGMA wal_checkpoint(PASSIVE)")?;\n'
    '-    let stats = stmt.query_row([], WalStats::from_row)?;\n'
    '+    let started = Instant::now();\n'
    '+    let stats = stmt.query_row([], WalStats::from_row)?;\n'
    '+    metrics::record_wal_checkpoint(started.elapsed());\n'
    '     Ok(stats)\n'
    ' }\n';

const String _kSecondFileDiff =
    '--- a/crates/bistre-core/src/engine_runs.rs\n'
    '+++ b/crates/bistre-core/src/engine_runs.rs\n'
    '@@ -10,4 +10,5 @@ pub async fn checkpoint_after_turn() {\n'
    ' pub async fn checkpoint_after_turn() {\n'
    '-    actor.truncate_blocking().await?;\n'
    '+    actor.checkpoint_passive().await?;\n'
    '     Ok(())\n'
    ' }\n';

class _WorkbenchHost extends StatefulWidget {
  const _WorkbenchHost({
    super.key,
    required this.files,
    this.reduceMotionOverride = false,
  });

  final List<DiffReviewFileItem> files;
  final bool reduceMotionOverride;

  @override
  State<_WorkbenchHost> createState() => _WorkbenchHostState();
}

class _WorkbenchHostState extends State<_WorkbenchHost> {
  late String _selected = widget.files.first.path;

  @override
  Widget build(BuildContext context) => DiffReviewWorkbench(
    icon: BistreUiIcon.rewind,
    title: 'Review changes',
    closeLabel: 'Close',
    onClose: () {},
    files: widget.files,
    selectedFilePath: _selected,
    onSelectFile: (p) => setState(() => _selected = p),
    reduceMotionOverride: widget.reduceMotionOverride,
    footer: bistreRow(
      [
        InkText.caption(
          '${widget.files.length} files',
          tabularFigures: true,
        ).exp,
        EngravedButton(
          label: 'Apply',
          compact: true,
          primary: true,
          onPressed: () {},
        ),
      ],
      spacing: 8,
      max: true,
    ),
  );
}

List<DiffReviewFileItem> _sampleFiles() => const <DiffReviewFileItem>[
  DiffReviewFileItem(
    path: 'crates/bistre-storage/src/wal.rs',
    diffText: _kMultiHunkDiff,
    callId: 'w22-wal',
    badgeLabel: 'Restore',
  ),
  DiffReviewFileItem(
    path: 'crates/bistre-core/src/engine_runs.rs',
    diffText: _kSecondFileDiff,
    callId: 'w22-engine',
    badgeLabel: 'Restore',
  ),
  DiffReviewFileItem(
    path: 'crates/bistre-ffi/src/display_frame.rs',
    diffText: _kSecondFileDiff,
    callId: 'w22-ffi',
    hasConflict: true,
  ),
];

void main() {
  testWidgets(
    'Wave 22 DiffReviewWorkbench uses borderless stats, single FolioSurface, and full-width desktop layout',
    (tester) async {
      await pumpThemed(
        tester,
        _WorkbenchHost(files: _sampleFiles()),
        size: const Size(1440, 900),
        settle: true,
      );

      expect(find.byType(FolioSurface), findsOneWidget);
      final surfaceSize = tester.getSize(find.byType(FolioSurface));
      expect(surfaceSize.width, greaterThan(1100));

      final statsWidget = buildDiffLineCountsBadge(
        BistreThemeData.warmSepia,
        loadShellCatalogs(),
        (added: 5, removed: 2),
      );
      expect(statsWidget, isA<Row>());
      expect(find.text('+6'), findsWidgets);
      expect(find.text('-3'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 22 vertical file rail supports 60 files, fuzzy search, and GPU rubric glide with reduced-motion snap',
    (tester) async {
      final manyFiles = <DiffReviewFileItem>[
        for (var i = 0; i < 60; i++)
          DiffReviewFileItem(
            path: 'crates/pkg_$i/src/mod_$i.rs',
            diffText: i == 0 ? _kMultiHunkDiff : _kSecondFileDiff,
            callId: 'w22-many-$i',
          ),
      ];
      await pumpThemed(
        tester,
        _WorkbenchHost(files: manyFiles),
        size: const Size(1280, 800),
        settle: true,
      );

      final rubricFinder = find.byKey(
        const ValueKey<String>('workbench_rail_rubric'),
      );
      expect(rubricFinder, findsOneWidget);
      final startY = tester.getTopLeft(rubricFinder).dy;

      await tester.tap(find.text('mod_2.rs'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      final midY = tester.getTopLeft(rubricFinder).dy;
      await tester.pumpAndSettle();
      final endY = tester.getTopLeft(rubricFinder).dy;
      expect(endY, greaterThan(startY + 20));
      expect(midY, greaterThan(startY));
      expect(midY, lessThan(endY));

      await tester.enterText(
        find.byKey(const ValueKey<String>('workbench_file_search')),
        'mod_42',
      );
      await tester.pump();
      expect(find.text('mod_42.rs'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      // Reduced motion snaps immediately without mid-flight travel.
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpThemed(
        tester,
        _WorkbenchHost(
          key: const ValueKey<String>('reduced_motion_host'),
          files: _sampleFiles(),
          reduceMotionOverride: true,
        ),
        size: const Size(1280, 800),
        settle: true,
      );
      final rmStartY = tester.getTopLeft(rubricFinder).dy;
      await tester.tap(find.text('engine_runs.rs'));
      await tester.pump();
      final rmImmediateY = tester.getTopLeft(rubricFinder).dy;
      await tester.pumpAndSettle();
      final rmEndY = tester.getTopLeft(rubricFinder).dy;
      expect(rmEndY, greaterThan(rmStartY + 20));
      expect(rmImmediateY, closeTo(rmEndY, 0.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 22 Split/Unified GPU switch, keyboard j/k/n/p hunk navigation, and search non-interference',
    (tester) async {
      await pumpThemed(
        tester,
        _WorkbenchHost(files: _sampleFiles()),
        size: const Size(1280, 800),
        settle: true,
      );

      final counter = find.byKey(
        const ValueKey<String>('workbench_hunk_counter'),
      );
      expect(
        find.descendant(of: counter, matching: find.text('1/2')),
        findsOneWidget,
      );

      // Keyboard j/k and n/p step between hunks.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: counter, matching: find.text('2/2')),
        findsOneWidget,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: counter, matching: find.text('1/2')),
        findsOneWidget,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: counter, matching: find.text('2/2')),
        findsOneWidget,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: counter, matching: find.text('1/2')),
        findsOneWidget,
      );

      // Typing j/k in search field must not hijack hunk navigation.
      await tester.tap(
        find.byKey(const ValueKey<String>('workbench_file_search')),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.pump();
      expect(
        find.descendant(of: counter, matching: find.text('1/2')),
        findsOneWidget,
      );

      // Switch to Split mode via GPU-composited FolioSwitchTransition.
      await tester.tap(
        find.byKey(const ValueKey<String>('tool_diff_mode_toggle')),
      );
      await tester.pump(const Duration(milliseconds: 48));
      expect(find.byType(FolioSwitchTransition), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('Original'), findsOneWidget);
      expect(find.text('Modified'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 22 context fold DisclosureReveal expand/collapse and instant Copy Diff feedback',
    (tester) async {
      String? copiedText;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText =
              (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await pumpThemed(
        tester,
        _WorkbenchHost(files: _sampleFiles()),
        size: const Size(1280, 800),
        settle: true,
      );

      final foldFinder = find.byType(DiffContextFoldSection);
      expect(foldFinder, findsOneWidget);
      expect(find.byType(DisclosureReveal), findsWidgets);
      expect(
        find.textContaining('mmap_size', findRichText: true),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('diff_context_fold_u-fold-0')),
      );
      await tester.pump(const Duration(milliseconds: 64));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('mmap_size', findRichText: true),
        findsOneWidget,
      );

      // Copy Diff button copies text and shows transient check icon.
      await tester.tap(
        find.byKey(const ValueKey<String>('workbench_copy_diff')),
      );
      await tester.pump();
      expect(copiedText, contains('configure_wal'));
      await tester.pump(const Duration(milliseconds: 1500));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 22 renders cleanly across 4 presets, High Contrast, RTL Arabic, Vietnamese, 320dp phone, and 200% text scale',
    (tester) async {
      final cases = <(BistreThemeData, String, Size, double)>[
        (BistreThemeData.warmSepia, 'en', const Size(1280, 800), 1.0),
        (
          BistreThemeData.resolve(isDark: false, themeId: 'deep_sepia'),
          'vi',
          const Size(1280, 800),
          1.0,
        ),
        (BistreThemeData.warmDark, 'ar', const Size(1280, 800), 2.0),
        (
          BistreThemeData.resolve(isDark: true, themeId: 'pure_black'),
          'en',
          const Size(390, 844),
          1.0,
        ),
        (
          BistreThemeData.resolve(isDark: false, highContrast: true),
          'ar',
          const Size(320, 640),
          2.0,
        ),
      ];
      for (final (theme, locale, size, scale) in cases) {
        await pumpThemed(
          tester,
          _WorkbenchHost(files: _sampleFiles()),
          theme: theme,
          locale: locale,
          size: size,
          textScale: scale,
          settle: true,
        );
        expect(find.byType(DiffReviewWorkbench), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'DiffReviewWorkbench inserts middot delimiters between headerMetaItems, separates headerUtilities, and stacks footer zones on narrow viewports',
    (tester) async {
      Widget buildWorkbench() => DiffReviewWorkbench(
        icon: BistreUiIcon.rewind,
        title: 'Review changes',
        closeLabel: 'Close',
        onClose: () {},
        files: _sampleFiles(),
        selectedFilePath: _sampleFiles().first.path,
        onSelectFile: (_) {},
        headerMetaItems: const <Widget>[
          InkText.caption('Checks: passed'),
          InkText.caption('3 files'),
        ],
        headerUtilities: <Widget>[
          EngravedButton(
            key: const ValueKey<String>('test_header_utility'),
            label: 'Inspect',
            compact: true,
            quiet: true,
            onPressed: () {},
          ),
        ],
        footer: DiffReviewWorkbenchFooter(
          leading: EngravedButton(
            key: const ValueKey<String>('test_footer_lead'),
            label: 'Discard',
            compact: true,
            onPressed: () {},
          ),
          trailing: EngravedButton(
            key: const ValueKey<String>('test_footer_trail'),
            label: 'Apply',
            compact: true,
            primary: true,
            onPressed: () {},
          ),
        ),
      );

      await pumpThemed(
        tester,
        buildWorkbench(),
        size: const Size(1280, 800),
        settle: true,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_header_meta')),
          matching: find.text('\u00B7'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_header_utilities')),
          matching: find.byKey(const ValueKey<String>('test_header_utility')),
        ),
        findsOneWidget,
      );
      final wideLead = tester.getRect(
        find.byKey(const ValueKey<String>('workbench_footer_leading')),
      );
      final wideTrail = tester.getRect(
        find.byKey(const ValueKey<String>('workbench_footer_trailing')),
      );
      expect(wideLead.right, lessThan(wideTrail.left));

      await pumpThemed(
        tester,
        buildWorkbench(),
        size: const Size(390, 844),
        settle: true,
      );
      final narrowLead = tester.getRect(
        find.byKey(const ValueKey<String>('workbench_footer_leading')),
      );
      final narrowTrail = tester.getRect(
        find.byKey(const ValueKey<String>('workbench_footer_trailing')),
      );
      expect(narrowLead.bottom, lessThanOrEqualTo(narrowTrail.top));
      expect(tester.takeException(), isNull);
    },
  );
}
