//! Compact little-endian binary encoders for harness/subagent/MCP/memory/cron RPC DTOs.

use bistre_protocol::{
    BinWriter, BistreResult, CronJobRecord, DraftRecord, EngineEvent, MemoryEntryRecord,
    NodeGrounding, PowerGuardStatus, SkillStateEntry, SubagentControlResult, SubagentInspectMode,
    SubagentTranscriptSlice,
};

use crate::agent::hooks::{HookEventKind, WorkspaceHooksStatus};
use crate::mcp::mcp_registry::McpRegistryPage;
use crate::mcp::{McpDiscoveryReport, McpServerConfig};
use crate::tools::skills::SkillIndexEntry;

fn inspect_mode_str(m: SubagentInspectMode) -> &'static str {
    match m {
        SubagentInspectMode::Slice => "slice",
        SubagentInspectMode::Index => "index",
    }
}

fn hook_event_str(e: HookEventKind) -> &'static str {
    match e {
        HookEventKind::PreToolUse => "pre_tool_use",
        HookEventKind::PostToolUse => "post_tool_use",
        HookEventKind::RunFinished => "run_finished",
        HookEventKind::RunFailed => "run_failed",
    }
}

pub(super) fn write_subagent_transcript_slice(
    w: &mut BinWriter<'_>,
    s: &SubagentTranscriptSlice,
) -> BistreResult<()> {
    w.write_str(&s.sub_run_id)?;
    w.write_str(inspect_mode_str(s.mode))?;
    w.write_u32(s.total_entries);
    w.write_opt_u32(s.next_cursor);
    w.write_len(s.index_rows.len())?;
    for r in &s.index_rows {
        w.write_u32(r.step);
        w.write_str(&r.event_type)?;
        w.write_opt_str(r.tool_name.as_deref())?;
        w.write_str(&r.status)?;
        w.write_u32(r.char_len);
        w.write_bool(r.error_flag);
        w.write_opt_str(r.target_summary.as_deref())?;
    }
    w.write_len(s.entries.len())?;
    for e in &s.entries {
        w.write_str(&e.id)?;
        w.write_u32(e.step);
        w.write_str(e.role.as_str())?;
        w.write_str(&e.content)?;
        w.write_opt_str(e.tool_name.as_deref())?;
        w.write_str(&e.status)?;
        w.write_i64(e.created_at_ms);
        w.write_bool(e.truncated);
    }
    Ok(())
}

pub(super) fn write_subagent_control_result(
    w: &mut BinWriter<'_>,
    r: &SubagentControlResult,
) -> BistreResult<()> {
    w.write_str(&r.sub_run_id)?;
    w.write_str(r.action.as_str())?;
    w.write_bool(r.ok);
    w.write_str(r.status.as_str())?;
    w.write_opt_str(r.held_by.as_deref())?;
    w.write_opt_str(r.stop_reason.as_deref())?;
    w.write_opt_i64(r.mailbox_seq);
    w.write_str(&r.message)?;
    w.write_opt(r.inspect.as_ref(), write_subagent_transcript_slice)
}

pub(super) fn write_skill_state_entry(
    w: &mut BinWriter<'_>,
    s: &SkillStateEntry,
) -> BistreResult<()> {
    w.write_str(&s.slug)?;
    w.write_str(&s.name)?;
    w.write_str(&s.description)?;
    w.write_str(&s.source)?;
    w.write_bool(s.enabled_global);
    w.write_opt_bool(s.enabled_thread);
    w.write_bool(s.effective_enabled);
    w.write_bool(s.loaded);
    w.write_bool(s.not_sent);
    w.write_bool(s.read_only);
    w.write_bool(s.disable_model_invocation);
    Ok(())
}

pub(super) fn write_skill_state_entries(
    w: &mut BinWriter<'_>,
    items: &[SkillStateEntry],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for s in items {
        write_skill_state_entry(w, s)?;
    }
    Ok(())
}

