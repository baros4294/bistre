import 'dart:io';
import 'dart:typed_data';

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
        'lib/bridge/shell_state.dart',
        'lib/features/chat/markdown/streaming_markdown_tracker.dart',
        'lib/features/shell/controller/thread_store.dart',
        'lib/features/shell/controller/ui_prefs_store.dart',
      ];
      for (final rel in files) {
        final src = File(rel).readAsStringSync();
        expect(src.contains('jsonDecode'), isFalse, reason: rel);
        expect(src.contains('.fromJson'), isFalse, reason: rel);
      }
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
}
