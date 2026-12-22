//! Forensic deletion and wipe hygiene for thread artifacts, provider caches, and in-memory
//! exchange/diagnostic rings (`D4-04`, `A-071`).
//!
//! Ensures deleting a thread removes its spilled `tool_blobs/`, `task_logs/`, unreferenced
//! `attachments/fallback_<hash>/` directories, and clears in-memory raw exchanges; deleting a
//! provider evicts its remote file cache entries, pending remote deletions, and override keys;
//! full data wipe clears in-memory exchange/diagnostic logs and `remote_files_cache.json`.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::ProviderProfile;
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

/// Bounded per-directory file deletion cap to keep forensic sweeps deterministic.
const MAX_FORENSIC_REMOVALS: usize = 4_096;

/// Artifact references captured for a thread immediately before `storage.delete_thread`.
#[derive(Debug, Default)]
pub(crate) struct ThreadArtifactPlan {
    pub thread_id: String,
    pub task_ids: Vec<String>,
    pub task_overflow_paths: Vec<String>,
    pub attachment_hashes: Vec<String>,
}

/// Collects background task log IDs and attachment content hashes for `thread_id` BEFORE the
/// thread rows are deleted from SQLite.
pub(crate) fn collect_thread_artifacts(
    storage: &StorageHandle,
    thread_id: &str,
) -> ThreadArtifactPlan {
    let mut plan = ThreadArtifactPlan {
        thread_id: thread_id.to_owned(),
        ..ThreadArtifactPlan::default()
    };
    match storage.list_background_tasks(Some(thread_id), 200) {
        Ok(tasks) => {
            for task in tasks {
                plan.task_ids.push(task.id);
                if let Some(p) = task.output_overflow_path {
                    plan.task_overflow_paths.push(p);
                }
            }
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "failed to list thread background tasks before forensic delete"
            );
        }
    }
    let mut hashes = HashSet::new();
    match storage.list_attachment_refs(thread_id) {
        Ok(atts) => {
            for att in atts {
                if !att.sha256.trim().is_empty() {
                    hashes.insert(att.sha256);
                }
                if let Some(stem) = Path::new(&att.storage_rel_path)
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                {
                    hashes.insert(stem.to_owned());
                }
            }
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "failed to list thread attachments before forensic delete"
            );
        }
    }
    match storage.list_thread_attachment_meta_jsons(thread_id) {
        Ok(meta_jsons) => {
            for meta in meta_jsons {
                for att in crate::attachments::parse_node_attachments(Some(meta.as_str())) {
                    if !att.blake3_hex.trim().is_empty() {
                        hashes.insert(att.blake3_hex);
                    }
                }
            }
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "failed to list thread attachment metadata before forensic delete"
            );
        }
    }
    plan.attachment_hashes = hashes.into_iter().collect();
    plan
}

/// Removes disk artifacts for a batch of deleted threads, querying live attachment references at
/// most once across the entire batch.
pub(crate) fn purge_thread_batch_artifacts(
    data_dir: &Path,
    storage: &StorageHandle,
    plans: &[ThreadArtifactPlan],
) {
    if plans.is_empty() {
        return;
    }
    crate::raw_exchange::clear();
    let mut candidate_hashes = HashSet::new();
    for plan in plans {
        purge_thread_tool_blobs(data_dir, &plan.thread_id);
        purge_thread_task_logs(data_dir, &plan.task_ids, &plan.task_overflow_paths);
        candidate_hashes.extend(plan.attachment_hashes.iter().map(String::as_str));
    }
    if !candidate_hashes.is_empty() {
        purge_unreferenced_fallback_dirs(data_dir, storage, &candidate_hashes);
        crate::attachments::clear_remote_file_cache(data_dir);
    }
}

fn purge_thread_tool_blobs(data_dir: &Path, thread_id: &str) {
    let dir = data_dir.join("tool_blobs");
    let prefix = crate::tool_spill::thread_blob_prefix(thread_id);
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return;
    };
    for entry in entries.flatten().take(MAX_FORENSIC_REMOVALS) {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if !name_str.starts_with(&prefix) {
            continue;
        }
        remove_file_if_present(&entry.path(), "tool_blobs");
    }
}

fn purge_thread_task_logs(data_dir: &Path, task_ids: &[String], overflow_paths: &[String]) {
    let log_dir = data_dir.join("task_logs");
    for task_id in task_ids.iter().take(MAX_FORENSIC_REMOVALS) {
        if task_id.is_empty() || task_id.contains(['/', '\\']) || task_id.contains("..") {
            continue;
        }
        remove_file_if_present(&log_dir.join(format!("{task_id}.log")), "task_log");
    }
    for raw_path in overflow_paths.iter().take(MAX_FORENSIC_REMOVALS) {
        let candidate = Path::new(raw_path);
        let target = if candidate.is_absolute() {
            candidate.to_path_buf()
        } else {
            data_dir.join(candidate)
        };
        if !target.starts_with(&log_dir) {
            continue;
        }
        remove_file_if_present(&target, "overflow_task_log");
    }
}

