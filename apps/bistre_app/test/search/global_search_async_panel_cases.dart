import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/stub_query_defaults.dart';
import '../support/test_helpers.dart';
import 'inline_find_global_test.dart';

void registerGlobalSearchAsyncPanelTests() {
  group('GlobalSearchModal async panel & compact filters', () {
    testWidgets(
      'GlobalSearchModal shows skeleton cards during debounce and fetch before settling empty',
      (t) async {
        final gate = Completer<List<EngineSearchHit>>();
        final gw = seedFilteredSearchGateway()
          ..on<List<EngineSearchHit>>('searchNodes', (_) => gate.future);

        await withShell(t, gw: gw, (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);

          final emptyCopy = s.t(L10nKey.shellSearchResults, {'count': 0});
          await t.enterText(globalSearchEditable(s), 'missing_term');
          await t.pump(const Duration(milliseconds: 40));

          final skeleton = t.widget<FolioSkeletonRows>(
            find.byType(FolioSkeletonRows),
          );
          expect(skeleton.style, FolioSkeletonStyle.cards);
          expect(find.text(emptyCopy), findsNothing);

          await t.pump(const Duration(milliseconds: 120));
          expect(find.byType(FolioSkeletonRows), findsOneWidget);
          expect(find.text(emptyCopy), findsNothing);

          gate.complete(const <EngineSearchHit>[]);
          await pumpFrames(t, 4);
          expect(find.byType(FolioSkeletonRows), findsNothing);
          expect(find.text(emptyCopy), findsOneWidget);
        });
      },
    );

    testWidgets(
      'GlobalSearchModal refreshes with progress bar over dimmed hits and Clear resets filters',
      (t) async {
        final refreshGate = Completer<List<EngineSearchHit>>();
        var calls = 0;
        final gw = seedFilteredSearchGateway();
        gw.on<List<EngineSearchHit>>('searchNodes', (call) {
          calls++;
          if (calls == 2) return refreshGate.future;
          return stubSearchNodes(gw, call);
        });

        await withShell(t, gw: gw, (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);

          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
          expect(
            find.byKey(const ValueKey<String>('global_search_clear_filters')),
            findsNothing,
          );

          await pickGlobalSearchDropdownOption(
            t,
            'global_search_role_filter',
            s.t(L10nKey.shellRoleAssistant),
          );
          expect(find.byType(FolioProgressBar), findsOneWidget);
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
          expect(
            find.byKey(const ValueKey<String>('global_search_clear_filters')),
            findsOneWidget,
          );

          refreshGate.complete(const <EngineSearchHit>[
            EngineSearchHit(
              nodeId: 'n-alpha-ast',
              threadId: 't-alpha',
              threadTitle: 'Release Checklist',
              role: 'assistant',
              snippet: 'We can deploy the signed build tonight.',
              createdAtMs: 1000,
            ),
          ]);
          await pumpFrames(t, 4);
          expect(find.byType(FolioProgressBar), findsNothing);
          expect(find.byType(GlobalSearchHitCard), findsOneWidget);

          await t.tap(
            find.byKey(const ValueKey<String>('global_search_clear_filters')),
          );
          await pumpFrames(t, 4);
          expect(
            find.byKey(const ValueKey<String>('global_search_clear_filters')),
            findsNothing,
          );
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
        });
      },
    );

    testWidgets(
      'GlobalSearchModal surfaces inline error with Retry without leaking to background banner',
      (t) async {
        var shouldFail = true;
        final gw = seedFilteredSearchGateway();
        gw.on<List<EngineSearchHit>>('searchNodes', (call) async {
          if (shouldFail) throw StateError('fts5 syntax error near OR');
          return stubSearchNodes(gw, call);
        });

        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.openGlobalSearch();
          await pumpFrames(t, 4);

          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);

          expect(c.lastDiagnosticDetail, isNull);
          expect(c.session.diagnosticFor(c.activeThread?.id), isNull);
          expect(
            find.descendant(
              of: find.byType(GlobalSearchModal),
              matching: find.byType(BistreStatusMark),
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey<String>('async_panel_retry_button')),
            findsOneWidget,
          );
          expect(
            find.text(s.t(L10nKey.shellSearchResults, {'count': 0})),
            findsNothing,
          );

          shouldFail = false;
          await t.tap(
            find.byKey(const ValueKey<String>('async_panel_retry_button')),
          );
          await pumpFrames(t, 4);

          expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
          expect(
            find.byKey(const ValueKey<String>('async_panel_retry_button')),
            findsNothing,
          );
        });
      },
    );

    testWidgets(
      'GlobalSearchModal drops stale responses and errors from superseded queries',
      (t) async {
        final slowError = Completer<List<EngineSearchHit>>();
        final slowSuccess = Completer<List<EngineSearchHit>>();
        final gw = seedFilteredSearchGateway()
          ..on<List<EngineSearchHit>>('searchNodes', (call) {
            final q = (call.arg(0)! as String).trim();
            if (q == 'first') return slowError.future;
            if (q == 'second') return slowSuccess.future;
            return Future<List<EngineSearchHit>>.value(const <EngineSearchHit>[
              EngineSearchHit(
                nodeId: 'n-final',
                threadId: 't-beta',
                threadTitle: 'Infra Migration',
                role: 'assistant',
                snippet: 'Final settled hit',
                createdAtMs: 2000,
              ),
            ]);
          });

        await withShell(t, gw: gw, (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);

          await t.enterText(globalSearchEditable(s), 'first');
          await t.pump(const Duration(milliseconds: 160));
          await t.enterText(globalSearchEditable(s), 'second');
          await t.pump(const Duration(milliseconds: 160));
          await t.enterText(globalSearchEditable(s), 'third');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);
          expect(find.text('Final settled hit'), findsOneWidget);

          slowError.completeError(StateError('stale fts error'));
          slowSuccess.complete(const <EngineSearchHit>[
            EngineSearchHit(
              nodeId: 'n-stale',
              threadId: 't-alpha',
              threadTitle: 'Stale Title',
              role: 'user',
              snippet: 'Stale hit should be dropped',
              createdAtMs: 1000,
            ),
          ]);
          await pumpFrames(t, 4);

          expect(find.text('Final settled hit'), findsOneWidget);
          expect(find.text('Stale hit should be dropped'), findsNothing);
          expect(
            find.byKey(const ValueKey<String>('async_panel_retry_button')),
            findsNothing,
          );
        });
      },
    );

    testWidgets(
      'GlobalSearchModal keeps filter bar single-row with 30 projects inside 540px frame',
      (t) async {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<List<EngineProject>>(
            'listProjects',
            (_) => <EngineProject>[
              for (var i = 0; i < 30; i++)
                EngineProject(
                  id: 'proj-$i',
                  name: 'Workspace Project $i',
                  createdAtMs: 100 + i,
                ),
            ],
          );
        final th = gw.seedThread(
          title: 'Architecture Notes',
          updatedAtMs: nowMs,
        );
        for (var i = 0; i < 6; i++) {
          gw.seedNode(
            threadId: th.id,
            role: 'assistant',
            content: 'Migration checklist item $i',
          );
        }

        await withShell(t, gw: gw, (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);
          await t.enterText(globalSearchEditable(s), 'Migration');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);

          final barSize = t.getSize(
            find.byKey(const ValueKey<String>('global_search_filter_bar')),
          );
          expect(barSize.height, lessThanOrEqualTo(52));
          expect(find.byType(GlobalSearchHitCard), findsNWidgets(6));
          expect(t.takeException(), isNull);
        });
      },
    );
  });
}