pub(super) fn write_power_guard_status(
    w: &mut BinWriter<'_>,
    p: &PowerGuardStatus,
) -> BistreResult<()> {
    w.write_str(&p.platform)?;
    w.write_bool(p.keep_awake_active);
    w.write_bool(p.battery_override_active);
    w.write_bool(p.daemon_connected);
    w.write_bool(p.on_ac_power);
    w.write_str(&p.sleep_prevented_reason)?;
    w.write_bool(p.android_fgs_active);
    w.write_bool(p.android_battery_unrestricted);
    w.write_u32(p.active_run_count);
    Ok(())
}

pub(super) fn write_opt_workspace_hooks_status(
    w: &mut BinWriter<'_>,
    opt: Option<&WorkspaceHooksStatus>,
) -> BistreResult<()> {
    w.write_opt(opt, |w, s| {
        w.write_len(s.hooks.len())?;
        for h in &s.hooks {
            w.write_str(hook_event_str(h.event))?;
            w.write_str(&h.command)?;
            w.write_opt_str(h.tool_filter.as_deref())?;
            w.write_u64(h.timeout_secs);
        }
        w.write_str(&s.digest)?;
        w.write_bool(s.approved);
        Ok(())
    })
}

pub(super) fn write_pending_tool_approvals(
    w: &mut BinWriter<'_>,
    events: &[EngineEvent],
) -> BistreResult<()> {
    let mut approvals = Vec::with_capacity(events.len());
    for ev in events {
        if let EngineEvent::ToolApprovalRequested {
            thread_id,
            run_id,
            call_id,
            tool_name,
            arguments_json,
            risk_tier,
            allowlist_prefix,
        } = ev
        {
            approvals.push((
                thread_id,
                run_id,
                call_id,
                tool_name,
                arguments_json,
                *risk_tier,
                allowlist_prefix,
            ));
        }
    }
    w.write_len(approvals.len())?;
    for (tid, rid, cid, name, args, tier, prefix) in approvals {
        w.write_str(tid)?;
        w.write_str(rid)?;
        w.write_str(cid)?;
        w.write_str(name)?;
        w.write_str(args)?;
        w.write_u8(tier.as_u8());
        w.write_opt_str(prefix.as_deref())?;
    }
    Ok(())
}

fn write_mcp_server_config(w: &mut BinWriter<'_>, s: &McpServerConfig) -> BistreResult<()> {
    w.write_str(&s.id)?;
    w.write_str(&s.name)?;
    w.write_str(&s.transport)?;
    w.write_str(&s.command)?;
    w.write_strings(&s.args)?;
    w.write_str(&s.url)?;
    w.write_bool(s.enabled);
    w.write_len(s.env.len())?;
    for (k, v) in &s.env {
        w.write_str(k)?;
        w.write_str(v)?;
    }
    w.write_strings(&s.env_secret_keys)?;
    w.write_str(&s.auth_mode)
}

pub(super) fn write_mcp_discovery_report(
    w: &mut BinWriter<'_>,
    r: &McpDiscoveryReport,
) -> BistreResult<()> {
    w.write_str(&r.negotiated_protocol)?;
    w.write_len(r.tools.len())?;
    for t in &r.tools {
        w.write_str(&t.server_id)?;
        w.write_str(&t.name)?;
        w.write_str(&t.description)?;
    }
    w.write_strings(&r.quarantined_stdout_lines)
}

pub(super) fn write_mcp_registry_page(
    w: &mut BinWriter<'_>,
    p: &McpRegistryPage,
) -> BistreResult<()> {
    w.write_len(p.entries.len())?;
    for e in &p.entries {
        w.write_str(&e.name)?;
        w.write_str(&e.description)?;
        w.write_str(&e.version)?;
        write_mcp_server_config(w, &e.server)?;
    }
    w.write_opt_str(p.next_cursor.as_deref())
}

pub(super) fn write_memory_entry(w: &mut BinWriter<'_>, m: &MemoryEntryRecord) -> BistreResult<()> {
    w.write_str(&m.id)?;
    w.write_str(m.scope.as_str())?;
    w.write_str(&m.scope_id)?;
    w.write_str(&m.key)?;
    w.write_str(&m.content)?;
    w.write_opt_str(m.source_thread_id.as_deref())?;
    w.write_bool(m.pinned);
    w.write_i64(m.updated_at_ms);
    Ok(())
}