fn purge_unreferenced_fallback_dirs(
    data_dir: &Path,
    storage: &StorageHandle,
    candidate_hashes: &HashSet<&str>,
) {
    let live_hashes = collect_live_attachment_hashes(storage);
    let att_dir = data_dir.join("attachments");
    for hash in candidate_hashes.iter().copied().take(MAX_FORENSIC_REMOVALS) {
        if hash.is_empty()
            || !hash.chars().all(|c| c.is_ascii_hexdigit())
            || live_hashes.contains(hash)
        {
            continue;
        }
        let fallback_dir = att_dir.join(format!("fallback_{hash}"));
        if let Err(err) = std::fs::remove_dir_all(&fallback_dir)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %err, "forensic fallback cache remove skipped");
        }
    }
}

fn collect_live_attachment_hashes(storage: &StorageHandle) -> HashSet<String> {
    #[cfg(test)]
    crate::tests::off_worker_rpc_tests::record_live_attachment_query(storage.db_path());
    let mut live = HashSet::new();
    let snap = match storage.collect_live_attachment_refs() {
        Ok(s) => s,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "could not collect live attachment refs during forensic cleanup"
            );
            return live;
        }
    };
    for rel in snap.attachment_rel_paths {
        if let Some(stem) = Path::new(&rel).file_stem().and_then(|s| s.to_str()) {
            live.insert(stem.to_owned());
        }
    }
    for meta in &snap.node_meta_jsons {
        for att in crate::attachments::parse_node_attachments(Some(meta.as_str())) {
            live.insert(att.blake3_hex);
        }
    }
    live
}

/// Cleans provider-scoped remote file caches, queued ephemeral deletions, and advanced/override
/// keys when a provider profile is deleted (`A-071`).
pub(crate) fn purge_provider_artifacts(
    data_dir: &Path,
    storage: &StorageHandle,
    provider_id: &str,
    profile: Option<&ProviderProfile>,
    primary_key: &str,
) {
    if let Some(p) = profile {
        crate::attachments::evict_remote_file_cache(
            Some(data_dir),
            p.dialect,
            p.base_url.trim_end_matches('/'),
            primary_key,
        );
    } else {
        crate::attachments::clear_remote_file_cache(data_dir);
    }
    if let Err(err) = storage.clear_pending_remote_deletions_for_provider(provider_id.to_owned()) {
        tracing::warn!(
            key = err.key.as_key(),
            provider_id,
            "failed to clear pending remote deletions for deleted provider"
        );
    }
    for key in [
        format!("provider.adv:{provider_id}"),
        format!("provider.overrides:{provider_id}"),
    ] {
        if let Err(err) = storage.delete_kv_meta(key) {
            tracing::warn!(
                key = err.key.as_key(),
                provider_id,
                "failed to remove deleted provider metadata key"
            );
        }
    }
}

/// Unlinks `path` if present, ignoring `NotFound` and logging other I/O failures.
pub(crate) fn remove_file_if_present(path: &Path, label: &'static str) {
    if let Err(err) = std::fs::remove_file(path)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::debug!(error = %err, label, "forensic file removal skipped");
    }
}

/// Clears in-memory raw exchange logs, in-memory diagnostic logs, and on-disk
/// `remote_files_cache.json` during data wipe (`D4-04`, `A-071`).
pub(crate) fn purge_in_memory_and_caches_on_wipe(data_dir: &Path) {
    crate::raw_exchange::clear();
    crate::diag_log::clear();
    crate::attachments::clear_remote_file_cache(data_dir);
}

/// Runs [`purge_provider_artifacts`] on the blocking pool after `delete_provider`.
pub(crate) async fn purge_provider_off_worker(
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    provider_id: String,
    profile: Option<ProviderProfile>,
    primary_key: Zeroizing<String>,
) {
    if let Err(err) = crate::off_worker::blocking(move || {
        purge_provider_artifacts(
            &data_dir,
            &storage,
            &provider_id,
            profile.as_ref(),
            primary_key.as_str(),
        );
        Ok(())
    })
    .await
    {
        tracing::warn!(
            key = err.key.as_key(),
            "provider forensic cleanup task failed"
        );
    }
}

