import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';
import 'test_helpers.dart';

const String kPrefsThinking = 'Plan the answer first';
const String kPrefsCode = 'final area = side * side;';
const String kTinyPngB64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
const MethodChannel kDesktopHostChannel = MethodChannel('bistre/desktop_host');

Finder switchByLabel(String label) => find.byWidgetPredicate(
  (w) => w is BistreSwitch && w.semanticsLabel == label,
);

Future<void> tapScrolled(WidgetTester tester, Finder finder) async {
  await scrollSettingsTo(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
}

Future<void> pickDropdownOption(
  WidgetTester tester,
  Finder dropdown,
  String label,
) async {
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  await tester.tap(dropdown);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  await tester.tap(
    find.descendant(
      of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
      matching: find.text(label),
    ),
  );
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
}

Map<String, Object?> decodeSharePayload(String code) => jsonDecode(
  utf8.decode(
    base64Url.decode(
      base64Url.normalize(code.substring('ai-provider:v1:'.length)),
    ),
  ),
) as Map<String, Object?>;

RecordingStubGateway wireShareCodeGateway({bool seedConnectedOpenAi = true}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: seedConnectedOpenAi);
  gw
    ..on<String>('exportProviderShareCode', (c) {
      final p = gw.providers.firstWhere((x) => x.id == c.named['providerId']);
      final map = <String, Object?>{
        'name': p.name,
        'dialect': p.dialect,
        'baseUrl': p.baseUrl,
        'defaultModel': p.defaultModel,
        'iconSlug': p.iconSlug,
        if (c.named['includeApiKey'] == true && p.hasApiKey)
          'apiKey': 'sk-test-primary-key',
      };
      return 'ai-provider:v1:${base64Url.encode(utf8.encode(jsonEncode(map)))}';
    })
    ..on<EngineProvider>('importProviderShareCode', (c) {
      final code = c.arg(0)! as String;
      if (!code.startsWith('ai-provider:v1:')) {
        throw const FormatException('diag.provider.share_code_invalid');
      }
      final m = decodeSharePayload(code);
      final key = m['apiKey'] as String?;
      final ts = ++gw.clock;
      final p = EngineProvider(
        id: 'imported_${gw.providers.length + 1}',
        name: m['name']! as String,
        dialect: m['dialect']! as String,
        baseUrl: m['baseUrl']! as String,
        defaultModel: m['defaultModel'] as String? ?? '',
        keyHint: (key != null && key.isNotEmpty) ? '••••key' : '',
        hasApiKey: key != null && key.isNotEmpty,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        iconSlug: m['iconSlug'] as String? ?? 'server',
        createdAtMs: ts,
        updatedAtMs: ts,
      );
      gw.providers.add(p);
      return p;
    });
  return gw;
}

bool _mathFontLoaded = false;

