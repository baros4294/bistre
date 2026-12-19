//! Single-transaction batch importers for chat archives and v2 settings bundles (`D3-05`).

use std::collections::HashMap;

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord, MoneyMicros, NodeRole, ProjectRecord, ThreadMode,
};
use rusqlite::{OptionalExtension, Transaction, params};
use uuid::Uuid;

use crate::catalog_repo::normalize_topic;
use crate::{
    DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, KV_APP_SETTINGS_KEY, StorageHandle, map_sqlite_err,
    now_unix_ms,
};

/// One message node prepared for transactional archive import.
#[derive(Debug, Clone)]
pub struct ImportedNodeInput {
    pub old_id: String,
    pub parent_old_id: Option<String>,
    pub role: NodeRole,
    pub content: String,
    pub provider_meta_json: Option<String>,
}

/// One thread prepared for transactional archive import.
#[derive(Debug, Clone)]
pub struct ImportedThreadInput {
    pub title: String,
    pub mode: ThreadMode,
    pub topic: String,
    pub is_pinned: bool,
    pub nodes: Vec<ImportedNodeInput>,
}

/// Complete SQLite mutation set for an atomic v2 settings bundle import (`D3-05`).
#[derive(Debug, Clone)]
pub struct SettingsBundleTxInput {
    pub settings: AppSettings,
    pub kv_sets: Vec<(String, String)>,
    pub kv_deletes: Vec<String>,
    pub assistants: Vec<AssistantRecord>,
    pub projects: Vec<ProjectRecord>,
    pub memories: Vec<MemoryEntryRecord>,
    pub cron_jobs: Vec<CronJobRecord>,
}

impl StorageHandle {
    /// Imports all prepared threads and their message DAGs inside a single `BEGIN IMMEDIATE`
    /// transaction so a failure mid-import rolls back every thread cleanly (`D3-05`).
    pub fn import_threads_atomic(&self, threads: Vec<ImportedThreadInput>) -> BistreResult<u32> {
        let now = now_unix_ms();
        self.write_node_change(move |conn| {
            let tx = conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut imported_count = 0_u32;
            for bundle in &threads {
                insert_imported_thread(&tx, bundle, now)?;
                imported_count = imported_count.saturating_add(1);
            }
            tx.commit().map_err(map_sqlite_err)?;
            Ok(imported_count)
        })
    }

    /// Applies an entire v2 settings bundle (core settings, `kv_meta`, assistants, projects,
    /// memories, and schedules) inside a single `BEGIN IMMEDIATE` transaction (`D3-05`).
    pub fn import_settings_bundle_atomic(
        &self,
        mut input: SettingsBundleTxInput,
    ) -> BistreResult<AppSettings> {
        clamp_settings(&mut input.settings);
        let encoded_settings = serde_json::to_string(&input.settings).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_settings")
        })?;
        let now = now_unix_ms();
        self.write(move |conn| {
            let tx = conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            tx.execute(
                "INSERT INTO kv_meta (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![KV_APP_SETTINGS_KEY, encoded_settings],
            )
            .map_err(map_sqlite_err)?;
            apply_kv_mutations(&tx, &input.kv_sets, &input.kv_deletes)?;
            apply_assistants(&tx, &input.assistants, now)?;
            apply_projects(&tx, &input.projects, now)?;
            apply_memories(&tx, &input.memories, now)?;
            apply_cron_jobs(&tx, &input.cron_jobs)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(input.settings)
        })
    }
}

fn clamp_settings(settings: &mut AppSettings) {
    settings.font_size_px = settings.font_size_px.clamp(12, 28);
    settings.line_height_bps = settings.line_height_bps.clamp(13_000, 20_000);
    settings.reading_width_px = settings.reading_width_px.clamp(600, 1120);
    if let Some(ceiling) = settings.wallet_daily_ceiling_micros
        && ceiling.as_micros() < 0
    {
        settings.wallet_daily_ceiling_micros = Some(MoneyMicros::ZERO);
    }
}

