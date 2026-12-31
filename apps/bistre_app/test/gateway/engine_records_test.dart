import 'dart:convert';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/engine_event_decoder.dart';
import 'package:bistre_app/bridge/record_bin.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_context.dart' show kTestChatModel;
import '../support/gallery_gateway.dart';
import '../support/recording_stub_gateway.dart';

class _BinWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void u8(int v) => _b.addByte(v & 0xff);
  void boolVal(bool v) => u8(v ? 1 : 0);

  void u32(int v) {
    final bd = ByteData(4)..setUint32(0, v, Endian.little);
    _b.add(bd.buffer.asUint8List());
  }

  void i64(int v) {
    final bd = ByteData(8)..setInt64(0, v, Endian.little);
    _b.add(bd.buffer.asUint8List());
  }

  void u64(int v) {
    final bd = ByteData(8)..setUint64(0, v, Endian.little);
    _b.add(bd.buffer.asUint8List());
  }

  void str(String s) {
    final bytes = utf8.encode(s);
    u32(bytes.length);
    _b.add(bytes);
  }

  void optStr(String? s) {
    if (s == null) {
      u8(0);
    } else {
      u8(1);
      str(s);
    }
  }

  void optU32(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      u32(v);
    }
  }

  void optI64(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      i64(v);
    }
  }

  void optU64(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      u64(v);
    }
  }

  void optBool(bool? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      boolVal(v);
    }
  }

  void strings(List<String> xs) {
    u32(xs.length);
    for (final x in xs) {
      str(x);
    }
  }

  Uint8List takeBytes() => _b.takeBytes();
}

