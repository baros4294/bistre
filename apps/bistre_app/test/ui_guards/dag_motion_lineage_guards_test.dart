import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/branch_compare_wire.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart'
    show BistreAnchoredPopover;
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/feed/branch_junction_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/shell/chrome/header_branch_switcher.dart';
import 'package:bistre_app/features/shell/screen/shell_overlay_host.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_branch_tree.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import 'ui_guard_helpers.dart';

const Size _kDesktop1440 = Size(1440, 900);
const String _kUnifiedPlaceholder = 'Ask anything, @ to mention, / for actions';

RecordingStubGateway _seedBranchedGateway({bool withAssistant = false}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  if (withAssistant) {
    gw.assistants.add(
      const EngineAssistant(
        id: 'ast-rust',
        name: 'Rust Architect',
        roleSubtitle: 'Systems architecture',
        systemPrompt: 'Focus on correctness.',
        defaultMode: 'act',
        badgeCode: 'RA',
        isBuiltin: false,
        createdAtMs: 1000,
      ),
    );
  }
  final thread = gw.seedThread(title: 'WAL checkpoint design');
  final user = gw.seedNode(
    threadId: thread.id,
    role: 'user',
    content: 'How should we keep SQLite WAL checkpoints fast?',
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Keep one dedicated writer thread behind a bounded channel.',
    meta: const {'model_id': kTestChatModel},
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Use WAL with PRAGMA synchronous = NORMAL for short readers.',
    meta: const {'model_id': kTestProModel},
  );
  return gw;
}

