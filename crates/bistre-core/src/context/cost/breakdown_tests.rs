use std::time::Instant;

use bistre_protocol::{MoneyMicros, NodeRole, ProviderDialect, ThreadMode, ThreadPatch};
use bistre_storage::StorageHandle;
use serde_json::json;

use super::*;
use crate::mcp::{McpDiscoveredTool, McpServerConfig};
use crate::registry::{CatalogEntry, ModelRates};

fn make_mcp_server(id: &str, name: &str) -> McpServerConfig {
    McpServerConfig {
        id: id.to_owned(),
        name: name.to_owned(),
        transport: "stdio".to_owned(),
        command: "true".to_owned(),
        args: Vec::new(),
        url: String::new(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    }
}

fn seed_mcp_tools(
    storage: &StorageHandle,
    server: &McpServerConfig,
    count: usize,
) -> Result<(), Box<dyn std::error::Error>> {
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&vec![server.clone()])?,
    )?;
    let tools: Vec<McpDiscoveredTool> = (0..count)
        .map(|idx| McpDiscoveredTool {
            server_id: server.id.clone(),
            name: format!("tool_{idx:02}"),
            description: format!("Synthetic tool description #{idx}"),
            input_schema: json!({
                "type": "object",
                "properties": { "query": { "type": "string" } }
            }),
            cache_ttl_ms: None,
            cache_private: false,
        })
        .collect();
    storage.set_kv_meta(
        format!("mcp.tools_cache:{}", server.id),
        serde_json::to_string(&tools)?,
    )?;
    Ok(())
}

/// The tool rows add up to exactly what a run counts for the same catalog.
#[test]
fn tool_rows_sum_to_the_tokens_a_run_sends() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("b.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        ws.to_string_lossy().into_owned(),
    )?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let b = branch_context_breakdown(&storage, None, &thread.id, &user.id, "", &|_| None)?;
    let tools =
        b.tokens_of(ContextCategoryKind::BuiltInTools) + b.tokens_of(ContextCategoryKind::McpTools);
    assert!(tools > 0, "a bound workspace exposes the file tools");
    assert_eq!(
        tools,
        crate::agent_tools::resolve_active_tool_catalog(&storage, None, ThreadMode::Act)?
            .schema_tokens(None)
    );
    assert_eq!(b.reserve_tokens, 0, "no window known, nothing reserved");
    assert_eq!(b.estimated_request_cost_micros, None);
    Ok(())
}

fn publish_test_model(engine: &crate::InProcessEngine, input_per_mtok: i64, context_tokens: u32) {
    engine.pricing.publish(vec![CatalogEntry {
        namespace: None,
        id: "test-chat-model".to_owned(),
        rates: ModelRates {
            input_per_mtok,
            context_tokens: Some(context_tokens),
            ..ModelRates::default()
        },
        extras: crate::registry::ModelExtras::default(),
    }]);
}

/// Cached (`InProcessEngine::context_breakdown`) and uncached (`branch_context_breakdown`)
/// outputs stay identical for empty, whitespace, and non-empty drafts, including `Draft`
/// placement immediately before `DeferredMcpTools`.
#[tokio::test]
async fn cached_and_uncached_breakdowns_match_across_draft_states()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let provider = engine.storage.create_provider(
        "TestProvider",
        ProviderDialect::OpenAi,
        "https://api.example.test/v1",
        "test-chat-model",
        "",
        "",
    )?;
    publish_test_model(&engine, 2_000_000, 128_000);
    let srv = make_mcp_server("srv-alpha", "Alpha");
    seed_mcp_tools(&engine.storage, &srv, 8)?;
    engine.storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        json!({ "mcp_tool:srv-alpha:tool_07": "off" }).to_string(),
    )?;
    let thread = engine
        .storage
        .create_thread(None, "DraftParity", ThreadMode::Act, None, None)?;
    engine.storage.update_thread(
        thread.id.clone(),
        ThreadPatch {
            provider_id_override: Some(Some(provider.id)),
            model_id_override: Some(Some("test-chat-model".to_owned())),
            ..ThreadPatch::default()
        },
    )?;
    let user = engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hello context breakdown".to_owned(),
        None,
    )?;

    let prices = engine.pricing.snapshot();
    let rates_for = |m: &str| prices.lookup(&crate::registry::CatalogScope::ANY, m);
    for draft in ["", "   \n\t ", "explain how caching avoids recomputation"] {
        let cached = engine
            .context_breakdown(thread.id.clone(), user.id.clone(), draft.to_owned())
            .await?;
        let uncached = branch_context_breakdown(
            &engine.storage,
            Some(dir.path()),
            &thread.id,
            &user.id,
            draft,
            &rates_for,
        )?;
        assert_eq!(cached, uncached);
        let kinds: Vec<ContextCategoryKind> = cached.categories.iter().map(|c| c.kind).collect();
        if draft.trim().is_empty() {
            assert!(!kinds.contains(&ContextCategoryKind::Draft));
        } else {
            let draft_idx = kinds.iter().position(|&k| k == ContextCategoryKind::Draft);
            let deferred_idx = kinds
                .iter()
                .position(|&k| k == ContextCategoryKind::DeferredMcpTools);
            assert!(draft_idx.is_some());
            assert_eq!(deferred_idx, draft_idx.map(|i| i + 1));
        }
    }
    let disabled_present = engine
        .context_breakdown(thread.id.clone(), user.id.clone(), String::new())
        .await?
        .mcp
        .iter()
        .flat_map(|s| &s.tools)
        .any(|t| t.name == "tool_07" && t.disabled && t.tokens == 0);
    assert!(disabled_present);
    Ok(())
}

