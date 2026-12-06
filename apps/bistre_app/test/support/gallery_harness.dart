/// Shared deterministic gallery harness (`just ui-gallery`): bundled OFL fonts, on-disk ICU
/// catalogs, high-DPI PNG capture, and a seeded in-memory engine gateway extending
/// [FakeEngineGateway].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/math_font_gate.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_engine_gateway.dart';

export 'fake_context.dart' show kTestDialectDescriptors;

/// Loads the real bundled OFL fonts (`Inter`, `JetBrainsMono`, `NotoSansMath`) and an Arabic
/// fallback, so gallery captures (`just ui-gallery`, `gallery_scenes.dart`) render like the app.
Future<void> loadBundledFonts() async {
  final fontRoot = Directory('assets/fonts').existsSync()
      ? Directory('assets/fonts')
      : Directory('apps/bistre_app/assets/fonts');

  Future<void> loadFamily(String family, List<String> files) async {
    final loader = FontLoader(family);
    for (final name in files) {
      final bytes = File('${fontRoot.path}/$name').readAsBytesSync();
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  }

  await loadFamily('Inter', const <String>[
    'inter-regular.ttf',
    'inter-medium.ttf',
    'inter-semibold.ttf',
    'inter-bold.ttf',
  ]);
  await loadFamily('JetBrainsMono', const <String>[
    'jetbrains-mono-regular.ttf',
    'jetbrains-mono-medium.ttf',
  ]);
  final mathBytes = File('${fontRoot.path}/noto-sans-math-regular.ttf')
      .readAsBytesSync();
  await MathFontGate.ensureLoaded(
    source: Future<ByteData>.value(ByteData.sublistView(mathBytes)),
  );

  var arabicLoaded = false;
  final envArabicFont = Platform.environment['BISTRE_ARABIC_FONT']?.trim();
  final arabicCandidates = <String>[
    if (envArabicFont != null && envArabicFont.isNotEmpty) envArabicFont,
    r'C:\Windows\Fonts\segoeui.ttf',
    r'C:\Windows\Fonts\tahoma.ttf',
    '/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf',
  ];
  for (final candidate in arabicCandidates) {
    final f = File(candidate);
    if (f.existsSync()) {
      final loader = FontLoader('BistreArabicFallback');
      final bytes = f.readAsBytesSync();
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
      arabicLoaded = true;
      break;
    }
  }
  // Baselines must never record missing-glyph boxes (Linux CI installs `fonts-noto-core`).
  if (_compareGoldens && !arabicLoaded) {
    throw StateError('no Arabic fallback font for the gallery goldens');
  }
}

Map<String, BistreLocaleCatalog>? _cachedGalleryCatalogs;

BistreLocalizationController loadDiskCatalogs() {
  final cached = _cachedGalleryCatalogs;
  if (cached != null) {
    return BistreLocalizationController(catalogs: cached);
  }
  final minifiedRoot = Directory('assets/l10n').existsSync()
      ? Directory('assets/l10n')
      : Directory('apps/bistre_app/assets/l10n').existsSync()
      ? Directory('apps/bistre_app/assets/l10n')
      : null;
  final fallbackRoot = Directory('../../l10n/catalog').existsSync()
      ? Directory('../../l10n/catalog')
      : Directory('l10n/catalog');
  final catalogs = <String, BistreLocaleCatalog>{};
  for (final code in const <String>['en', 'vi', 'ar']) {
    final minFile = minifiedRoot == null
        ? null
        : File('${minifiedRoot.path}/$code.json');
    final file = minFile != null && minFile.existsSync()
        ? minFile
        : File('${fallbackRoot.path}/$code.bistre-l10n.json');
    catalogs[code] = BistreLocaleCatalog.fromJsonString(
      file.readAsStringSync(),
    );
  }
  _cachedGalleryCatalogs = Map<String, BistreLocaleCatalog>.unmodifiable(
    catalogs,
  );
  return BistreLocalizationController(catalogs: _cachedGalleryCatalogs!);
}

/// `BISTRE_GOLDENS=compare` (Linux CI only, Spec 08 §4): every capture must equal its committed
/// baseline in `test/goldens/linux/` byte for byte.
final bool _compareGoldens =
    Platform.isLinux && Platform.environment['BISTRE_GOLDENS'] == 'compare';

/// Only rasterize 1.5x PNGs when comparing goldens or explicitly requested by `just ui-gallery`.
final bool shouldCaptureGalleryPng =
    _compareGoldens ||
    Platform.environment['BISTRE_GOLDENS'] == 'write' ||
    Platform.environment['BISTRE_CAPTURE_GALLERY'] == '1' ||
    const String.fromEnvironment('BISTRE_CAPTURE_GALLERY') == '1' ||
    const bool.fromEnvironment('BISTRE_CAPTURE_GALLERY');

Future<void> capturePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  Directory outDir,
  String fileName, {
  bool settle = true,
}) async {
  Uint8List? captured;
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
  if (!shouldCaptureGalleryPng) {
    // Drain async `fontsChange` messages from `loadBundledFonts` so teardown
    // never observes a lingering `RelayoutWhenSystemFontsChangeMixin` callback.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    return;
  }
  await tester.runAsync(() async {
    final renderObject =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final image = await renderObject.toImage(pixelRatio: 1.5);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData != null) {
      captured = byteData.buffer.asUint8List();
      final target = File('${outDir.path}/$fileName');
      final unchanged =
          target.existsSync() && listEquals(target.readAsBytesSync(), captured);
      if (!unchanged) {
        final tmp = File('${outDir.path}/.$fileName.$pid.tmp');
        tmp.writeAsBytesSync(captured!);
        tmp.renameSync(target.path);
      }
    }
  });
  final bytes = captured;
  expect(bytes, isNotNull, reason: 'could not encode $fileName');
  if (!_compareGoldens || bytes == null) return;
  if (!_goldenCheckRegistered) {
    _goldenCheckRegistered = true;
    addTearDown(() {
      _goldenCheckRegistered = false;
      final problems = List<String>.of(_goldenProblems);
      _goldenProblems.clear();
      expect(
        problems,
        isEmpty,
        reason:
            '${problems.join('\n')}\nReview the ui-gallery-linux artifact; commit or replace '
            'baselines in apps/bistre_app/test/goldens/linux/ only for intended changes.',
      );
    });
  }
  final golden = File('test/goldens/linux/$fileName');
  if (!golden.existsSync()) {
    _goldenProblems.add('no Linux baseline for $fileName');
  } else if (!listEquals(golden.readAsBytesSync(), bytes)) {
    _goldenProblems.add('$fileName differs from its Linux baseline');
  }
}