void main() {
  test(
    'binary decoders parse storage files, hooks, dialects, presets, endpoints',
    () {
      final wFiles = _BinWriter()
        ..u32(7)
        ..str('bistre.sqlite')
        ..str('database')
        ..u64(4096)
        ..i64(1000)
        ..boolVal(false)
        ..str('attachments/a.png')
        ..str('attachments')
        ..u64(2048)
        ..i64(1234)
        ..boolVal(true)
        ..str('media/b.jpg')
        ..str('media')
        ..u64(512)
        ..i64(1235)
        ..boolVal(true)
        ..str('updates/v2.pkg')
        ..str('updates')
        ..u64(8192)
        ..i64(1236)
        ..boolVal(true)
        ..str('cache/idx.json')
        ..str('cache')
        ..u64(256)
        ..i64(1237)
        ..boolVal(true)
        ..str('notes/a.txt')
        ..str('other')
        ..u64(128)
        ..i64(1238)
        ..boolVal(true)
        ..str('future/x.bin')
        ..str('future_category')
        ..u64(64)
        ..i64(1239)
        ..boolVal(true);
      final files = decodeStorageFilesBin(wFiles.takeBytes());
      expect(
        (files[1].relPath, files[1].sizeBytes, files[1].deletable),
        ('attachments/a.png', 2048, true),
      );
      expect(
        files.map((f) => f.category).toList(),
        const <EngineStorageFileCategory>[
          EngineStorageFileCategory.database,
          EngineStorageFileCategory.attachments,
          EngineStorageFileCategory.media,
          EngineStorageFileCategory.updates,
          EngineStorageFileCategory.cache,
          EngineStorageFileCategory.other,
          EngineStorageFileCategory.other,
        ],
      );

      final wHooks = _BinWriter()
        ..u8(1)
        ..u32(1)
        ..str('pre_tool_use')
        ..str('echo ok')
        ..optStr('shell')
        ..u64(30)
        ..str('abc')
        ..boolVal(true);
      final hooks = decodeOptWorkspaceHooksStatusBin(wHooks.takeBytes())!;
      expect(
        (hooks.digest, hooks.approved, hooks.hooks.first.toolFilter),
        ('abc', true, 'shell'),
      );

      const src = EngineGroundingSource(
        nodeId: 'n1',
        url: 'https://docs.example.com/guide',
        title: 'Guide',
      );
      expect(src.host, 'docs.example.com');

      final wDialects = _BinWriter()
        ..u32(1)
        ..str('openai')
        ..str('https://api.openai.com/v1')
        ..str('/responses')
        ..boolVal(true);
      final dialects = decodeDialectDescriptorsBin(wDialects.takeBytes());
      expect(
        (dialects.first.id, dialects.first.requiresApiKey),
        ('openai', true),
      );

      final wPresets = _BinWriter()
        ..u32(1)
        ..str('Ollama')
        ..str('custom_openai')
        ..str('http://127.0.0.1:11434/v1')
        ..boolVal(false)
        ..str('ollama');
      final presets = decodeProviderPresetsBin(wPresets.takeBytes());
      expect(
        (presets.first.name, presets.first.requiresApiKey),
        ('Ollama', false),
      );

      final wEndpoint = _BinWriter()
        ..str('https://api.example.com/chat')
        ..str('https://api.example.com/models');
      final endpoint = decodeResolvedEndpointBin(wEndpoint.takeBytes());
      expect(endpoint.modelsUrl, 'https://api.example.com/models');
    },
  );

  test(
    'binary decoders parse context breakdown, request inspector, search hits',
    () {
      final wBreakdown = _BinWriter()
        ..u32(2)
        ..str('messages')
        ..u64(120)
        ..optU32(4)
        ..boolVal(true)
        ..str('excluded')
        ..u64(50)
        ..optU32(null)
        ..boolVal(false)
        ..optU64(4096)
        ..u32(1)
        ..str('srv1')
        ..str('FS')
        ..u32(1)
        ..str('read')
        ..u64(40)
        ..boolVal(false)
        ..boolVal(false)
        ..boolVal(true)
        ..optI64(1500)
        ..optU32(60)
        ..boolVal(true);
      final breakdown = decodeContextBreakdownBin(wBreakdown.takeBytes());
      expect(
        (
          breakdown.totalSent,
          breakdown.tokensOf('messages'),
          breakdown.countOf('messages'),
        ),
        (120, 120, 4),
      );
      expect((breakdown.mcp.first.tokens, breakdown.mcpTruncated), (40, true));

      final wInspected = _BinWriter()
        ..str('POST')
        ..str('https://api.example.com/v1')
        ..str('openai')
        ..str('test-chat-model')
        ..u32(1)
        ..str('content-type')
        ..str('application/json')
        ..str('{}');
      final inspected = decodeInspectedRequestBin(wInspected.takeBytes());
      expect(
        (inspected.method, inspected.headers.first.$1),
        ('POST', 'content-type'),
      );

      final wSearch = _BinWriter()
        ..u32(1)
        ..str('n1')
        ..str('t1')
        ..str('Title')
        ..str('w1')
        ..str('user')
        ..str('hello world')
        ..u32(1)
        ..u32(0)
        ..u32(5)
        ..i64(999);
      final hits = decodeSearchHitsBin(wSearch.takeBytes());
      expect(hits.first.highlightRanges, [(start: 0, end: 5)]);
    },
  );

  test(
    'binary decoders parse harness, rewind, subagent, power, restore records',
    () {
      final cfg = EngineMcpServerConfig.fromWireMap({
        'id': 's1',
        'name': 'GitHub',
        'transport': 'http',
        'url': 'https://mcp.example.com',
        'env': {'TOKEN': 'secret'},
      });
      expect(cfg.withoutPlaintextEnv().envSecretKeys, ['TOKEN']);

      final wPower = _BinWriter()
        ..str('linux')
        ..boolVal(true)
        ..boolVal(false)
        ..boolVal(true)
        ..boolVal(true)
        ..str('active_run')
        ..boolVal(false)
        ..boolVal(false)
        ..u32(2);
      final power = decodePowerGuardStatusBin(wPower.takeBytes());
      expect(
        (power.platform, power.keepAwakeActive, power.activeRunCount),
        ('linux', true, 2),
      );

      final wRestore = _BinWriter()
        ..str('/tmp/backup.db')
        ..u32(12)
        ..u64(4)
        ..u64(40)
        ..u32(2)
        ..u32(1);
      final restore = decodeRestoreDatabaseResultBin(wRestore.takeBytes());
      expect((restore.schemaVersion, restore.threadCount), (12, 4));

      expect(const EngineRewindTarget.checkpoint('cp1').toWireMap(), {
        'kind': 'checkpoint',
        'checkpoint_id': 'cp1',
      });
      expect(
        const EngineSubagentControlRequest(
          subRunId: 'sub1',
          action: 'pause',
        ).toWireMap()['action'],
        'pause',
      );
    },
  );

  test('binary event decoder decodes extended event opcodes 11..22', () {
    final wApproval = _BinWriter()
      ..u8(1)
      ..u8(11)
      ..optU64(null)
      ..optU64(null)
      ..str('t1')
      ..str('r1')
      ..str('c1')
      ..str('shell')
      ..str('{"cmd":"ls"}')
      ..u8(2)
      ..optStr('ls');
    final ev = decodeEngineEventBin(wApproval.takeBytes());
    expect(ev, isA<ToolApprovalRequestedEvent>());
    final approval = ev as ToolApprovalRequestedEvent;
    expect(
      (approval.toolName, approval.riskTier, approval.allowlistPrefix),
      ('shell', 'tier2_external_side_effect', 'ls'),
    );

    final wPowerEv = _BinWriter()
      ..u8(1)
      ..u8(22)
      ..optU64(null)
      ..optU64(null);
    final powerEv = decodeEngineEventBin(wPowerEv.takeBytes());
    expect(powerEv, isA<PowerStatusChangedEvent>());
    expect((powerEv as PowerStatusChangedEvent).payloadJson, '{}');
  });

  test('WalletSpendBreakdown decodes Rust wire shape cleanly', () {
    expect(WalletSpendBreakdown.empty.isEmpty, isTrue);
    final breakdown = WalletSpendBreakdown.fromWireMap(<String, Object?>{
      'total_requests': 5,
      'total_input_tokens': 1200,
      'total_output_tokens': 300,
      'total_cost': 4200,
      'by_model': <Object?>[
        <String, Object?>{
          'key': kTestChatModel,
          'requests': 5,
          'input_tokens': 1200,
          'output_tokens': 300,
          'cost': 4200,
        },
      ],
      'by_provider': <Object?>[
        <String, Object?>{
          'key': 'openai',
          'requests': 5,
          'input_tokens': 1200,
          'output_tokens': 300,
          'cost': 4200,
        },
      ],
      'by_purpose': <Object?>[
        <String, Object?>{
          'purpose': 'chat',
          'requests': 5,
          'input_tokens': 1200,
          'output_tokens': 300,
          'cost': 4200,
        },
      ],
      'by_day': <Object?>[
        <String, Object?>{
          'day_utc': '2026-03-14',
          'requests': 5,
          'input_tokens': 1200,
          'output_tokens': 300,
          'cost': 4200,
        },
      ],
    });
    expect(breakdown.isEmpty, isFalse);
    expect(
      (
        breakdown.totalRequests,
        breakdown.totalInputTokens,
        breakdown.totalOutputTokens,
        breakdown.totalCostMicros,
      ),
      (5, 1200, 300, 4200),
    );
    expect(breakdown.byModel.single.key, kTestChatModel);
    expect(breakdown.byProvider.single.key, 'openai');
    expect(breakdown.byPurpose.single.key, 'chat');
    expect(
      (breakdown.byDay.single.dayUtc, breakdown.byDay.single.costMicros),
      ('2026-03-14', 4200),
    );
  });

  test(
    'FolioController exposes wallet breakdown, export, and resetVault',
    () async {
      final gallery = GalleryGateway(connected: true);
      final galleryCtrl = FolioController(
        gateway: gallery,
        defaultThreadTitle: 'New chat',
      );
      addTearDown(galleryCtrl.dispose);
      final spend = await galleryCtrl.walletSpendBreakdown(sinceUnixMs: 0);
      expect(spend.totalRequests, 48);
      expect(spend.byModel.first.key, kTestChatModel);
      final purpose = await galleryCtrl.walletUsageByPurpose(sinceUnixMs: 0);
      expect(purpose.first.key, 'chat');
      final csv = await galleryCtrl.exportWalletLedger(
        sinceUnixMs: 0,
        format: 'csv',
      );
      expect(csv, startsWith('id,created_at_ms,day_utc,'));

      final stub = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: stub,
        defaultThreadTitle: 'New chat',
      );
      addTearDown(ctrl.dispose);
      final revBefore = ctrl.catalog.providerKeysRevision;
      expect(await ctrl.resetVault(), isTrue);
      expect(ctrl.catalog.providerKeysRevision, revBefore + 1);
      expect(ctrl.providers.every((p) => !p.hasApiKey), isTrue);
      expect(ctrl.toastKey, L10nKey.settingsVaultResetDone);
    },
  );
}