pub(super) fn write_memory_entries(
    w: &mut BinWriter<'_>,
    items: &[MemoryEntryRecord],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for m in items {
        write_memory_entry(w, m)?;
    }
    Ok(())
}

pub(super) fn write_skill_index_entry(
    w: &mut BinWriter<'_>,
    s: &SkillIndexEntry,
) -> BistreResult<()> {
    w.write_str(&s.name)?;
    w.write_str(&s.description)?;
    w.write_str(&s.path)
}

pub(super) fn write_skill_index_entries(
    w: &mut BinWriter<'_>,
    items: &[SkillIndexEntry],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for s in items {
        write_skill_index_entry(w, s)?;
    }
    Ok(())
}

pub(super) fn write_cron_job(w: &mut BinWriter<'_>, c: &CronJobRecord) -> BistreResult<()> {
    w.write_str(&c.id)?;
    w.write_str(&c.name)?;
    w.write_str(&c.workspace_id)?;
    w.write_str(&c.assistant_id)?;
    w.write_str(&c.schedule_expr)?;
    w.write_str(&c.prompt)?;
    w.write_str(c.mode.as_str())?;
    w.write_str(c.unattended_policy.as_str())?;
    w.write_bool(c.use_worktree);
    w.write_bool(c.enabled);
    w.write_i64(c.next_run_ms);
    w.write_opt_str(c.last_run_id.as_deref())?;
    w.write_str(&c.last_status.to_storage_string())
}

pub(super) fn write_cron_jobs(w: &mut BinWriter<'_>, items: &[CronJobRecord]) -> BistreResult<()> {
    w.write_len(items.len())?;
    for c in items {
        write_cron_job(w, c)?;
    }
    Ok(())
}

pub(super) fn write_staged_install(
    w: &mut BinWriter<'_>,
    s: &crate::engine_client::StagedInstall,
) -> BistreResult<()> {
    w.write_str(&s.version)?;
    w.write_str(&s.android_apk_path)
}

pub(super) fn write_opt_draft_text(
    w: &mut BinWriter<'_>,
    opt: Option<&DraftRecord>,
) -> BistreResult<()> {
    w.write_opt_str(opt.map(|d| d.text.as_str()))
}

pub(super) fn write_thread_grounding(
    w: &mut BinWriter<'_>,
    items: &[NodeGrounding],
) -> BistreResult<()> {
    w.write_len(items.len())?;
    for g in items {
        w.write_str(&g.node_id)?;
        w.write_len(g.sources.len())?;
        for s in &g.sources {
            w.write_str(&s.url)?;
            w.write_str(&s.title)?;
            w.write_opt_str(s.cited_text.as_deref())?;
        }
    }
    Ok(())
}

pub(super) fn write_local_stt_status(
    w: &mut BinWriter<'_>,
    s: &bistre_protocol::LocalSttStatus,
) -> BistreResult<()> {
    w.write_str(&s.selected_model_id)?;
    w.write_opt_str(s.active_loaded_model_id.as_deref())?;
    w.write_bool(s.runtime_installed);
    w.write_u64(s.total_disk_bytes);
    w.write_len(s.models.len())?;
    for m in &s.models {
        w.write_str(&m.id)?;
        w.write_str(m.tier.as_str())?;
        w.write_str(&m.display_label)?;
        w.write_u64(m.size_bytes);
        w.write_str(m.state.as_str())?;
        w.write_u64(m.installed_bytes);
        w.write_bool(m.progress.is_some());
        if let Some(p) = &m.progress {
            w.write_str(&p.model_id)?;
            w.write_u64(p.downloaded_bytes);
            w.write_u64(p.total_bytes);
            w.write_u8(p.percent);
            w.write_str(p.state.as_str())?;
        }
        w.write_opt_str(m.last_error.as_deref())?;
    }
    Ok(())
}