fn seed_test_thread(
    storage: &StorageHandle,
    title: &str,
    provider_id: Option<String>,
    first_prompt: &str,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, title, ThreadMode::Act, None, None)?;
    storage.update_thread(
        thread.id.clone(),
        ThreadPatch {
            provider_id_override: provider_id.map(Some),
            model_id_override: Some(Some("test-chat-model".to_owned())),
            ..ThreadPatch::default()
        },
    )?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        first_prompt.to_owned(),
        None,
    )?;
    Ok((thread.id, user.id))
}

/// `save_draft` keeps `non_draft_revision` unchanged (cache hit), while settings, MCP,
/// branch node, and pricing updates invalidate the cache.
#[tokio::test]
async fn cache_invalidates_on_mutations_but_not_draft_saves()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let (tid, uid) = seed_test_thread(&engine.storage, "Invalidation", None, "initial turn")?;

    let first = engine
        .context_breakdown(tid.clone(), uid.clone(), "draft 1".to_owned())
        .await?;
    let rev_after_first = engine.storage.non_draft_revision();
    let commits_before_draft = engine.storage.write_commit_count();
    engine
        .storage
        .save_draft(tid.clone(), "draft 2".to_owned())?;
    assert_eq!(
        engine.storage.write_commit_count(),
        commits_before_draft + 1
    );
    assert_eq!(engine.storage.non_draft_revision(), rev_after_first);
    assert_eq!(
        bistre_protocol::lock_or_recover(&engine.breakdown_cache.entries, "breakdown_cache").len(),
        1
    );

    // Settings mutation invalidates cache.
    let mut settings = engine.storage.load_settings()?;
    settings.user_display_name = "Ada Lovelace".to_owned();
    engine.storage.save_settings(settings)?;
    assert!(engine.storage.non_draft_revision() > rev_after_first);
    let after_settings = engine
        .context_breakdown(tid.clone(), uid.clone(), "draft 1".to_owned())
        .await?;
    assert!(
        after_settings.tokens_of(ContextCategoryKind::SystemPrompt)
            > first.tokens_of(ContextCategoryKind::SystemPrompt)
    );

    // MCP mutation invalidates cache.
    let srv = make_mcp_server("srv-beta", "Beta");
    seed_mcp_tools(&engine.storage, &srv, 2)?;
    let after_mcp = engine
        .context_breakdown(tid.clone(), uid.clone(), String::new())
        .await?;
    assert!(after_mcp.tokens_of(ContextCategoryKind::McpTools) > 0);

    // Branch mutation invalidates cache.
    let reply = engine.storage.append_node(
        tid.clone(),
        Some(uid),
        NodeRole::Assistant,
        "expanded reply ".repeat(40),
        None,
    )?;
    let follow_up = engine.storage.append_node(
        tid.clone(),
        Some(reply.id),
        NodeRole::User,
        "follow-up question".to_owned(),
        None,
    )?;
    let after_branch = engine
        .context_breakdown(tid.clone(), follow_up.id.clone(), String::new())
        .await?;
    assert!(
        after_branch.tokens_of(ContextCategoryKind::Messages)
            > after_mcp.tokens_of(ContextCategoryKind::Messages)
    );

    // Pricing mutation invalidates cache.
    let prices_before = engine.pricing.snapshot();
    publish_test_model(&engine, 3_000_000, 64_000);
    assert!(!std::sync::Arc::ptr_eq(
        &prices_before,
        &engine.pricing.snapshot()
    ));
    let after_pricing = engine
        .context_breakdown(tid, follow_up.id, String::new())
        .await?;
    assert_eq!(after_pricing.limit_tokens, Some(64_000));
    assert!(after_pricing.estimated_request_cost_micros > Some(MoneyMicros::ZERO));
    Ok(())
}