fn insert_imported_thread(
    tx: &Transaction<'_>,
    bundle: &ImportedThreadInput,
    now: i64,
) -> BistreResult<()> {
    let title = if bundle.title.trim().is_empty() {
        "Imported chat"
    } else {
        bundle.title.trim()
    };
    let topic = normalize_topic(if bundle.topic.trim().is_empty() {
        None
    } else {
        Some(bundle.topic.as_str())
    });
    let thread_id = Uuid::now_v7().to_string();
    tx.execute(
        "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned,
             active_head_node_id, created_at_ms, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL, ?8, ?8)",
        params![
            &thread_id,
            DEFAULT_WORKSPACE_ID,
            title,
            bundle.mode.as_str(),
            topic,
            DEFAULT_ASSISTANT_ID,
            i64::from(bundle.is_pinned),
            now,
        ],
    )
    .map_err(map_sqlite_err)?;

    let mut id_map: HashMap<&str, String> = HashMap::with_capacity(bundle.nodes.len());
    let mut head_id: Option<String> = None;
    for node in &bundle.nodes {
        let new_id = Uuid::now_v7().to_string();
        let mapped_parent = node
            .parent_old_id
            .as_deref()
            .and_then(|old| id_map.get(old))
            .cloned();
        tx.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                &new_id,
                &thread_id,
                mapped_parent,
                node.role.as_str(),
                &node.content,
                node.provider_meta_json.as_deref(),
                now,
            ],
        )
        .map_err(map_sqlite_err)?;
        id_map.insert(node.old_id.as_str(), new_id.clone());
        head_id = Some(new_id);
    }
    if let Some(head) = head_id {
        tx.execute(
            "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
            params![head, now, &thread_id],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_kv_mutations(
    tx: &Transaction<'_>,
    sets: &[(String, String)],
    deletes: &[String],
) -> BistreResult<()> {
    for key in deletes {
        tx.execute("DELETE FROM kv_meta WHERE key = ?1", [key])
            .map_err(map_sqlite_err)?;
    }
    for (key, value) in sets {
        if key.trim().is_empty() {
            return Err(BistreError::new(DiagnosticKey::InvalidInput));
        }
        tx.execute(
            "INSERT INTO kv_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_assistants(
    tx: &Transaction<'_>,
    assistants: &[AssistantRecord],
    now: i64,
) -> BistreResult<()> {
    for asst in assistants {
        let id = asst.id.trim();
        let name = asst.name.trim();
        if id.is_empty() || name.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_assistant_name",
            ));
        }
        let created = if asst.created_at_ms > 0 {
            asst.created_at_ms
        } else {
            now
        };
        tx.execute(
            "INSERT INTO assistants (
                id, name, role_subtitle, system_prompt, default_mode, badge_code,
                icon_slug, default_provider_id, default_model_id,
                temperature_milli, max_output_tokens, top_p_milli, is_builtin, created_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                role_subtitle = excluded.role_subtitle,
                system_prompt = excluded.system_prompt,
                default_mode = excluded.default_mode,
                badge_code = excluded.badge_code,
                icon_slug = excluded.icon_slug,
                default_provider_id = excluded.default_provider_id,
                default_model_id = excluded.default_model_id,
                temperature_milli = excluded.temperature_milli,
                max_output_tokens = excluded.max_output_tokens,
                top_p_milli = excluded.top_p_milli",
            params![
                id,
                name,
                asst.role_subtitle.trim(),
                asst.system_prompt.trim(),
                asst.default_mode.as_str(),
                asst.badge_code.trim(),
                asst.icon_slug.trim(),
                asst.default_provider_id.trim(),
                asst.default_model_id.trim(),
                asst.temperature_milli.map(i64::from),
                asst.max_output_tokens.map(i64::from),
                asst.top_p_milli.map(i64::from),
                i64::from(asst.is_builtin),
                created,
            ],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_projects(tx: &Transaction<'_>, projects: &[ProjectRecord], now: i64) -> BistreResult<()> {
    for proj in projects {
        if proj.name.trim().is_empty() || proj.id == DEFAULT_WORKSPACE_ID {
            continue;
        }
        let id = if proj.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            proj.id.trim().to_owned()
        };
        let created = if proj.created_at_ms > 0 {
            proj.created_at_ms
        } else {
            now
        };
        tx.execute(
            "INSERT INTO workspaces (id, name, root_path, instructions, created_at_ms)
             VALUES (?1, ?2, NULL, ?3, ?4)
             ON CONFLICT(id) DO UPDATE SET name = excluded.name,
                 root_path = NULL, instructions = excluded.instructions",
            params![id, proj.name.trim(), proj.instructions, created],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_memories(
    tx: &Transaction<'_>,
    memories: &[MemoryEntryRecord],
    now: i64,
) -> BistreResult<()> {
    for mem in memories {
        if mem.key.trim().is_empty() {
            continue;
        }
        let id = if mem.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            mem.id.trim().to_owned()
        };
        tx.execute(
            "INSERT INTO memory_entries (id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, NULL, ?6, ?7)
             ON CONFLICT(id) DO UPDATE SET
                 scope = excluded.scope, scope_id = excluded.scope_id, key = excluded.key,
                 content = excluded.content, pinned = excluded.pinned, updated_at_ms = excluded.updated_at_ms",
            params![
                id,
                mem.scope.trim(),
                mem.scope_id.trim(),
                mem.key.trim(),
                mem.content,
                i64::from(mem.pinned),
                now,
            ],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_cron_jobs(tx: &Transaction<'_>, jobs: &[CronJobRecord]) -> BistreResult<()> {
    for job in jobs {
        if job.name.trim().is_empty() {
            continue;
        }
        let id = if job.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            job.id.trim().to_owned()
        };
        tx.execute(
            "INSERT INTO cron_jobs (
                id, name, workspace_id, assistant_id, schedule_expr, prompt,
                mode, unattended_policy, use_worktree, enabled, next_run_ms, last_run_id, last_status
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, workspace_id = excluded.workspace_id,
                assistant_id = excluded.assistant_id, schedule_expr = excluded.schedule_expr,
                prompt = excluded.prompt, mode = excluded.mode,
                unattended_policy = excluded.unattended_policy, use_worktree = excluded.use_worktree,
                enabled = excluded.enabled, next_run_ms = excluded.next_run_ms,
                last_run_id = excluded.last_run_id, last_status = excluded.last_status",
            params![
                id,
                job.name.trim(),
                job.workspace_id,
                job.assistant_id,
                job.schedule_expr,
                job.prompt,
                job.mode.as_str(),
                job.unattended_policy.as_str(),
                i64::from(job.use_worktree),
                i64::from(job.enabled),
                job.next_run_ms,
                job.last_run_id,
                job.last_status,
            ],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

/// Copies each `<prefix><source_id>` value in `kv_meta` to `<prefix><new_id>`, passed through
/// `rewrite` (old message ids to new ones).
pub(crate) fn carry_kv(
    tx: &Transaction<'_>,
    prefixes: &[String],
    source_id: &str,
    new_id: &str,
    rewrite: impl Fn(String) -> String,
) -> BistreResult<()> {
    for prefix in prefixes {
        let value: Option<String> = tx
            .query_row(
                "SELECT value FROM kv_meta WHERE key = ?1",
                [format!("{prefix}{source_id}")],
                |row| row.get(0),
            )
            .optional()
            .map_err(map_sqlite_err)?;
        if let Some(value) = value {
            tx.execute(
                "INSERT INTO kv_meta (key, value) VALUES (?1, ?2)",
                params![format!("{prefix}{new_id}"), rewrite(value)],
            )
            .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}
