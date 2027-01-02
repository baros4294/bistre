//! Compact little-endian binary encoders for secondary engine RPC response DTOs.
//! All payloads are wrapped in [`BinaryRpcPayload::RpcBytes`] for zero-JSON FFI decoding.

use std::collections::BTreeMap;

use bistre_protocol::{
    BinWriter, BinaryRpcPayload, BistreResult, ChatFile, DraftRecord, ModelCatalogInfo,
    ProviderModelInfo, ResolveContextResponse, RestoreDatabaseResult, RewindExecutionResult,
    RewindFileAction, RewindPreview, SpendBreakdownRow, StorageFileEntry, StorageStats,
    UnreadDoneEntry, UpdateCheckResult, WalletSpendBreakdown,
};

use crate::context::context_breakdown::{ContextBreakdown, ContextCategoryKind};
use crate::context::context_prune::PruneThreadContextResult;
use crate::context::inspect_request::InspectedRequest;
use crate::providers::raw_exchange::RawExchange;

pub(super) fn encode_rpc_bytes<T: ?Sized>(
    value: &T,
    write: fn(&mut BinWriter<'_>, &T) -> BistreResult<()>,
) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::with_capacity(128);
    let mut w = BinWriter::new(&mut out);
    write(&mut w, value)?;
    Ok(BinaryRpcPayload::RpcBytes(out))
}

pub(super) fn encode_rpc_opt_bytes<T>(
    value: Option<&T>,
    write: fn(&mut BinWriter<'_>, Option<&T>) -> BistreResult<()>,
) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    write(&mut w, value)?;
    Ok(BinaryRpcPayload::RpcBytes(out))
}

fn rewind_action_str(a: RewindFileAction) -> &'static str {
    match a {
        RewindFileAction::Restore => "restore",
        RewindFileAction::Delete => "delete",
        RewindFileAction::Recreate => "recreate",
        RewindFileAction::Unknown => "unknown",
    }
}

fn category_kind_str(k: ContextCategoryKind) -> &'static str {
    match k {
        ContextCategoryKind::Messages => "messages",
        ContextCategoryKind::BuiltInTools => "built_in_tools",
        ContextCategoryKind::McpTools => "mcp_tools",
        ContextCategoryKind::SystemPrompt => "system_prompt",
        ContextCategoryKind::ProjectInstructions => "project_instructions",
        ContextCategoryKind::WorkspaceInstructions => "workspace_instructions",
        ContextCategoryKind::SkillsIndex => "skills_index",
        ContextCategoryKind::LoadedSkills => "loaded_skills",
        ContextCategoryKind::SavedMemory => "saved_memory",
        ContextCategoryKind::WorkspaceRules => "workspace_rules",
        ContextCategoryKind::Attachments => "attachments",
        ContextCategoryKind::Draft => "draft",
        ContextCategoryKind::DeferredMcpTools => "deferred_mcp_tools",
    }
}

pub(super) fn write_storage_stats(w: &mut BinWriter<'_>, s: &StorageStats) -> BistreResult<()> {
    w.write_str(&s.data_dir)?;
    w.write_u64(s.db_size_bytes);
    w.write_str(&s.core_version)?;
    w.write_u32(s.schema_version);
    w.write_bool(s.wal_mode_active);
    w.write_u64(s.thread_count);
    w.write_u64(s.node_count);
    w.write_u32(s.active_runs);
    Ok(())
}

pub(super) fn write_restore_database_result(
    w: &mut BinWriter<'_>,
    r: &RestoreDatabaseResult,
) -> BistreResult<()> {
    w.write_str(&r.safety_backup_path)?;
    w.write_u32(r.schema_version);
    w.write_u64(r.thread_count);
    w.write_u64(r.node_count);
    w.write_u32(r.restored_attachments);
    w.write_u32(r.restored_providers);
    Ok(())
}

pub(super) fn write_storage_files(
    w: &mut BinWriter<'_>,
    items: &[StorageFileEntry],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for f in items {
        w.write_str(&f.rel_path)?;
        w.write_str(f.category.as_str())?;
        w.write_u64(f.size_bytes);
        w.write_i64(f.modified_ms);
        w.write_bool(f.deletable);
    }
    Ok(())
}

pub(super) fn write_update_check(w: &mut BinWriter<'_>, u: &UpdateCheckResult) -> BistreResult<()> {
    w.write_str(&u.current_version)?;
    w.write_str(&u.latest_version)?;
    w.write_bool(u.update_available);
    w.write_str(&u.track)?;
    w.write_str(&u.ownership_mode)?;
    w.write_bool(u.signature_verified);
    w.write_bool(u.active_runs_blocking);
    w.write_str(&u.release_notes)?;
    w.write_str(&u.download_url)?;
    w.write_str(&u.sha256_hex)?;
    w.write_u64(u.download_size_bytes);
    w.write_i64(u.checked_at_ms);
    Ok(())
}