final List<String> _goldenProblems = <String>[];
bool _goldenCheckRegistered = false;

/// Boots a [FolioController] on a connected [GalleryGateway] with the disk catalogs.
Future<(FolioController, GalleryGateway, BistreLocalizationController)>
bootGalleryController() async {
  final l10n = loadDiskCatalogs();
  final gw = GalleryGateway(connected: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.bootstrap('memory');
  return (ctrl, gw, l10n);
}

DateTime galleryClock() => DateTime(2026, 3, 14, 10, 30);

/// Deterministic gallery fixture gateway extending [FakeEngineGateway].
class GalleryGateway extends FakeEngineGateway {
  GalleryGateway({required bool connected, bool seedConversation = true}) {
    final nowMs = galleryClock().millisecondsSinceEpoch;
    final providers = <EngineProvider>[
      EngineProvider(
        id: 'openai',
        name: 'OpenAI',
        dialect: 'openai',
        baseUrl: 'https://api.openai.com/v1',
        defaultModel: connected ? 'gpt-4.1' : '',
        keyHint: connected ? '••••8a4f' : '',
        hasApiKey: connected,
        isEnabled: true,
        isBuiltin: true,
        useServerStateCache: false,
        iconSlug: 'openai',
        createdAtMs: 1,
        updatedAtMs: 1,
      ),
      EngineProvider(
        id: 'google_gemini',
        name: 'Google Gemini',
        dialect: 'gemini',
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
        defaultModel: connected ? 'gemini-2.5-pro' : '',
        keyHint: connected ? '••••9c2d' : '',
        hasApiKey: connected,
        isEnabled: true,
        isBuiltin: true,
        useServerStateCache: false,
        iconSlug: 'gemini',
        createdAtMs: 2,
        updatedAtMs: 2,
      ),
      const EngineProvider(
        id: 'anthropic',
        name: 'Anthropic',
        dialect: 'anthropic',
        baseUrl: 'https://api.anthropic.com/v1',
        defaultModel: 'claude-sonnet-4-5',
        keyHint: '',
        hasApiKey: false,
        isEnabled: true,
        isBuiltin: true,
        useServerStateCache: false,
        iconSlug: 'claude',
        createdAtMs: 3,
        updatedAtMs: 3,
      ),
      if (connected)
        const EngineProvider(
          id: 'deepseek',
          name: 'DeepSeek',
          dialect: 'custom_openai',
          baseUrl: 'https://api.deepseek.com/v1',
          defaultModel: 'deepseek-reasoner',
          keyHint: '••••ds01',
          hasApiKey: true,
          isEnabled: true,
          isBuiltin: false,
          useServerStateCache: false,
          iconSlug: 'deepseek',
          createdAtMs: 4,
          updatedAtMs: 4,
        ),
    ];
    final assistants = <EngineAssistant>[
      const EngineAssistant(
        id: 'default_assistant',
        name: 'Default',
        roleSubtitle: 'General local-first assistant',
        systemPrompt: '',
        defaultMode: 'chat',
        badgeCode: 'DF',
        isBuiltin: true,
        createdAtMs: 1,
      ),
      if (connected)
        const EngineAssistant(
          id: 'custom_rust',
          name: 'Rust Architect',
          roleSubtitle: 'Systems architecture & perf review',
          systemPrompt: 'Review Rust and Dart changes with strict soundness and zero-allocation discipline.',
          defaultMode: 'chat',
          badgeCode: 'RA',
          iconSlug: 'claude',
          defaultProviderId: 'openai',
          defaultModelId: 'gpt-4.1',
          temperatureMilli: 300,
          maxOutputTokens: 4096,
          isBuiltin: false,
          createdAtMs: 2,
        ),
    ];
    final threads = <EngineThread>[];
    final nodes = <EngineNode>[];
    final settings = connected
        ? const EngineSettings(
            theme: 'day',
            activeProviderId: 'openai',
            activeModelId: 'gpt-4.1',
            walletDailyCeilingMicros: null,
            otaFeedUrl: 'https://releases.bistre.dev/stable/manifest.json',
          )
        : const EngineSettings(theme: 'day');
    if (connected && seedConversation) {
      threads.addAll(<EngineThread>[
        EngineThread(
          id: 't-1',
          workspaceId: 'ws',
          title: 'Refactor SQLite WAL actor',
          mode: 'chat',
          assistantId: 'custom_rust',
          isPinned: true,
          temperatureMilli: 400,
          maxOutputTokens: 4096,
          createdAtMs: nowMs - 600000,
          updatedAtMs: nowMs - 60000,
        ),
        EngineThread(
          id: 't-2',
          workspaceId: 'ws',
          title: 'Q4 product roadmap notes',
          mode: 'chat',
          createdAtMs: nowMs - 90000000,
          updatedAtMs: nowMs - 86400000,
        ),
        EngineThread(
          id: 't-3',
          workspaceId: 'ws',
          title: 'Vietnamese & Arabic UI review',
          mode: 'chat',
          createdAtMs: nowMs - 400000000,
          updatedAtMs: nowMs - 345600000,
        ),
        EngineThread(
          id: 't-rich',
          workspaceId: 'ws',
          title: 'Architecture & Benchmark Report',
          mode: 'code',
          createdAtMs: nowMs - 450000000,
          updatedAtMs: nowMs - 400000000,
        ),
        EngineThread(
          id: 't-write',
          workspaceId: 'ws',
          title: 'The Sunken Library',
          mode: 'write',
          createdAtMs: nowMs - 500000000,
          updatedAtMs: nowMs - 450000000,
        ),
      ]);
      nodes.addAll(<EngineNode>[
        EngineNode(
          id: 'n-1',
          threadId: 't-1',
          role: 'user',
          content: 'How should we keep SQLite WAL checkpoints fast without blocking UI reads?',
          createdAtMs: nowMs - 500000,
        ),
        EngineNode(
          id: 'n-2a',
          threadId: 't-1',
          parentId: 'n-1',
          role: 'assistant',
          content: 'Keep one dedicated writer thread behind a bounded channel and open short-lived read connections.',
          createdAtMs: nowMs - 400000,
          providerMetaJson: jsonEncode(<String, Object?>{
            'model_id': 'gpt-4.1',
            'provider_name': 'OpenAI',
            'icon_slug': 'openai',
            'input_tokens': 312,
            'output_tokens': 96,
            'cost_micros': 1420,
          }),
        ),
        EngineNode(
          id: 'n-2b',
          threadId: 't-1',
          parentId: 'n-1',
          role: 'assistant',
          content:
              '## Clean Single-Writer WAL Pattern\n\n'
              'Isolating writes on one actor thread eliminates write-write `SQLITE_BUSY` while readers run concurrently:\n\n'
              '- **Writer**: One thread owning the `READ_WRITE` handle with `PRAGMA synchronous = NORMAL`.\n'
              '- **Readers**: Short-lived read-only connections dropped immediately so `wal_checkpoint(TRUNCATE)` never stalls.\n\n'
              '```rust\n'
              'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n'
              '    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n'
              '}\n'
              '```\n\n'
              '> Tip: Switch between versions using the `< 2 / 2 >` arrows above, or click **Reply** to quote this block.',
          createdAtMs: nowMs - 300000,
          providerMetaJson: jsonEncode(<String, Object?>{
            'model_id': 'gemini-2.5-pro',
            'provider_name': 'Google Gemini',
            'icon_slug': 'gemini',
            'input_tokens': 418,
            'output_tokens': 246,
            'cost_micros': 3180,
            'thinking_text': 'Checking WAL reader starvation edge cases:\n1. Dedicated single-writer thread avoids write-write SQLITE_BUSY.\n2. Dropping short-lived reader handles unblocks wal_checkpoint(TRUNCATE).',
            'thinking_duration_ms': 2400,
          }),
        ),
        EngineNode(
          id: 'n-rich-1',
          threadId: 't-rich',
          role: 'user',
          content: 'Summarize Bistre layer footprints with an equation and architecture flow.',
          createdAtMs: nowMs - 440000000,
        ),
        EngineNode(
          id: 'n-rich-2',
          threadId: 't-rich',
          parentId: 'n-rich-1',
          role: 'assistant',
          content: r'''
## Pure-Widgets & Rust Core Budgets

Frame budget scales cleanly with token throughput $\tau$ and batching interval $\Delta t = 16\text{ms}$:

$$
T_{\text{frame}} = \frac{C_{\text{layout}} + C_{\text{paint}}}{\sqrt{N_{\text{slivers}}}}
$$

| Layer | Implementation | Budget |
| :--- | :---: | ---: |
| UI Shell | Pure Widgets | 10 primitives |
| Daemon | Rust Tokio | <= 30 MB |
| Storage | SQLite WAL | p95 <= 15 ms |

```mermaid
flowchart LR
  UI[Sepia UI] --> FFI[FRB v2 16ms]
  FFI --> Core[Rust Core]
  Core --> DB[SQLite WAL]
```
''',
          createdAtMs: nowMs - 430000000,
          providerMetaJson: jsonEncode(<String, Object?>{
            'model_id': 'gpt-4.1',
            'provider_name': 'OpenAI',
            'icon_slug': 'openai',
            'input_tokens': 510,
            'output_tokens': 312,
            'cost_micros': 2480,
          }),
        ),
        EngineNode(
          id: 'n-write-1',
          threadId: 't-write',
          role: 'user',
          content: '*Avery sets the salt-crusted brass case beside the lantern.* "Rowan left this at the third bollard. Does the inner ring match Lock 7?"',
          createdAtMs: nowMs - 490000000,
        ),
        EngineNode(
          id: 'n-write-2',
          threadId: 't-write',
          parentId: 'n-write-1',
          role: 'assistant',
          content:
              '*Lyra turns the copperplate ring toward the warm lantern glow, tracing the stamped Roman numerals with her thumb.*\n\n'
              '"Not Lock 7," *she murmurs, glancing toward the dark breakwater steps.* "Look at the tide notch: Rowan shifted the bearing two leagues east. If we reach the outer floodgate before slack water, the reading room will still be dry."',
          createdAtMs: nowMs - 480000000,
          providerMetaJson: jsonEncode(<String, Object?>{
            'model_id': 'claude-sonnet-4',
            'provider_name': 'Anthropic',
            'icon_slug': 'claude',
            'input_tokens': 690,
            'output_tokens': 190,
            'cost_micros': 3900,
          }),
        ),
      ]);
    }
    replaceSeeds(
      providers: providers,
      assistants: assistants,
      threads: threads,
      nodes: nodes,
      settings: settings,
    );
  }

  /// Number of upcoming `init` calls that fail (boot-failure tests).
  int failInitTimes = 0;

  /// Thread ids whose delete reached the engine (tests of the Undo window).
  final List<String> deletedThreadIds = <String>[];

  /// Artificial `listNodes` latency per thread id (thread-switch race tests).
  final Map<String, Duration> listNodesDelays = <String, Duration>{};

  static const String _shareCode = 'ai-provider:v1:eyJuYW1lIjoiT3BlbkFJIn0';

  final List<EngineCharacterCard> _galleryCards = <EngineCharacterCard>[
    const EngineCharacterCard(
      id: 'char-lyra',
      name: 'Lyra Vance',
      description: 'Archivist of the Sunken Library. Observant, measured, carries a brass compass.',
      firstMessage: '*She sets the brass lantern onto the wet slate.* "You actually found the harbour cipher."',
      alternateGreetings: <String>[
        '*Rain drums against the iron skylights.* "We have twenty minutes before the tide seals the vault."',
      ],
    ),
    const EngineCharacterCard(
      id: 'char-rowan',
      name: 'Rowan Hale',
      description: 'Harbour cartographer who mapped the lower locks.',
    ),
  ];

  final List<EngineUserPersona> _galleryPersonas = <EngineUserPersona>[
    const EngineUserPersona(
      id: 'persona-1',
      name: 'Avery Mercer',
      description: 'Independent restorer of flooded maritime manuscripts.',
      isDefault: true,
    ),
  ];

  final List<EngineStoryEntry> _galleryStoryEntries = <EngineStoryEntry>[
    const EngineStoryEntry(
      id: 'lore-vault',
      category: 'location',
      name: 'Sunken Library',
      keys: <String>['library', 'vault', 'archive'],
      content:
          'Three submerged limestone halls beneath the eastern breakwater.',
      constant: true,
    ),
    const EngineStoryEntry(
      id: 'lore-cipher',
      name: 'Harbour Cipher',
      keys: <String>['cipher', 'brass'],
      content: 'Tidal lock bearings engraved in copperplate numerals.',
    ),
  ];

  final List<EngineStoryProgression> _galleryProgressions =
      <EngineStoryProgression>[
        const EngineStoryProgression(
          id: 'prog-1',
          entryId: 'lore-vault',
          chapterOrder: 1,
          deltaText: 'Outer floodgate jammed open after the autumn storm.',
        ),
        const EngineStoryProgression(
          id: 'prog-2',
          entryId: 'lore-cipher',
          chapterOrder: 2,
          deltaText: 'Lyra decoded the second ring pointing to Lock 7.',
        ),
      ];

  final List<EngineStoryChapter> _galleryChapters = <EngineStoryChapter>[
    const EngineStoryChapter(
      id: 'ch-1',
      threadId: 't-write',
      title: 'The Lantern & The Lock',
      eraSummary: 'Lyra and Avery recovered the brass cipher at low tide.',
    ),
    const EngineStoryChapter(
      id: 'ch-2',
      threadId: 't-write',
      orderIndex: 2,
      title: 'Submerged Reading Room',
    ),
  ];

  final List<EngineStoryScene> _galleryScenes = <EngineStoryScene>[
    const EngineStoryScene(
      id: 'sc-1',
      chapterId: 'ch-1',
      title: 'East Breakwater Steps',
      beatsText: '1. Low tide reveals the iron grate beneath the pier.\n2. Lyra checks the brass lantern wick against salt spray.\n3. Avery spots the chalk tally left by Rowan an hour earlier.',
      proseText: 'Salt mist clung to the iron rungs as the tide withdrew. Lyra tilted her brass lantern low over the flagstones, catching the faint chalk tally Rowan had promised to leave beside the third bollard.\n\n"He kept his word," she murmured, pulling her coat tighter against the harbour wind. "Ten minutes before the siphon turns."',
      wordCount: 57,
    ),
    const EngineStoryScene(
      id: 'sc-2',
      chapterId: 'ch-1',
      orderIndex: 2,
      title: 'The Copperplate Folio',
      beatsText: '1. Unlock the cedar chest.\n2. Match the compass bearings to the tidal chart.',
    ),
  ];

  EngineStoryThreadState _galleryStoryState = const EngineStoryThreadState(
    threadId: 't-write',
    activeCharacterIds: <String>['char-lyra', 'char-rowan'],
    userPersonaId: 'persona-1',
    authorNote: 'Maintain crisp sensory atmosphere, warm maritime detail, and measured dialogue.',
    storyMemory: 'Avery and Lyra are tracing the lost harbour charts before the winter flood.',
    dialogueStyling: true,
    currentChapterOrder: 2,
  );

  final List<EngineRegexRule> _galleryRegexRules = <EngineRegexRule>[
    const EngineRegexRule(
      id: 'rx-1',
      name: 'Hide OOC notes',
      pattern: r'\(\(OOC:[^)]*\)\)',
    ),
  ];

  void seedProject() {
    projects.add(
      const EngineProject(
        id: 'p-novel',
        name: 'Harbor novel',
        folderPath: '/books/harbor-novel',
        instructions: 'Keep the narration in past tense. Lyra never learns the ring\'s origin before chapter 9.',
      ),
    );
    for (final id in <String>['t-write', 't-3']) {
      final at = chatThreads.indexWhere((t) => t.id == id);
      if (at >= 0) chatThreads[at] = chatThreads[at].withWorkspace('p-novel');
    }
    workspaceHooks = const EngineWorkspaceHooksStatus(
      hooks: <EngineWorkspaceHook>[
        EngineWorkspaceHook(
          event: 'post_tool_use',
          command: 'dart format manuscript/',
          toolFilter: 'edit',
        ),
      ],
      digest: 'gallery',
      approved: false,
    );
  }

  @override
  Future<EngineHealth> init(String dataDir) async {
    if (failInitTimes > 0) {
      failInitTimes--;
      throw StateError('diag.storage.unavailable');
    }
    return super.init(dataDir);
  }

  @override
  Future<void> deleteThread(String threadId) async {
    deletedThreadIds.add(threadId);
  }

  @override
  Future<List<EngineNode>> listNodes(String threadId) async {
    final delay = listNodesDelays[threadId];
    if (delay != null) await Future<void>.delayed(delay);
    return super.listNodes(threadId);
  }

  @override
  Future<List<EngineProviderModel>> fetchProviderModels(
    String providerId,
  ) async => const <EngineProviderModel>[
    EngineProviderModel(id: 'gpt-4.1', displayName: 'GPT-4.1'),
    EngineProviderModel(id: 'gpt-4.1-mini', displayName: 'GPT-4.1 mini'),
    EngineProviderModel(id: 'o4-mini', displayName: 'o4-mini'),
  ];

  @override
  Future<List<String>> getProviderApiKeys(String providerId) async =>
      const <String>[];

  @override
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) async => null;

  @override
  Future<int> getWalletSpendMicros() async => 1850000;

  @override
  Future<int> getWalletDailySpendMicros() async => 1420000;

  @override
  Future<EngineStorageStats> getStorageStats() async => EngineStorageStats(
    dataDir: r'c:\baros4294\bistre\.bistre-dev',
    dbSizeBytes: 348160,
    coreVersion: '0.1.0',
    schemaVersion: 6,
    walModeActive: true,
    threadCount: chatThreads.length,
    nodeCount: 7,
    activeRuns: 1,
  );

  @override
  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  }) async {
    final seeded = await super.listAgentRuns(
      threadId: threadId,
      onlyActive: onlyActive,
      limit: limit,
    );
    return <EngineAgentRun>[
      ...seeded,
      const EngineAgentRun(
        id: 'run-1',
        threadId: 't-code',
        mode: 'code',
        status: 'running',
        stepIndex: 3,
        maxSteps: 24,
        unattendedPolicy: 'pause_and_notify',
        lastHeartbeatMs: 1700000000000,
        costMicros: 14200,
        createdAtMs: 1700000000000,
        updatedAtMs: 1700000005000,
      ),
    ];
  }

  @override
  Future<EnginePowerGuardStatus> powerGuardStatus() async =>
      const EnginePowerGuardStatus(
        keepAwakeActive: true,
        daemonConnected: true,
        sleepPreventedReason: 'Active agent run',
        activeRunCount: 1,
      );

  @override
  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) async =>
      const <EngineMemoryEntry>[
        EngineMemoryEntry(
          id: 'mem-1',
          scope: 'global',
          scopeId: 'default',
          key: 'style',
          content: 'Prefer concise Rust solutions with zero unwrap calls.',
          pinned: true,
        ),
      ];

  @override
  Future<List<EngineSkillIndex>> discoverWorkspaceSkills(
    String workspaceRoot,
  ) async => const <EngineSkillIndex>[
    EngineSkillIndex(
      name: 'fullstack-architect',
      description: 'Layer boundaries, UI craft, and engineering gates.',
      path: '.agents/skills/fullstack-architect/SKILL.md',
    ),
  ];

  @override
  Future<String> loadSkillBody(String workspaceRoot, String skillPath) async =>
      '# Fullstack Architect\nKeep strict layer separation.';

  @override
  Future<List<EngineCronJob>> listCronJobs() async => const <EngineCronJob>[
    EngineCronJob(
      id: 'cron-1',
      name: 'Morning codebase digest',
      scheduleExpr: '0 9 * * *',
      prompt: 'Summarize overnight commits and open issues.',
    ),
  ];

  @override
  Future<EngineMcpRegistryPage> searchMcpRegistry(
    String query, {
    String? cursor,
  }) async => const EngineMcpRegistryPage(
    entries: <EngineMcpRegistryEntry>[
      EngineMcpRegistryEntry(
        name: 'io.github.acme/notes',
        description: 'Read and write notes in your notebook.',
        version: '1.2.0',
        server: EngineMcpServerConfig(
          id: 'mcp_gallery_notes',
          name: 'notes',
          transport: 'http',
          url: 'https://notes.acme.example/mcp',
          enabled: false,
        ),
      ),
      EngineMcpRegistryEntry(
        name: 'io.github.acme/files',
        description: 'Files on this computer, through a local helper program.',
        version: '0.3.1',
        server: EngineMcpServerConfig(
          id: 'mcp_gallery_files',
          name: 'files',
          transport: 'stdio',
          command: 'npx',
          args: <String>['-y', '@acme/files-mcp@0.3.1'],
          enabled: false,
        ),
      ),
    ],
  );

  @override
  Future<String> exportProviderShareCode({
    required String providerId,
    bool includeApiKey = false,
  }) async => _shareCode;

  @override
  Future<EngineProvider> importProviderShareCode(String code) async {
    if (code.trim() != _shareCode) {
      throw StateError('diag.validation.invalid_input');
    }
    return (await listProviders()).first;
  }

  @override
  Future<List<EnginePurposeUsage>> getWalletUsageByPurpose(
    DateTime since,
  ) async => const <EnginePurposeUsage>[
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.chat,
      requests: 214,
      costMicros: 18420000,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.title,
      requests: 31,
      costMicros: 12000,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.translation,
      requests: 1,
      costMicros: 3000,
    ),
  ];

  @override
  Future<List<EngineCharacterCard>> listCharacterCards() async => _galleryCards;

  @override
  Future<List<EngineUserPersona>> listUserPersonas() async => _galleryPersonas;

  @override
  Future<List<EngineStoryEntry>> listStoryEntries({String? bookId}) async =>
      _galleryStoryEntries;

  @override
  Future<List<EngineStoryProgression>> listStoryProgressions({
    String? entryId,
  }) async => _galleryProgressions;

  @override
  Future<List<EngineStoryChapter>> listStoryChapters(String threadId) async =>
      _galleryChapters;

  @override
  Future<List<EngineStoryScene>> listStoryScenes(String chapterId) async =>
      _galleryScenes
          .where((s) => s.chapterId == chapterId)
          .toList(growable: false);

  @override
  Future<EngineStoryThreadState> loadStoryThreadState(String threadId) async =>
      _galleryStoryState;

  @override
  Future<EngineStoryThreadState> saveStoryThreadState(
    EngineStoryThreadState state,
  ) async {
    _galleryStoryState = state;
    return _galleryStoryState;
  }

  @override
  Future<List<EngineRegexRule>> listRegexRules() async => _galleryRegexRules;

  @override
  Future<EnginePromptReport> inspectStoryPrompt({
    required String threadId,
    String? activeSceneBeats,
  }) async => const EnginePromptReport(
    blocks: <EnginePromptBlock>[
      EnginePromptBlock(
        id: 'system_base',
        label: 'System prompt',
        role: 'system',
        content: 'Write grounded maritime literary fiction with crisp pacing.',
        estimatedTokens: 142,
        isStaticPrefix: true,
      ),
      EnginePromptBlock(
        id: 'char_lyra',
        label: 'Character · Lyra Vance',
        role: 'system',
        content: 'Archivist of the Sunken Library. Observant, measured, carries a brass compass.',
        estimatedTokens: 286,
        isStaticPrefix: true,
      ),
      EnginePromptBlock(
        id: 'story_memory',
        label: 'Story Memory',
        role: 'system',
        content: 'Avery and Lyra are tracing the lost harbour charts before the winter flood.',
        estimatedTokens: 164,
        isStaticPrefix: true,
      ),
      EnginePromptBlock(
        id: 'era_summaries',
        label: 'Continuity Era Summaries',
        role: 'system',
        content: 'Ch 1: Lyra and Avery recovered the brass cipher at low tide.',
        estimatedTokens: 98,
        isStaticPrefix: true,
      ),
      EnginePromptBlock(
        id: 'lore_vault',
        label: 'Lorebook · Sunken Library',
        role: 'system',
        content: 'Three submerged limestone halls beneath the eastern breakwater. [Ch 1] Outer floodgate jammed open.',
        estimatedTokens: 124,
        isStaticPrefix: false,
      ),
      EnginePromptBlock(
        id: 'author_note',
        label: "Author's Note (@D4)",
        role: 'system',
        content: 'Maintain crisp sensory atmosphere, warm maritime detail, and measured dialogue.',
        estimatedTokens: 66,
        isStaticPrefix: false,
      ),
    ],
    cacheBoundaryIndex: 4,
    totalEstimatedTokens: 880,
    staticPrefixTokens: 690,
    loreTrace: <EngineLoreTraceItem>[
      EngineLoreTraceItem(
        entryId: 'lore-vault',
        name: 'Sunken Library',
        fired: true,
        reason: 'constant',
        estimatedTokens: 124,
      ),
      EngineLoreTraceItem(
        entryId: 'lore-cipher',
        name: 'Harbour Cipher',
        fired: true,
        reason: 'keyword_match',
        estimatedTokens: 82,
      ),
      EngineLoreTraceItem(
        entryId: 'lore-lighthouse',
        name: 'North Lighthouse',
        fired: false,
        reason: 'no_keyword_match',
        estimatedTokens: 0,
      ),
    ],
    loreTokensUsed: 206,
  );
}
