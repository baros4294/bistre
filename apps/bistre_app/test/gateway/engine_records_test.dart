import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'engine_context_records decoders parse context, hooks, presets, and tasks',
    () {
      final file = EngineStorageFileEntry.fromJson({
        'rel_path': 'blobs/a.png',
        'category': 'attachment',
        'size_bytes': 2048,
        'modified_ms': 1234,
        'deletable': true,
      });
      expect(
        (file.relPath, file.sizeBytes, file.deletable),
        ('blobs/a.png', 2048, true),
      );

      final hooks = EngineWorkspaceHooksStatus.fromJson({
        'digest': 'abc',
        'approved': true,
        'hooks': [
          {'event': 'pre_tool', 'command': 'echo ok', 'tool_filter': 'shell'},
        ],
      });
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

      final dialects = EngineDialectDescriptor.listFromJson(
        jsonEncode([
          {
            'id': 'openai',
            'default_base_url': 'https://api.openai.com/v1',
            'endpoint_path': '/responses',
            'requires_api_key': true,
          },
        ]),
      );
      expect(
        (dialects.first.id, dialects.first.requiresApiKey),
        ('openai', true),
      );

      final presets = EngineProviderPreset.listFromJson(
        jsonEncode([
          {
            'name': 'Ollama',
            'dialect': 'custom_openai',
            'default_base_url': 'http://127.0.0.1:11434/v1',
            'requires_api_key': false,
            'icon_slug': 'ollama',
          },
        ]),
      );
      expect(
        (presets.first.name, presets.first.requiresApiKey),
        ('Ollama', false),
      );

      final endpoint = EngineResolvedEndpoint.fromJson({
        'chat_url': 'https://api.example.com/chat',
        'models_url': 'https://api.example.com/models',
      });
      expect(endpoint.modelsUrl, 'https://api.example.com/models');
    },
  );

  test('engine_context_records decoders parse context breakdown, request inspector, and tasks', () {
    final breakdown = EngineContextBreakdown.fromJson({
      'categories': [
        {'kind': 'messages', 'tokens': 120, 'count': 4, 'sent': true},
        {'kind': 'excluded', 'tokens': 50, 'sent': false},
      ],
      'limit_tokens': 4096,
      'reserve_tokens': 512,
      'mcp_truncated': true,
      'estimated_request_cost_micros': 1500,
      'prompt_cache_hit_pct': 60,
      'mcp': [
        {
          'server_id': 'srv1',
          'label': 'FS',
          'tools': [
            {'name': 'read', 'tokens': 40, 'deferred': false},
          ],
        },
      ],
    });
    expect(
      (
        breakdown.totalSent,
        breakdown.tokensOf('messages'),
        breakdown.countOf('messages'),
      ),
      (120, 120, 4),
    );
    expect((breakdown.mcp.first.tokens, breakdown.mcpTruncated), (40, true));

    final inspected = EngineInspectedRequest.fromJson({
      'method': 'POST',
      'url': 'https://api.example.com/v1',
      'dialect': 'openai',
      'model': 'test-chat-model',
      'headers': [
        ['content-type', 'application/json'],
      ],
      'body_json': '{}',
    });
    expect(
      (inspected.method, inspected.headers.first),
      ('POST', ('content-type', 'application/json')),
    );

    expect(UpdateDownloadProgress.formatBytes(1536), '1.5 KB');
    final task = EngineBackgroundTask.fromJson({
      'id': 't1',
      'thread_id': 'th1',
      'label': 'lint',
      'command': 'cargo clippy',
      'status': 'running',
      'started_at_ms': 10,
    });
    expect((task.id, task.isRunning), ('t1', true));
  });

  test('engine_harness_records decoders parse checkpoints, MCP, memory, cron, catalog, and summaries', () {
    final cp = EngineCheckpoint.fromJson({
      'id': 'cp1',
      'thread_id': 't1',
      'file_path': 'src/main.rs',
      'before_blake3': 'aaa',
      'after_blake3': 'bbb',
      'created_at_ms': 55,
      'pre_image_bytes': 128,
    });
    expect(
      (cp.id, cp.preHashBlake3, cp.postHashBlake3, cp.preImageBytes),
      ('cp1', 'aaa', 'bbb', 128),
    );

    final srv = EngineMcpServerConfig.fromJson({
      'id': 's1',
      'name': 'Local',
      'transport': 'stdio',
      'command': 'mcp-bin',
      'args': ['--stdio'],
      'env': {'API_TOKEN': 'secret', 'DROP_ME': ''},
      'env_secret_keys': ['DROP_ME', 'EXISTING'],
      'auth_mode': 'oauth',
    });
    final scrubbed = srv.withoutPlaintextEnv();
    expect(scrubbed.env, isEmpty);
    expect(scrubbed.envSecretKeys, <String>['API_TOKEN', 'EXISTING']);
    expect(scrubbed.toJson()['auth_mode'], 'oauth');

    final reg = EngineMcpRegistryPage.fromJson({
      'next_cursor': 'cur2',
      'entries': [
        {
          'name': 'srv',
          'description': 'desc',
          'version': '1.0.0',
          'server': {
            'id': 's2',
            'name': 'S2',
            'transport': 'http',
            'url': 'https://mcp.invalid',
          },
        },
      ],
    });
    expect(
      (reg.nextCursor, reg.entries.first.server.url),
      ('cur2', 'https://mcp.invalid'),
    );

    final disc = EngineMcpDiscoveryReport.fromJson({
      'negotiated_protocol': '2025-03-26',
      'tools': [
        {'name': 'search'},
      ],
    });
    expect(disc.negotiatedProtocol, '2025-03-26');
    expect(disc.toolNames, <String>['search']);
  });

  test('engine_harness_records decoders parse memory, cron, catalog, and summaries', () {
    final mem = EngineMemoryEntry.fromJson({
      'id': 'm1',
      'scope': 'global',
      'scope_id': 'default',
      'key': 'style',
      'content': 'concise',
      'pinned': true,
      'updated_at_ms': 99,
    });
    expect((mem.id, mem.pinned), ('m1', true));

    final skill = EngineSkillIndex.fromJson({
      'name': 'plan',
      'description': 'Plan tasks',
      'path': 'skills/plan/SKILL.md',
    });
    expect(skill.name, 'plan');

    final cron = EngineCronJob.fromJson({
      'id': 'c1',
      'name': 'Daily',
      'schedule_expr': '0 9 * * *',
      'prompt': 'Report',
      'mode': 'plan',
      'enabled': true,
    });
    expect((cron.id, cron.toJson()['mode']), ('c1', 'plan'));

    final cat = EngineModelCatalogInfo.fromJson({
      'context_window': 128000,
      'writes_images': true,
      'durations_s': [5, 10],
      'effort_levels': ['low', 'high'],
    });
    expect((cat.contextWindow, cat.hasMediaChoices), (128000, true));
    expect(cat.durationsS, <int>[5, 10]);

    final usage = EnginePurposeUsage.fromJson({
      'purpose': 'summary',
      'requests': 2,
      'cost': 500,
      'input_tokens': 30,
      'output_tokens': 20,
    });
    expect(
      (usage.purpose, usage.totalTokens),
      (EngineSpendPurpose.summary, 50),
    );

    final unread = EngineUnreadDoneEntry.fromJson({
      'thread_id': 't1',
      'latest_rev': 5,
      'last_viewed_rev': 3,
      'has_viewed_rev': true,
    });
    final summary = EngineThreadSummary.fromJson({
      'thread_id': 't1',
      'total_nodes': 6,
      'user_turns': 3,
      'assistant_turns': 3,
      'pinned_count': 1,
      'total_input_tokens': 100,
      'total_output_tokens': 50,
      'settled_cost_micros': 900,
      'history_rev': 5,
    });
    final outline = EngineTreeOutlineNode.fromJson({
      'id': 'n1',
      'parent_id': null,
      'role': 'user',
      'preview': 'Hello',
      'created_at_ms': 12,
    });
    expect(
      (unread.latestRev, summary.totalNodes, outline.preview),
      (5, 6, 'Hello'),
    );
  });

  test(
    'engine_rewind_records and engine_spend_records decode all fields cleanly',
    () {
      expect(
        EngineRewindFileAction.parse('delete'),
        EngineRewindFileAction.delete,
      );
      expect(
        EngineRewindFileAction.parse('recreate'),
        EngineRewindFileAction.recreate,
      );
      expect(
        EngineRewindFileAction.parse('other'),
        EngineRewindFileAction.restore,
      );

      expect(const EngineRewindTarget.turn('n1').toJson(), {
        'kind': 'turn',
        'node_id': 'n1',
      });
      expect(const EngineRewindTarget.checkpoint('cp1').toJson(), {
        'kind': 'checkpoint',
        'checkpoint_id': 'cp1',
      });

      final preview = EngineRewindPreview.fromJson({
        'active_run_blocking': true,
        'files': [
          {
            'file_path': 'lib/a.dart',
            'action': 'restore',
            'diff_text': '-old\n+new',
            'is_binary': false,
            'has_external_conflict': true,
          },
        ],
      });
      expect(
        (preview.activeRunBlocking, preview.files.first.hasExternalConflict),
        (true, true),
      );

      final res = EngineRewindResult.fromJson({
        'restored_files': ['lib/a.dart'],
        'conversation_rewound': true,
      });
      expect(res.restoredFiles, <String>['lib/a.dart']);
      expect(res.conversationRewound, isTrue);

      final spend = EngineWalletSpendBreakdown.fromJson({
        'total_requests': 4,
        'total_input_tokens': 1000,
        'total_output_tokens': 500,
        'total_cost': 2500,
        'by_model': [
          {
            'key': 'test-chat-model',
            'requests': 4,
            'input_tokens': 1000,
            'output_tokens': 500,
            'cost': 2500,
          },
        ],
        'by_provider': [
          {
            'key': 'openai',
            'requests': 4,
            'input_tokens': 1000,
            'output_tokens': 500,
            'cost': 2500,
          },
        ],
        'by_purpose': [
          {
            'purpose': 'chat',
            'requests': 4,
            'cost': 2500,
            'input_tokens': 1000,
            'output_tokens': 500,
          },
        ],
        'by_day': [
          {
            'day_utc': '2026-01-15',
            'requests': 4,
            'input_tokens': 1000,
            'output_tokens': 500,
            'cost': 2500,
          },
        ],
      });
      expect(
        (
          spend.totalCostMicros,
          spend.byModel.first.totalTokens,
          spend.byDay.first.dayUtc,
        ),
        (2500, 1500, '2026-01-15'),
      );
    },
  );

  test('engine_subagent_records and engine_sync_records decode nested responses cleanly', () {
    const req = EngineSubagentControlRequest(
      subRunId: 'sub1',
      action: 'inspect',
      stepRange: (1, 5),
      maxChars: 2048,
    );
    expect(req.toJson()['step_range'], <int>[1, 5]);

    final ctrl = EngineSubagentControlResult.fromJson({
      'sub_run_id': 'sub1',
      'action': 'inspect',
      'ok': true,
      'status': 'running',
      'held_by': 'user',
      'mailbox_seq': 3,
      'message': 'ok',
      'inspect': {
        'sub_run_id': 'sub1',
        'mode': 'slice',
        'total_entries': 2,
        'next_cursor': 2,
        'index_rows': [
          {
            'step': 1,
            'event_type': 'tool',
            'tool_name': 'read',
            'status': 'ok',
            'char_len': 42,
            'error_flag': false,
          },
        ],
        'entries': [
          {
            'id': 'e1',
            'step': 1,
            'role': 'assistant',
            'content': 'hi',
            'status': 'ok',
            'created_at_ms': 10,
            'truncated': false,
          },
        ],
      },
    });
    expect(
      (
        ctrl.ok,
        ctrl.inspect?.entries.first.id,
        ctrl.inspect?.indexRows.first.toolName,
      ),
      (true, 'e1', 'read'),
    );

    final wt = EngineWorktreeConflictResult.fromJson({
      'sub_run_id': 'sub1',
      'status': 'applied',
      'applied': true,
      'discarded': false,
      'message': 'clean',
    });
    final skillState = EngineSkillStateEntry.fromJson({
      'slug': 'plan',
      'name': 'Plan',
      'description': 'd',
      'source': 'workspace',
      'enabled_global': true,
      'enabled_thread': false,
      'effective_enabled': false,
      'loaded': true,
      'not_sent': false,
      'read_only': true,
      'disable_model_invocation': false,
    });
    expect(
      (wt.applied, skillState.effectiveEnabled, skillState.enabledThread),
      (true, false, false),
    );
  });

  test('engine_sync_records decoders parse sync config, test, push, and pull responses', () {
    final cfg = EngineSyncConfig.fromJson({
      'backend': 'webdav',
      'endpoint': 'https://dav.invalid',
      'remote_prefix': 'bistre',
      'has_credentials': true,
      'last_synced_revision': 7,
    });
    const input = EngineSyncConfigInput(
      backend: 's3',
      endpoint: 'https://s3.invalid',
      remotePrefix: 'p',
      username: 'u',
      bucket: 'b',
      region: 'us-east-1',
      includeProviders: false,
      rememberPassphrase: true,
    );
    expect(
      (cfg.backend, cfg.lastSyncedRevision, input.toJson()['bucket']),
      ('webdav', 7, 'b'),
    );

    final manifestJson = <String, Object?>{
      'format_version': 1,
      'revision': 8,
      'device_id': 'dev1',
      'timestamp_ms': 999,
      'schema_version': 18,
      'snapshot_object': 'snap.enc',
      'content_hash': 'h1',
      'ciphertext_bytes': 4096,
      'includes_providers': false,
    };
    final testRes = EngineSyncTestResult.fromJson({
      'reachable': true,
      'has_remote_snapshot': true,
      'remote_manifest': manifestJson,
    });
    final pushRes = EngineSyncPushResult.fromJson({
      'status': 'conflict',
      'remote_manifest': manifestJson,
    });
    final pullRes = EngineSyncPullResult.fromJson({
      'manifest': manifestJson,
      'restore': {
        'safety_backup_path': '/tmp/safe.db',
        'schema_version': 18,
        'thread_count': 2,
        'node_count': 10,
      },
    });
    expect(
      (testRes.reachable, pushRes.isConflict, pullRes.restore.nodeCount),
      (true, true, 10),
    );
  });

  test('engine_thread_records decoders parse threads, projects, nodes, runs, steering, and power', () {
    final thread = EngineThread.fromJson({
      'id': 't1',
      'workspace_id': 'w1',
      'title': 'Chat',
      'mode': 'act',
      'is_pinned': true,
      'model_id_override': 'test-chat-model',
      'created_at_ms': 1,
      'updated_at_ms': 2,
    });
    expect(
      (thread.id, thread.isPinned, thread.hasAnyOverride),
      ('t1', true, true),
    );

    final project = EngineProject.fromJson({
      'id': 'p1',
      'name': 'Core',
      'folder_path': '/repo',
      'instructions': 'be concise',
      'created_at_ms': 5,
    });
    expect((project.id, project.toJson()['name']), ('p1', 'Core'));

    final node = EngineNode.fromJson({
      'id': 'n1',
      'thread_id': 't1',
      'role': 'assistant',
      'content': 'hello',
      'created_at_ms': 10,
      'interrupted': true,
      'attachments': [
        {
          'name': 'a.txt',
          'mime_type': 'text/plain',
          'size_bytes': 12,
          'blob_rel_path': 'blobs/a.txt',
        },
      ],
    });
    expect((node.isIncomplete, node.attachments.first.sizeBytes), (true, 12));

    final hit = EngineSearchHit.fromJson({
      'node_id': 'n1',
      'thread_id': 't1',
      'thread_title': 'Chat',
      'role': 'user',
      'snippet': '[hello]',
      'created_at_ms': 10,
    });
    final run = EngineAgentRun.fromJson({
      'id': 'r1',
      'thread_id': 't1',
      'parent_run_id': 'r0',
      'mode': 'act',
      'status': 'waiting_approval',
      'step_index': 2,
      'max_steps': 8,
      'last_heartbeat_ms': 100,
      'cost_micros': 50,
      'created_at_ms': 1,
      'updated_at_ms': 2,
    });
    final steer = EngineSteeringMessage.fromJson({
      'id': 'st1',
      'thread_id': 't1',
      'content': 'check tests',
      'status': 'pending',
      'created_at_ms': 20,
    });
    final power = EnginePowerGuardStatus.fromJson({
      'platform': 'linux',
      'keep_awake_active': true,
      'daemon_connected': true,
      'on_ac_power': true,
      'active_run_count': 1,
    });
    expect(
      (
        hit.snippet,
        run.isActive,
        run.isSubagent,
        steer.status,
        power.activeRunCount,
      ),
      ('[hello]', true, true, 'pending', 1),
    );
  });
}