pub(super) fn write_model_catalog_info(
    w: &mut BinWriter<'_>,
    c: &ModelCatalogInfo,
) -> BistreResult<()> {
    w.write_opt_u32(c.context_window);
    w.write_opt_u32(c.max_output_tokens);
    w.write_opt_i64(c.input_per_mtok_micros);
    w.write_opt_i64(c.output_per_mtok_micros);
    w.write_opt_i64(c.cached_input_per_mtok_micros);
    w.write_opt_i64(c.cache_write_per_mtok_micros);
    w.write_opt_i64(c.cache_write_1h_per_mtok_micros);
    w.write_opt_i64(c.reasoning_per_mtok_micros);
    w.write_opt_bool(c.reasoning);
    w.write_opt_bool(c.supports_tools);
    w.write_strings(&c.effort_levels)?;
    w.write_bool(c.writes_text);
    w.write_bool(c.writes_images);
    w.write_bool(c.writes_video);
    w.write_bool(c.writes_audio);
    w.write_bool(c.writes_embeddings);
    w.write_opt_str(c.default_voice.as_deref())?;
    w.write_strings(&c.aspect_ratios)?;
    w.write_strings(&c.resolutions)?;
    w.write_len(c.durations_s.len())?;
    for &d in &c.durations_s {
        w.write_u32(d);
    }
    w.write_opt_bool(c.reads_images);
    w.write_opt_bool(c.reads_audio);
    w.write_opt_bool(c.reads_video);
    w.write_opt_bool(c.reads_pdf);
    Ok(())
}

pub(super) fn write_opt_model_catalog_info(
    w: &mut BinWriter<'_>,
    opt: Option<&ModelCatalogInfo>,
) -> BistreResult<()> {
    w.write_opt(opt, write_model_catalog_info)
}

pub(super) fn write_model_catalog_map(
    w: &mut BinWriter<'_>,
    map: &BTreeMap<String, ModelCatalogInfo>,
) -> BistreResult<()> {
    w.write_len(map.len())?;
    for (k, v) in map {
        w.write_str(k)?;
        write_model_catalog_info(w, v)?;
    }
    Ok(())
}

pub(super) fn write_provider_models(
    w: &mut BinWriter<'_>,
    items: &[ProviderModelInfo],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for m in items {
        w.write_str(&m.id)?;
        w.write_str(&m.display_name)?;
        write_opt_model_catalog_info(w, m.catalog.as_ref())?;
    }
    Ok(())
}

pub(super) fn write_rewind_preview(w: &mut BinWriter<'_>, p: &RewindPreview) -> BistreResult<()> {
    w.write_len(p.files.len())?;
    for f in &p.files {
        w.write_str(&f.file_path)?;
        w.write_str(rewind_action_str(f.action))?;
        w.write_str(&f.diff_text)?;
        w.write_bool(f.is_binary);
        w.write_bool(f.has_external_conflict);
    }
    w.write_bool(p.active_run_blocking);
    Ok(())
}

pub(super) fn write_rewind_execution_result(
    w: &mut BinWriter<'_>,
    r: &RewindExecutionResult,
) -> BistreResult<()> {
    w.write_strings(&r.restored_files)?;
    w.write_bool(r.conversation_rewound);
    Ok(())
}

pub(super) fn write_opt_raw_exchange(
    w: &mut BinWriter<'_>,
    opt: Option<&RawExchange>,
) -> BistreResult<()> {
    w.write_opt(opt, |w, x| {
        w.write_str(&x.url)?;
        w.write_str(&x.request_body)?;
        w.write_str(&x.response)?;
        w.write_bool(x.truncated);
        Ok(())
    })
}

pub(super) fn write_chat_files(w: &mut BinWriter<'_>, items: &[ChatFile]) -> BistreResult<()> {
    w.write_len(items.len())?;
    for f in items {
        w.write_str(&f.node_id)?;
        w.write_bool(f.from_user);
        w.write_str(&f.name)?;
        w.write_str(&f.mime_type)?;
        w.write_u64(f.size_bytes);
        w.write_str(&f.blob_rel_path)?;
        w.write_i64(f.created_at_ms);
    }
    Ok(())
}