impl crate::InProcessEngine {
    /// Deletes `provider_id`, its vault keys, cached remote uploads, queued remote deletions,
    /// and provider metadata keys (`A-071`).
    pub(crate) async fn delete_provider_inner(
        &self,
        provider_id: String,
    ) -> bistre_protocol::BistreResult<()> {
        let profile = self.storage.get_provider(&provider_id)?;
        let primary_key = Zeroizing::new(match self.load_key_ring(&provider_id) {
            Ok(ring) => ring.primary().unwrap_or("").to_owned(),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    provider_id = %provider_id,
                    "provider key ring unreadable during forensic delete"
                );
                String::new()
            }
        });
        self.storage.delete_provider(provider_id.clone())?;
        self.vault.delete(&Self::vault_key(&provider_id))?;
        purge_provider_off_worker(
            self.data_dir.clone(),
            Arc::clone(&self.storage),
            provider_id.clone(),
            profile,
            primary_key,
        )
        .await;
        let mut settings = self.storage.load_settings()?;
        if settings.active_provider_id == provider_id {
            settings.active_provider_id.clear();
            settings.active_model_id.clear();
            self.storage.save_settings(settings)?;
        }
        prune_provider_model_refs(&self.storage, &provider_id)?;
        Ok(())
    }

    /// Deletes `thread_id`, cancels its active runs and tasks, and purges its disk artifacts
    /// (`tool_blobs/`, `task_logs/`, unreferenced fallback caches, and in-memory `raw_exchange`).
    pub(crate) async fn delete_thread_inner(
        &self,
        thread_id: String,
    ) -> bistre_protocol::BistreResult<()> {
        if self.delete_threads_batch_inner(vec![thread_id]).await? == 0 {
            return Err(bistre_protocol::BistreError::new(
                bistre_protocol::DiagnosticKey::StorageNotFound,
            ));
        }
        Ok(())
    }

    /// Cancels active runs/tasks for every thread in `thread_ids`, collects artifact plans and
    /// deletes all rows atomically off Tokio workers, and purges collected disk artifacts in one
    /// blocking pass.
    pub(crate) async fn delete_threads_batch_inner(
        &self,
        thread_ids: Vec<String>,
    ) -> bistre_protocol::BistreResult<u32> {
        for thread_id in &thread_ids {
            self.stop_previous_run(thread_id).await;
            self.bg_tasks.kill_thread_tasks(thread_id);
            bistre_protocol::lock_or_recover(&self.thread_auto_approvals, "approval_memory")
                .forget_thread(thread_id);
        }
        if thread_ids.is_empty() {
            return Ok(0);
        }
        let (plans, deleted) = crate::off_worker::off_worker(&self.storage, move |storage| {
            let plans: Vec<_> = thread_ids
                .iter()
                .map(|raw| raw.trim())
                .filter(|id| !id.is_empty())
                .collect::<HashSet<_>>()
                .into_iter()
                .map(|id| collect_thread_artifacts(storage, id))
                .collect();
            let deleted = storage.delete_threads_batch(thread_ids)?;
            Ok((plans, deleted))
        })
        .await?;
        if deleted > 0 {
            let (data_dir, storage) = (self.data_dir.clone(), Arc::clone(&self.storage));
            if let Err(err) = crate::off_worker::blocking(move || {
                purge_thread_batch_artifacts(&data_dir, &storage, &plans);
                Ok(())
            })
            .await
            {
                tracing::warn!(
                    key = err.key.as_key(),
                    "thread forensic cleanup task failed"
                );
            }
        }
        Ok(deleted)
    }
}

/// Removes entries belonging to `provider_id` from persisted favorite and recent model lists.
fn prune_provider_model_refs(
    storage: &StorageHandle,
    provider_id: &str,
) -> bistre_protocol::BistreResult<()> {
    for key in ["settings.favorite_models", "settings.recent_models"] {
        let Some(raw) = storage.get_kv_meta(key)? else {
            continue;
        };
        if raw.trim().is_empty() {
            continue;
        }
        let mut items = match serde_json::from_str::<Vec<serde_json::Value>>(&raw) {
            Ok(list) => list,
            Err(err) => {
                tracing::warn!(
                    key = bistre_protocol::DiagnosticKey::InternalError.as_key(),
                    kv_key = key,
                    error = %err,
                    "skipping corrupt model ref list during provider delete"
                );
                continue;
            }
        };
        let before = items.len();
        items.retain(|entry| {
            entry.get("provider_id").and_then(serde_json::Value::as_str) != Some(provider_id)
        });
        if items.len() != before {
            let encoded = serde_json::to_string(&items).map_err(|_| {
                bistre_protocol::BistreError::with_detail(
                    bistre_protocol::DiagnosticKey::InternalError,
                    "serialize_model_refs",
                )
            })?;
            storage.set_kv_meta(key.to_owned(), encoded)?;
        }
    }
    Ok(())
}