/// Repeated draft breakdown calls hit the cache and run substantially faster than full rebuilds.
#[tokio::test]
async fn repeated_draft_breakdowns_are_faster_than_full_rebuilds()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(
        &ws.join("AGENTS.md"),
        "Workspace guidance. ".repeat(120).as_bytes(),
    )?;
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        ws.to_string_lossy().into_owned(),
    )?;
    let srv = make_mcp_server("srv-bench", "Bench");
    seed_mcp_tools(&engine.storage, &srv, 12)?;
    let thread = engine
        .storage
        .create_thread(None, "Bench", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for idx in 0..8 {
        let node = engine.storage.append_node(
            thread.id.clone(),
            parent,
            if idx % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            },
            format!("Turn #{idx} context body. ").repeat(30),
            None,
        )?;
        parent = Some(node.id);
    }
    let leaf_id = parent.ok_or("missing leaf node")?;

    // Warm the cache once.
    let warmed = engine
        .context_breakdown(thread.id.clone(), leaf_id.clone(), "warm".to_owned())
        .await?;
    assert!(warmed.total_sent() > 0);

    let iterations = 20_usize;
    let prices = engine.pricing.snapshot();
    let rates_for = |m: &str| prices.lookup(&crate::registry::CatalogScope::ANY, m);

    let uncached_start = Instant::now();
    let mut uncached_last = 0_u64;
    for idx in 0..iterations {
        uncached_last = branch_context_breakdown(
            &engine.storage,
            Some(dir.path()),
            &thread.id,
            &leaf_id,
            &format!("typing draft iteration {idx}"),
            &rates_for,
        )?
        .total_sent();
    }
    let uncached_elapsed = uncached_start.elapsed();

    let cached_start = Instant::now();
    let mut cached_last = 0_u64;
    for idx in 0..iterations {
        cached_last = engine
            .context_breakdown(
                thread.id.clone(),
                leaf_id.clone(),
                format!("typing draft iteration {idx}"),
            )
            .await?
            .total_sent();
    }
    let cached_elapsed = cached_start.elapsed();

    assert_eq!(cached_last, uncached_last);
    assert!(
        cached_elapsed < uncached_elapsed,
        "cached draft breakdowns ({cached_elapsed:?}) should beat full rebuilds ({uncached_elapsed:?})"
    );
    Ok(())
}

#[test]
fn mcp_usage_sink_indexes_servers_and_enforces_bounds() {
    let mut servers = Vec::new();
    let mut truncated = false;
    let srv_a = make_mcp_server("srv-a", "Server A");
    let srv_b = make_mcp_server("srv-b", "Server B");
    let srv_c = make_mcp_server("srv-c", "Server C");
    {
        let mut sink =
            crate::mcp::agent_dispatch::McpUsageSink::new(&mut servers, &mut truncated, (2, 3));
        assert!(sink.push(&srv_a, "t1".to_owned(), 10, false, false));
        assert!(sink.push(&srv_b, "t2".to_owned(), 10, false, false));
        assert!(!sink.push(&srv_c, "t3".to_owned(), 10, false, false));
        assert!(sink.push(&srv_a, "t4".to_owned(), 10, false, false));
        assert!(!sink.push(&srv_b, "t5".to_owned(), 10, false, false));
    }
    assert!(truncated);

    assert_eq!(servers.len(), 2);
    assert_eq!(
        servers
            .first()
            .map(|s| (s.server_id.as_str(), s.tools.len())),
        Some(("srv-a", 2))
    );
    assert_eq!(
        servers
            .get(1)
            .map(|s| (s.server_id.as_str(), s.tools.len())),
        Some(("srv-b", 1))
    );
}