pub(super) fn write_context_breakdown(
    w: &mut BinWriter<'_>,
    b: &ContextBreakdown,
) -> BistreResult<()> {
    w.write_len(b.categories.len())?;
    for c in &b.categories {
        w.write_str(category_kind_str(c.kind))?;
        w.write_u64(c.tokens);
        w.write_opt_u32(c.count);
        w.write_bool(c.sent);
    }
    w.write_opt_u64(b.limit_tokens);
    w.write_len(b.mcp.len())?;
    for s in &b.mcp {
        w.write_str(&s.server_id)?;
        w.write_str(&s.label)?;
        w.write_len(s.tools.len())?;
        for t in &s.tools {
            w.write_str(&t.name)?;
            w.write_u64(t.tokens);
            w.write_bool(t.deferred);
            w.write_bool(t.disabled);
        }
    }
    w.write_bool(b.mcp_truncated);
    w.write_opt_i64(
        b.estimated_request_cost_micros
            .map(bistre_protocol::MoneyMicros::as_micros),
    );
    w.write_opt_u32(b.prompt_cache_hit_pct.map(u32::from));
    Ok(())
}

pub(super) fn write_prune_result(
    w: &mut BinWriter<'_>,
    r: &PruneThreadContextResult,
) -> BistreResult<()> {
    w.write_bool(r.pruned);
    w.write_u64(r.tokens_before);
    w.write_u64(r.tokens_after);
    w.write_u64(r.target_tokens);
    w.write_u32(r.masked_tool_count);
    w.write_u32(r.excluded_node_count);
    w.write_bool(r.reached_target);
    w.write_opt_str(r.handoff_summary.as_deref())
}

pub(super) fn write_inspected_request(
    w: &mut BinWriter<'_>,
    r: &InspectedRequest,
) -> BistreResult<()> {
    w.write_str(&r.method)?;
    w.write_str(&r.url)?;
    w.write_str(&r.dialect)?;
    w.write_str(&r.model)?;
    w.write_len(r.headers.len())?;
    for (k, v) in &r.headers {
        w.write_str(k)?;
        w.write_str(v)?;
    }
    w.write_str(&r.body_json)
}

pub(super) fn write_unread_done_entries(
    w: &mut BinWriter<'_>,
    items: &[UnreadDoneEntry],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for e in items {
        w.write_str(&e.thread_id)?;
        w.write_i64(e.latest_rev);
        w.write_i64(e.last_viewed_rev);
        w.write_bool(e.has_viewed_rev);
    }
    Ok(())
}

pub(super) fn write_resolve_context_response(
    w: &mut BinWriter<'_>,
    r: &ResolveContextResponse,
) -> BistreResult<()> {
    w.write_len(r.items.len())?;
    for i in &r.items {
        w.write_str(i.kind.as_str())?;
        w.write_str(&i.target)?;
        w.write_str(&i.label)?;
        w.write_str(&i.content)?;
        w.write_bool(i.truncated);
        w.write_bool(i.ok);
        w.write_opt_str(i.error_detail.as_deref())?;
    }
    Ok(())
}

fn write_spend_breakdown_rows(
    w: &mut BinWriter<'_>,
    rows: &[SpendBreakdownRow],
) -> BistreResult<()> {
    w.write_len(rows.len())?;
    for row in rows {
        w.write_str(&row.key)?;
        w.write_u64(row.requests);
        w.write_u64(row.input_tokens);
        w.write_u64(row.output_tokens);
        w.write_i64(row.cost.as_micros());
    }
    Ok(())
}

pub(super) fn write_wallet_spend_breakdown(
    w: &mut BinWriter<'_>,
    b: &WalletSpendBreakdown,
) -> BistreResult<()> {
    w.write_u64(b.total_requests);
    w.write_u64(b.total_input_tokens);
    w.write_u64(b.total_output_tokens);
    w.write_i64(b.total_cost.as_micros());
    write_spend_breakdown_rows(w, &b.by_model)?;
    write_spend_breakdown_rows(w, &b.by_provider)?;
    w.write_len(b.by_purpose.len())?;
    for p in &b.by_purpose {
        w.write_str(p.purpose.as_str())?;
        w.write_u64(p.requests);
        w.write_u64(p.input_tokens);
        w.write_u64(p.output_tokens);
        w.write_i64(p.cost.as_micros());
    }
    w.write_len(b.by_day.len())?;
    for d in &b.by_day {
        w.write_str(&d.day_utc)?;
        w.write_u64(d.requests);
        w.write_u64(d.input_tokens);
        w.write_u64(d.output_tokens);
        w.write_i64(d.cost.as_micros());
    }
    Ok(())
}

pub(super) fn write_draft_record(w: &mut BinWriter<'_>, d: &DraftRecord) -> BistreResult<()> {
    w.write_str(&d.thread_id)?;
    w.write_str(&d.text)?;
    w.write_i64(d.updated_at_ms);
    Ok(())
}