Future<ShellHarness> pumpRichPrefsChat(
  WidgetTester tester,
  UiDisplayPrefs prefs, {
  ShellLayout layout = ShellLayout.desktop,
  String locale = 'en',
  ShellHarness? previous,
}) async {
  if (previous != null) await previous.dispose();
  await tester.pumpWidget(const SizedBox());
  if (!_mathFontLoaded) {
    await tester.runAsync(() async {
      await MathFontGate.ensureLoaded(
        source: Future<ByteData>.value(
          ByteData.sublistView(
            File('assets/fonts/noto-sans-math-regular.ttf').readAsBytesSync(),
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
    });
    _mathFontLoaded = true;
    await tester.pump();
  }
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final th = gw.seedThread(title: 'Squares', updatedAtMs: 2000);
  final u = gw.seedNode(
    threadId: th.id,
    role: 'user',
    content: 'What is **side** squared?',
  );
  final call = gw.seedNode(
    threadId: th.id,
    parentId: u.id,
    role: 'assistant',
    content: '',
    meta: const {
      'tool_calls': [
        {
          'call_id': 'c1',
          'name': 'read',
          'arguments_json': '{"path":"formula.txt"}',
        },
      ],
    },
  );
  final res = gw.seedNode(
    threadId: th.id,
    parentId: call.id,
    role: 'tool',
    content: 'area = x^2',
    meta: const {
      'tool_result': {'call_id': 'c1', 'name': 'read'},
      'risk_tier': 'tier0_read_only',
      'duration_ms': 120,
    },
  );
  gw.seedNode(
    threadId: th.id,
    parentId: res.id,
    role: 'assistant',
    content: 'The area is \$x^2\$.\n\n```dart\n$kPrefsCode\n```',
    meta: const {
      'model_id': kTestChatModel,
      'provider_name': 'OpenAI',
      'thinking_text': kPrefsThinking,
    },
  );
  final shell = await ShellHarness.pump(
    tester,
    gateway: gw,
    layout: layout,
    locale: locale,
    settle: false,
  );
  await shell.controller.saveUiPrefs(prefs, quiet: true);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  return shell;
}

List<String> mockQuickEntryHost(WidgetTester tester, {bool registers = true}) {
  final combos = <String>[];
  mockHostChannel(tester, (call) {
    if (call.method != 'setQuickEntryHotkey') return null;
    combos.add((call.arguments as Map<Object?, Object?>)['combo']! as String);
    return registers;
  });
  return combos;
}

Future<void> recordQuickEntry(
  WidgetTester tester,
  ShellHarness shell,
  List<LogicalKeyboardKey> mods,
  LogicalKeyboardKey key,
) async {
  final row = find.text(shell.t(L10nKey.shortcutsQuickEntry));
  await scrollSettingsTo(tester, row);
  await tester.tap(row);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
  for (final m in mods) {
    await tester.sendKeyDownEvent(m);
  }
  await tester.sendKeyEvent(key);
  for (final m in mods.reversed) {
    await tester.sendKeyUpEvent(m);
  }
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
}

EngineMcpRegistryEntry makeMcpEntry(String name) => EngineMcpRegistryEntry(
  name: 'io.github.acme/$name',
  description: 'The $name server.',
  version: '1.0.0',
  server: EngineMcpServerConfig(
    id: 'mcp_$name',
    name: name,
    transport: 'http',
    url: 'https://$name.acme.example/mcp',
    enabled: false,
  ),
);

EngineUpdateCheck makeOtaCheck(
  String cur,
  String latest, {
  bool available = true,
}) => EngineUpdateCheck(
  currentVersion: cur,
  latestVersion: latest,
  updateAvailable: available,
  track: 'track_b',
  ownershipMode: 'self_managed',
  signatureVerified: true,
  activeRunsBlocking: false,
  releaseNotes: available ? 'Update ready.' : '',
  downloadUrl: 'https://example.invalid/bistre-$latest.zip',
  sha256Hex: 'deadbeef',
  downloadSizeBytes: 10 * 1024 * 1024,
  checkedAtMs: 1700000000000,
);

(RecordingStubGateway, List<EngineProject>) seedProjectGateway({
  String folderPath = '',
  bool withHook = false,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final projects = <EngineProject>[
    EngineProject(id: 'p1', name: 'Novel', folderPath: folderPath),
  ];
  var hookApproved = false;
  final draft = gw.seedThread(title: 'Draft chapter', updatedAtMs: 1000);
  gw.seedThread(title: 'Loose', updatedAtMs: 2000);
  gw.threads[0] = draft.withWorkspace('p1');
  gw
    ..on<List<EngineProject>>(
      'listProjects',
      (_) => List<EngineProject>.unmodifiable(projects),
    )
    ..on<EngineProject>('saveProject', (c) {
      final p = c.arg(0)! as EngineProject;
      final saved = p.id.isEmpty
          ? EngineProject(
              id: 'p-${projects.length + 1}',
              name: p.name,
              folderPath: p.folderPath,
              instructions: p.instructions,
            )
          : p;
      final i = projects.indexWhere((x) => x.id == saved.id);
      if (i >= 0) {
        projects[i] = saved;
      } else {
        projects.add(saved);
      }
      return saved;
    })
    ..on<void>('deleteProject', (c) {
      final id = c.arg(0)! as String;
      projects.removeWhere((p) => p.id == id);
      for (var i = 0; i < gw.threads.length; i++) {
        if (gw.threads[i].workspaceId == id) {
          gw.threads[i] = gw.threads[i].withWorkspace('ws-default');
        }
      }
    })
    ..on<void>('moveThreadToProject', (c) {
      final tid = c.arg(0)! as String;
      final pid = c.arg(1) as String?;
      final i = gw.threads.indexWhere((t) => t.id == tid);
      if (i >= 0) {
        gw.threads[i] = gw.threads[i].withWorkspace(pid ?? 'ws-default');
      }
    });
  if (withHook) {
    gw
      ..on<EngineWorkspaceHooksStatus?>(
        'workspaceHooksStatus',
        (_) => EngineWorkspaceHooksStatus(
          hooks: const [
            EngineWorkspaceHook(event: 'pre_tool_use', command: 'lint.sh'),
          ],
          digest: 'd1',
          approved: hookApproved,
        ),
      )
      ..on<void>('approveWorkspaceHooks', (_) => hookApproved = true);
  }
  return (gw, projects);
}

EngineChatFile makeChatFile(String name, {required bool fromUser}) =>
    EngineChatFile(
      nodeId: 'node-1',
      fromUser: fromUser,
      name: name,
      mimeType: 'image/png',
      sizeBytes: 2048,
      blobRelPath: 'attachments/$name',
      createdAtMs: 1,
    );

/// Wires library action stubs (skills, draft, assistant, MCP token, wipe) on a 1-turn trip gateway.
(RecordingStubGateway, Set<String>) wireLibraryActionGateway() {
  final skills = <EngineSkillIndex>[];
  final mcpTokens = <String>{};
  var wipePending = false;
  final gw = seedTripGateway();
  gw
    ..on<List<EngineSkillIndex>>('listAppSkills', (_) => List.of(skills))
    ..on<EngineSkillIndex>('saveReplyAsSkill', (c) {
      final s = EngineSkillIndex(
        name: 'saved',
        description: 'from reply',
        path: 'skills/${c.named['nodeId']}.md',
      );
      skills.add(s);
      return s;
    })
    ..on<String>('draftNextMessage', (_) => 'And after Porto?')
    ..on<EngineAssistant>('createAssistant', (c) {
      final a = EngineAssistant(
        id: 'asst-${gw.assistants.length + 1}',
        name: c.named['name']! as String,
        roleSubtitle: c.named['roleSubtitle']! as String,
        systemPrompt: c.named['systemPrompt']! as String,
        defaultMode: c.named['defaultMode']! as String,
        badgeCode: c.named['badgeCode']! as String,
        isBuiltin: false,
        createdAtMs: ++gw.clock,
      );
      gw.assistants.add(a);
      return a;
    })
    ..on<void>('setMcpToken', (c) {
      final id = c.named['serverId']! as String;
      if ((c.named['token']! as String).isEmpty) {
        mcpTokens.remove(id);
      } else {
        mcpTokens.add(id);
      }
    })
    ..on<bool>('hasMcpToken', (c) => mcpTokens.contains(c.arg(0)))
    ..on<void>('requestDataWipe', (_) => wipePending = true)
    ..on<bool>('cancelDataWipe', (_) {
      wipePending = false;
      return true;
    })
    ..on<bool>('dataWipePending', (_) => wipePending);
  return (gw, mcpTokens);
}

/// Sends a chord of modifier keys + [key] and settles.
Future<void> sendKeyChord(
  WidgetTester t,
  List<LogicalKeyboardKey> mods,
  LogicalKeyboardKey key,
) async {
  for (final m in mods) {
    await t.sendKeyDownEvent(m);
  }
  await t.sendKeyEvent(key);
  for (final m in mods.reversed) {
    await t.sendKeyUpEvent(m);
  }
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

/// Triggers the Windows desktop host `onQuickEntry` callback and settles.
Future<void> triggerQuickEntryHost(WidgetTester t) async {
  await t.binding.defaultBinaryMessenger.handlePlatformMessage(
    kDesktopHostChannel.name,
    const StandardMethodCodec().encodeMethodCall(
      const MethodCall('onQuickEntry'),
    ),
    (_) {},
  );
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

/// Computes the rightmost painted [DecoratedBox] x-coordinate inside [row].
double trailingKeycapRightEdge(WidgetTester t, Finder row, Rect rowBox) {
  var maxR = 0.0;
  for (final e
      in find
          .descendant(of: row, matching: find.byType(DecoratedBox))
          .evaluate()) {
    final b = e.renderObject;
    if (b is RenderBox && b.hasSize) {
      final x = b.localToGlobal(Offset(b.size.width, 0)).dx;
      if (x < rowBox.right && x > maxR) maxR = x;
    }
  }
  return maxR;
}

/// Returns the painted horizontal center of the [BistreSlider] thumb.
double sliderThumbCenterX(WidgetTester t, Finder slider) {
  final painter =
      t
              .widget<CustomPaint>(
                find.descendant(
                  of: slider,
                  matching: find.byWidgetPredicate(
                    (x) => x is CustomPaint && x.painter is BistreSliderPainter,
                  ),
                ),
              )
              .painter!
          as BistreSliderPainter;
  final tr = t.getRect(slider);
  return tr.left + painter.thumbCenterXForWidth(tr.width);
}

/// Arms a two-press trigger, disarms on Escape, then re-arms and confirms.
/// Returns `(armedAfterFirstTap, armedAfterEscape)` for caller assertions.
Future<(bool, bool)> exerciseEscapeAndConfirm(
  WidgetTester t,
  Finder initial,
  Finder armed,
  VoidCallback onFirstTap,
) async {
  await t.tap(initial);
  await t.pumpAndSettle();
  onFirstTap();
  final armedAfterFirst = armed.evaluate().length == 1;
  await t.sendKeyEvent(LogicalKeyboardKey.escape);
  await t.pumpAndSettle();
  final armedAfterEscape = armed.evaluate().isNotEmpty;
  await t.tap(initial);
  await t.pumpAndSettle();
  await t.tap(armed);
  await t.pumpAndSettle();
  return (armedAfterFirst, armedAfterEscape);
}
