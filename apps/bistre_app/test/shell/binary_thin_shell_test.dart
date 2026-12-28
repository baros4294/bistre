import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/api.dart' show BistreNativeBridge;
import 'package:bistre_app/bridge/bin_reader.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/thread_store.dart';
import 'package:bistre_app/features/shell/controller/ui_prefs_store.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'hot-path thin shell files contain zero jsonDecode or fromJson calls',
    () {
      const files = <String>[
        'lib/bridge/action_stream.dart',
        'lib/features/chat/markdown/streaming_markdown_tracker.dart',
        'lib/features/shell/controller/thread_store.dart',
        'lib/features/shell/controller/ui_prefs_store.dart',
      ];
      for (final rel in files) {
        final src = File(rel).readAsStringSync();
        expect(src.contains('jsonDecode'), isFalse, reason: rel);
        expect(src.contains('.fromJson'), isFalse, reason: rel);
      }
      final actionStreamSrc = File('lib/bridge/action_stream.dart')
          .readAsStringSync();
      expect(actionStreamSrc.contains('jsonEncode'), isFalse);
      expect(actionStreamSrc.contains('toJson'), isFalse);
    },
  );

  test('UiPrefsStore uses a single settingsProjection source of truth', () {
    final store = UiPrefsStore(
      computeAppearance: () => throw UnimplementedError(),
    );
    addTearDown(store.dispose);
    expect(store.settingsProjection.settings.theme, store.settings.theme);
    expect(
      store.settingsProjection.uiPrefs.showUserAvatar,
      store.uiPrefs.showUserAvatar,
    );

    store.settings = store.settings.copyWith(theme: 'night', fontSizePx: 19);
    expect(store.settingsProjection.settings.theme, 'night');
    expect(store.settingsProjection.settings.fontSizePx, 19);

    store.uiPrefs = store.uiPrefs.copyWith(showUserAvatar: false);
    expect(store.settingsProjection.uiPrefs.showUserAvatar, isFalse);

    store.settingsProjection = EngineSettingsProjection(
      settings: store.settings.copyWith(theme: 'paper'),
      uiPrefs: store.uiPrefs.copyWith(renderUserMarkdown: false),
    );
    expect(store.settings.theme, 'paper');
    expect(store.uiPrefs.renderUserMarkdown, isFalse);
  });

  test('BinReader rejects truncated payloads with FormatException', () {
    final empty = BinReader(Uint8List(0));
    expect(empty.readU8, throwsFormatException);

    final shortU32 = BinReader(Uint8List.fromList(const <int>[1, 2]));
    expect(shortU32.readU32, throwsFormatException);

    final badLenStr = BinReader(
      Uint8List.fromList(const <int>[5, 0, 0, 0, 65]),
    );
    expect(badLenStr.readString, throwsFormatException);

    final badBool = BinReader(Uint8List.fromList(const <int>[2]));
    expect(badBool.readBool, throwsFormatException);
  });

  test('ActionTriggerKind and ActionSourceKind wire tags roundtrip and reject invalid tags', () {
    expect(ActionTriggerKind.values.map((v) => v.wireTag).toList(), const <int>[
      0,
      1,
      2,
      3,
    ]);
    for (final kind in ActionTriggerKind.values) {
      expect(ActionTriggerKind.fromWireTag(kind.wireTag), kind);
    }
    for (final bad in const <int>[-1, 4, 255]) {
      expect(
        () => ActionTriggerKind.fromWireTag(bad),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'binary_action_trigger_tag',
          ),
        ),
      );
    }

    expect(ActionSourceKind.values.map((v) => v.wireTag).toList(), const <int>[
      0,
      1,
      2,
      3,
      4,
      5,
      6,
      7,
      8,
      9,
    ]);
    for (final kind in ActionSourceKind.values) {
      expect(ActionSourceKind.fromWireTag(kind.wireTag), kind);
    }
    for (final bad in const <int>[-1, 10, 255]) {
      expect(
        () => ActionSourceKind.fromWireTag(bad),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'binary_action_source_tag',
          ),
        ),
      );
    }
  });

  test(
    'BinWriter and action/branch binary decoders roundtrip and fail closed',
    () {
      final routeWriter = BinWriter()
        ..writeU8(1)
        ..writeU8(1)
        ..writeString('/')
        ..writeString('comp')
        ..writeU32(2)
        ..writeU32(7);
      final routeBytes = routeWriter.takeBytes();
      final route = ActionTriggerRoute.decodeBytes(routeBytes);
      expect(route.trigger, ActionTriggerKind.slash);
      expect(route.query, 'comp');
      expect(route.replaceStart, 2);
      expect(route.replaceEnd, 7);

      final projWriter = BinWriter()
        ..writeU8(1)
        ..writeU32(1)
        ..writeU8(2)
        ..writeString('@')
        ..writeString('wal')
        ..writeU32(6)
        ..writeU32(10)
        ..writeU32(1)
        ..writeU32(1)
        ..writeString('id-1')
        ..writeU8(1)
        ..writeString('/compare')
        ..writeString('Compare')
        ..writeString('Desc')
        ..writeString('Sec')
        ..writeString('DAG')
        ..writeString('Ctrl+K')
        ..writeBool(true)
        ..writeString('icon')
        ..writeI32(-12);
      final proj = ActionStreamProjection.decodeBytes(projWriter.takeBytes());
      expect(proj.route.trigger, ActionTriggerKind.mention);
      expect(proj.items.single.source, ActionSourceKind.slashCommand);
      expect(proj.items.single.score, -12);

      final cmpWriter = BinWriter()
        ..writeU8(2)
        ..writeU32(2)
        ..writeString('u1')
        ..writeU32(1)
        ..writeU32(0)
        ..writeU32(1)
        ..writeString('s1')
        ..writeU32(0)
        ..writeU32(2)
        ..writeString('assistant')
        ..writeString('test-chat-model')
        ..writeString('Preview')
        ..writeI64(1735689600000)
        ..writeU32(3)
        ..writeU64(150)
        ..writeU32(12)
        ..writeBool(false)
        ..writeBool(true)
        ..writeU32(1)
        ..writeU32(2)
        ..writeU32(3)
        ..writeI64(-5)
        ..writeU32(1)
        ..writeU8(1)
        ..writeString('added line');
      final frame = BranchCompareFrame.decodeBytes(cmpWriter.takeBytes());
      expect(frame.parentKey, 'u1');
      expect(frame.wordDelta, -5);
      expect(frame.siblings.single.isCompared, isTrue);
      expect(frame.siblings.single.createdAtMs, 1735689600000);
      expect(frame.diffRows.single.kind, BranchDiffRowKind.added);
      expect(frame.diffRows.single.text, 'added line');

      expect(
        () =>
            ActionTriggerRoute.decodeBytes(Uint8List.fromList(const <int>[2])),
        throwsFormatException,
      );
      expect(
        () => ActionTriggerRoute.decodeBytes(
          Uint8List.fromList(<int>[...routeBytes, 0]),
        ),
        throwsFormatException,
      );
      expect(
        () => ActionStreamProjection.decodeBytes(
          Uint8List.fromList(const <int>[1, 1, 0, 0, 0, 99]),
        ),
        throwsFormatException,
      );
      expect(
        () => BranchCompareFrame.decodeBytes(
          Uint8List.fromList(const <int>[1, 1, 0, 0]),
        ),
        throwsFormatException,
      );
    },
  );

  test('live FFI binary roundtrip for action_stream and branch_compare', () {
    final bridge = BistreNativeBridge.tryInstance();
    if (bridge == null) {
      expect(parseActionTrigger('/comp').trigger, ActionTriggerKind.palette);
      return;
    }
    final trig = parseActionTrigger('  /comp');
    expect(trig.trigger, ActionTriggerKind.slash);
    expect(trig.query, 'comp');
    expect(trig.replaceStart, 2);

    final proj = queryActionStream(
      trigger: ActionTriggerKind.slash,
      query: 'comp',
      items: const <ActionItemInput>[
        ActionItemInput(
          id: 'c1',
          trigger: ActionTriggerKind.slash,
          source: ActionSourceKind.slashCommand,
          token: '/compare',
          label: '/compare',
          description: 'Compare branches',
        ),
        ActionItemInput(
          id: 'c2',
          trigger: ActionTriggerKind.slash,
          source: ActionSourceKind.slashCommand,
          token: '/clear',
          label: '/clear',
          description: 'New chat',
        ),
      ],
    );
    expect(proj.totalMatches, 1);
    expect(proj.items.single.id, 'c1');
    expect(proj.items.single.token, '/compare');

    final cmp = projectBranchCompare(
      parentKey: 'u1',
      activeIndex: 1,
      siblings: const <BranchSiblingInput>[
        BranchSiblingInput(
          id: 'a1',
          role: 'assistant',
          modelId: 'test-chat-model',
          content: 'Line one\nLine two\n',
          createdAtMs: 1000,
          descendantCount: 2,
          inputTokens: 100,
          outputTokens: 50,
        ),
        BranchSiblingInput(
          id: 'a2',
          role: 'assistant',
          modelId: 'test-chat-model',
          content: 'Line one\nLine three\nLine four\n',
          createdAtMs: 2000,
          descendantCount: 4,
          inputTokens: 120,
          outputTokens: 80,
        ),
      ],
    );
    expect(cmp.parentKey, 'u1');
    expect(cmp.compareIndex, 0);
    expect(cmp.unchangedLines, 1);
    expect(cmp.addedLines, 1);
    expect(cmp.removedLines, 2);
    expect(cmp.wordDelta, -2);
    expect(cmp.siblings.first.createdAtMs, 1000);
    expect(cmp.diffRows.length, 4);
    expect(
      bridge.queryActionStreamBin(Uint8List.fromList(const <int>[99])),
      isEmpty,
    );
    expect(
      bridge.projectBranchCompareBin(Uint8List.fromList(const <int>[99])),
      isEmpty,
    );
  });

  test('EngineSettings equality and hashCode compare fields directly', () {
    final a = const EngineSettings().copyWith(
      theme: 'night',
      disabledThinkingLevels: const <String>['low', 'medium'],
      maskWindowTitleAndNotifications: true,
    );
    final b = const EngineSettings().copyWith(
      theme: 'night',
      disabledThinkingLevels: <String>['low', 'medium'],
      maskWindowTitleAndNotifications: true,
    );
    final c = a.copyWith(disabledThinkingLevels: const <String>['low']);
    final d = a.copyWith(maskWindowTitleAndNotifications: false);

    expect(a, equals(b));
    expect(a.hashCode, equals(b.hashCode));
    expect(a, isNot(equals(c)));
    expect(a, isNot(equals(d)));
  });

  testWidgets(
    'MarkdownFolioView enforces 32-entry cache cap and evicts on idle and thread switch',
    (tester) async {
      MarkdownFolioView.clearParseCache();
      expect(MarkdownFolioView.debugParseCacheEntries, 0);

      Widget wrap(String md) => Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: SingleChildScrollView(
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
        ),
      );

      for (var i = 0; i < 40; i++) {
        await tester.pumpWidget(wrap('Message $i with **bold** text'));
      }
      expect(MarkdownFolioView.debugParseCacheEntries, greaterThan(0));
      expect(MarkdownFolioView.debugParseCacheEntries, lessThanOrEqualTo(32));

      MarkdownFolioView.evictForIdle();
      expect(MarkdownFolioView.debugParseCacheEntries, 0);
      expect(MarkdownFolioView.debugTableWidthCacheEntries, 0);

      await tester.pumpWidget(wrap('Cached before switch'));
      expect(MarkdownFolioView.debugParseCacheEntries, 1);

      final store = ThreadStore(defaultThreadTitle: 'New chat');
      addTearDown(store.dispose);
      const t1 = EngineThread(
        id: 't-1',
        workspaceId: 'default',
        title: 'One',
        mode: 'act',
        createdAtMs: 1,
        updatedAtMs: 1,
      );
      const t2 = EngineThread(
        id: 't-2',
        workspaceId: 'default',
        title: 'Two',
        mode: 'act',
        createdAtMs: 2,
        updatedAtMs: 2,
      );
      store.commitActiveThread(
        thread: t1,
        partialSpendMicros: null,
        pinnedContextNodeId: null,
        checkpoints: const [],
        draft: '',
      );
      store.commitActiveThread(
        thread: t2,
        partialSpendMicros: null,
        pinnedContextNodeId: null,
        checkpoints: const [],
        draft: '',
      );
      expect(MarkdownFolioView.debugParseCacheEntries, 0);
    },
  );

  test('EngineSettingsProjection.fromBin decodes all 5 sealed control variants and rejects unknown tags', () {
    void writeRowHeader(BinWriter w, String id, int platformTag) {
      w
        ..writeString(id)
        ..writeString('anchor.$id')
        ..writeU8(0)
        ..writeString('sec.controls')
        ..writeString('label.$id')
        ..writeOptString(null)
        ..writeU8(platformTag);
    }

    final w = BinWriter()
      ..writeU8(1)
      ..writeU32(1)
      ..writeU32(1)
      ..writeString('sec.controls')
      ..writeU8(0)
      ..writeString('sec.title')
      ..writeU32(5);

    writeRowHeader(w, 'r_toggle', 5);
    w
      ..writeU8(0)
      ..writeBool(true)
      ..writeOptString(null);

    writeRowHeader(w, 'r_choice', 5);
    w
      ..writeU8(1)
      ..writeString('opt_a')
      ..writeU8(1)
      ..writeU32(1)
      ..writeString('opt_a')
      ..writeString('lbl.a')
      ..writeOptString('Option A')
      ..writeOptString('sun')
      ..writeStrings(const ['alpha'])
      ..writeOptString(null);

    writeRowHeader(w, 'r_slider', 5);
    w
      ..writeU8(2)
      ..writeI64(18)
      ..writeI64(12)
      ..writeI64(24)
      ..writeI64(2)
      ..writeI64(16)
      ..writeOptString('unit.px')
      ..writeOptI64(10)
      ..writeOptString(null);

    writeRowHeader(w, 'r_text', 5);
    w
      ..writeU8(3)
      ..writeString('ada')
      ..writeOptString('ph.name')
      ..writeBool(true)
      ..writeBool(true)
      ..writeOptString(null);

    writeRowHeader(w, 'r_action', 5);
    w
      ..writeU8(4)
      ..writeString('act.reset')
      ..writeString('lbl.reset')
      ..writeBool(true)
      ..writeOptString(null);

    final rows = EngineSettingsProjection.fromBin(w.takeBytes())
        .sections
        .single
        .rows;
    expect(rows.length, 5);
    expect(
      rows[0].control,
      isA<EngineToggleControlSpec>().having((c) => c.value, 'value', isTrue),
    );
    expect(
      rows[1].control,
      isA<EngineChoiceControlSpec>()
          .having((c) => c.value, 'value', 'opt_a')
          .having(
            (c) => c.presentation,
            'presentation',
            EngineChoicePresentation.optionList,
          )
          .having((c) => c.choices.single.searchTerms, 'terms', ['alpha']),
    );
    expect(
      rows[2].control,
      isA<EngineSliderControlSpec>()
          .having((c) => c.value, 'value', 18)
          .having((c) => c.min, 'min', 12)
          .having((c) => c.max, 'max', 24)
          .having((c) => c.step, 'step', 2)
          .having((c) => c.defaultValue, 'defaultValue', 16)
          .having((c) => c.unitKey, 'unitKey', 'unit.px')
          .having((c) => c.scaleDivisor, 'scaleDivisor', 10),
    );
    expect(
      rows[3].control,
      isA<EngineTextControlSpec>()
          .having((c) => c.value, 'value', 'ada')
          .having((c) => c.placeholderKey, 'placeholderKey', 'ph.name')
          .having((c) => c.secret, 'secret', isTrue)
          .having((c) => c.technicalLtr, 'technicalLtr', isTrue),
    );
    expect(
      rows[4].control,
      isA<EngineActionControlSpec>()
          .having((c) => c.actionId, 'actionId', 'act.reset')
          .having((c) => c.labelKey, 'labelKey', 'lbl.reset')
          .having((c) => c.destructive, 'destructive', isTrue),
    );

    final bad = BinWriter()
      ..writeU8(1)
      ..writeU32(1)
      ..writeU32(1)
      ..writeString('sec.bad')
      ..writeU8(0)
      ..writeString('sec.title')
      ..writeU32(1);
    writeRowHeader(bad, 'r_bad', 5);
    bad.writeU8(99);
    expect(
      () => EngineSettingsProjection.fromBin(bad.takeBytes()),
      throwsFormatException,
    );
  });

  test('EngineSettingsProjection.fromBin decodes all 4 choice presentations and all 6 platform tags', () {
    const platformTags = <int>[0, 1, 2, 3, 4, 5, 99];
    const presTags = <int>[0, 1, 2, 3, 99, 2, 0];
    final w = BinWriter()
      ..writeU8(1)
      ..writeU32(1)
      ..writeU32(1)
      ..writeString('sec.tags')
      ..writeU8(0)
      ..writeString('sec.title')
      ..writeU32(platformTags.length);
    for (var i = 0; i < platformTags.length; i++) {
      w
        ..writeString('row_$i')
        ..writeString('anchor_$i')
        ..writeU8(0)
        ..writeString('sec.tags')
        ..writeString('label_$i')
        ..writeOptString(null)
        ..writeU8(platformTags[i])
        ..writeU8(1)
        ..writeString('v')
        ..writeU8(presTags[i])
        ..writeU32(0)
        ..writeOptString(null);
    }

    final rows = EngineSettingsProjection.fromBin(w.takeBytes())
        .sections
        .single
        .rows;
    expect(rows.map((r) => r.platform).toList(), const [
      EngineSettingPlatform.desktop,
      EngineSettingPlatform.desktopNonWayland,
      EngineSettingPlatform.windows,
      EngineSettingPlatform.android,
      EngineSettingPlatform.desktopOrAndroid,
      EngineSettingPlatform.all,
      EngineSettingPlatform.all,
    ]);
    expect(
      rows
          .map((r) => (r.control as EngineChoiceControlSpec).presentation)
          .toList(),
      const [
        EngineChoicePresentation.segmented,
        EngineChoicePresentation.optionList,
        EngineChoicePresentation.dropdown,
        EngineChoicePresentation.searchableDropdown,
        EngineChoicePresentation.dropdown,
        EngineChoicePresentation.dropdown,
        EngineChoicePresentation.segmented,
      ],
    );
  });
}