void main() {
  testWidgets(
    'Guard 19: spatial DAG lineage stays coherent across LTR or RTL gutters',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        gateway: _seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      configureTestView(tester, _kDesktop1440);
      await tester.pumpAndSettle();

      expect(find.byType(SidebarActiveBranchTree), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(SidebarActiveBranchTree),
          matching: find.text('2 / 2'),
        ),
        findsOneWidget,
      );
      expect(find.byType(HeaderBranchSwitcher), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(HeaderBranchSwitcher),
          matching: find.text('2 / 2'),
        ),
        findsOneWidget,
      );

      final junction = find.byType(BranchJunctionBar);
      expect(junction, findsOneWidget);
      final activeReplyText = find.textContaining(
        'PRAGMA synchronous = NORMAL',
      );
      expect(activeReplyText, findsAtLeastNWidgets(1));
      expect(
        tester.getRect(junction).bottom,
        lessThanOrEqualTo(tester.getRect(activeReplyText.first).top + 2.0),
      );

      await pumpThemed(
        tester,
        const BranchDiffHighlightView(
          rows: [
            BranchDiffRow(kind: BranchDiffRowKind.added, text: 'تحديث المسار'),
            BranchDiffRow(kind: BranchDiffRowKind.unchanged, text: '```rust'),
            BranchDiffRow(
              kind: BranchDiffRowKind.removed,
              text: 'pub fn checkpoint() {}',
            ),
            BranchDiffRow(kind: BranchDiffRowKind.unchanged, text: '```'),
          ],
          fallbackContent: '',
        ),
        locale: 'ar',
        settle: true,
      );

      final arRowRect = tester.getRect(
        find.byKey(const ValueKey<String>('branch_diff_row_0')),
      );
      final arMarkerRect = tester.getRect(
        find.byKey(const ValueKey<String>('diff_marker_added')),
      );
      expect(arMarkerRect.left, greaterThan(arRowRect.center.dx));

      final codeRowRect = tester.getRect(
        find.byKey(const ValueKey<String>('branch_diff_row_2')),
      );
      final codeMarkerRect = tester.getRect(
        find.byKey(const ValueKey<String>('diff_marker_removed')),
      );
      expect(codeMarkerRect.right, lessThan(codeRowRect.center.dx));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Guard 20: overlays animate reverse exits with 840 dp dock stability',
    (tester) async {
      final payload = ValueNotifier<String?>('modal');
      addTearDown(payload.dispose);
      VoidCallback? completeExit;
      var lastVisible = false;

      Widget buildHost({required bool disableAnimations}) => MediaQuery(
        data: MediaQueryData(
          size: _kDesktop1440,
          disableAnimations: disableAnimations,
        ),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: ShellOverlayHost<String>(
            listenable: payload,
            resolvePayload: () => payload.value,
            reduceMotionOverride: () => false,
            builder: (val, visible, onExitComplete) {
              lastVisible = visible;
              completeExit = onExitComplete;
              return Text('overlay:$val');
            },
          ),
        ),
      );

      await tester.pumpWidget(buildHost(disableAnimations: false));
      expect(find.text('overlay:modal'), findsOneWidget);
      expect(lastVisible, isTrue);

      payload.value = null;
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('overlay:modal'), findsOneWidget);
      expect(lastVisible, isFalse);

      completeExit!();
      await tester.pump();
      expect(find.text('overlay:modal'), findsNothing);

      payload.value = 'instant';
      await tester.pumpWidget(buildHost(disableAnimations: true));
      expect(find.text('overlay:instant'), findsOneWidget);
      payload.value = null;
      await tester.pump();
      expect(find.text('overlay:instant'), findsNothing);

      final hDock = await ShellHarness.pump(
        tester,
        gateway: _seedBranchedGateway(),
      );
      addTearDown(hDock.dispose);
      configureTestView(tester, _kDesktop1440);
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('shell.header_branch_switcher')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BistreAnchoredPopover), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(BistreAnchoredPopover), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(BistreAnchoredPopover), findsNothing);

      configureTestView(tester, const Size(799, 900));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byType(FolioMessageFeed)).left,
        lessThanOrEqualTo(1.0),
      );

      configureTestView(tester, const Size(840, 900));
      await tester.pumpAndSettle();
      final sidebar840 = tester.getRect(find.byType(FolioSidebar));
      final feed840 = tester.getRect(find.byType(FolioMessageFeed));
      expect(sidebar840.right, lessThanOrEqualTo(feed840.left + 1.0));
      expect(feed840.left, greaterThanOrEqualTo(200.0));

      configureTestView(tester, const Size(824, 900));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byType(FolioMessageFeed)).left,
        greaterThanOrEqualTo(200.0),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Guard 21: composer placeholder stays unified across chats or assistants',
    (tester) async {
      final gw = _seedBranchedGateway(withAssistant: true);
      final desktop = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(desktop.dispose);
      configureTestView(tester, _kDesktop1440);
      await tester.pumpAndSettle();

      expect(find.text(_kUnifiedPlaceholder), findsOneWidget);
      expect(find.textContaining('Message '), findsNothing);

      await desktop.controller.threadController.createNewFolio();
      await tester.pumpAndSettle();
      expect(find.text(_kUnifiedPlaceholder), findsOneWidget);
      expect(find.textContaining('Message '), findsNothing);

      await desktop.controller.assistantCatalogController.selectAssistant(
        'ast-rust',
      );
      await tester.pumpAndSettle();
      expect(find.text(_kUnifiedPlaceholder), findsOneWidget);
      expect(find.textContaining('Message Rust Architect'), findsNothing);

      final phone = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
        gateway: _seedBranchedGateway(withAssistant: true),
      );
      addTearDown(phone.dispose);
      await phone.controller.assistantCatalogController.selectAssistant(
        'ast-rust',
      );
      await tester.pumpAndSettle();
      expect(find.text(_kUnifiedPlaceholder), findsOneWidget);
      expect(find.textContaining('Message '), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Guard 22: mobile composer stays single-row across phone widths', (
    tester,
  ) async {
    final phone = await ShellHarness.pump(
      tester,
      layout: ShellLayout.phone,
      gateway: _seedBranchedGateway(),
    );
    addTearDown(phone.dispose);

    final controls = <Finder>[
      find.byKey(const Key('composer_add_button')),
      find.byKey(const Key('composer_model_switcher')),
      find.byType(ContextGaugeRing),
      find.byKey(const ValueKey('composer_send')),
    ];

    for (final size in const <Size>[Size(360, 780), Size(320, 640)]) {
      configureTestView(tester, size);
      await tester.pumpAndSettle();
      expectHorizontalCenterAlignment(
        tester,
        controls,
        reason:
            'Mobile composer bar at ${size.width.toInt()} dp must fit one row',
      );
    }

    configureTestView(tester, const Size(390, 844), textScale: 2.0);
    await tester.pumpAndSettle();
    expectHorizontalCenterAlignment(
      tester,
      controls,
      reason: 'Mobile composer bar at 390 dp / 200% text must fit one row',
    );

    configureTestView(tester, const Size(320, 640), textScale: 2.0);
    await tester.pumpAndSettle();
    final addRect = tester.getRect(controls[0]);
    final gaugeRect = tester.getRect(controls[2]);
    final sendRect = tester.getRect(controls[3]);
    expect(gaugeRect.top, greaterThan(addRect.bottom - 2.0));
    expect(
      (gaugeRect.center.dy - sendRect.center.dy).abs(),
      lessThanOrEqualTo(1.5),
    );
    expect((gaugeRect.left - addRect.left).abs(), lessThanOrEqualTo(2.0));
    expect(tester.takeException(), isNull);
  });
}
