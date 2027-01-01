//! Durable ephemeral remote-upload deletion queue (`v17` `pending_remote_deletions`), bounded
//! exponential-backoff cleanup tasks, and crash-durable startup drain (`D4-03`).
//!
//! Cancellation window note: an ephemeral `file_id` is persisted in `pending_remote_deletions`
//! immediately upon receiving the provider's upload HTTP response (before Gemini `PROCESSING ->
//! ACTIVE` polling or inference). If the caller cancels before the upload HTTP response returns a
//! `file_id`, no remote identifier exists client-side yet; once returned, every cancel, poll
//! failure, non-2xx `DELETE`, or process crash is covered by bounded retry and startup drain.

use std::fmt;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_protocol::ProviderDialect;
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

pub use super::remote_cleanup_drain::drain_pending_remote_deletions;
pub(crate) use super::remote_cleanup_drain::spawn_startup_drain;

/// Live tracker of ephemeral uploaded `(dialect, file_id)` pairs for cancellation cleanup.
pub(crate) type EphemeralUploadTracker = Arc<Mutex<Vec<(ProviderDialect, String)>>>;

/// Context for durable ephemeral pre-uploads with `v17` `pending_remote_deletions` tracking.
pub(crate) struct DurablePreuploadCtx<'a> {
    pub client: &'a bistre_platform::http_clients::HttpClient,
    pub storage: Option<&'a Arc<StorageHandle>>,
    pub provider_id: &'a str,
    pub dialect: ProviderDialect,
    pub base: &'a str,
    pub api_key: &'a str,
    pub data_dir: Option<&'a Path>,
    pub store_server_state: bool,
    pub allow_insecure_http: bool,
    pub ephemeral_tracker: Option<&'a EphemeralUploadTracker>,
}

impl<'a> DurablePreuploadCtx<'a> {
    /// Builds a standalone preupload context without SQLite durability (for direct helpers/tests).
    pub(crate) fn standalone(
        client: &'a bistre_platform::http_clients::HttpClient,
        dialect: ProviderDialect,
        base: &'a str,
        api_key: &'a str,
        data_dir: Option<&'a Path>,
        store_server_state: bool,
    ) -> Self {
        Self {
            client,
            storage: None,
            provider_id: "",
            dialect,
            base,
            api_key,
            data_dir,
            store_server_state,
            allow_insecure_http: false,
            ephemeral_tracker: None,
        }
    }

    /// Spawns detached bounded-retry cleanup for an ephemeral `file_id` whose upload/poll failed.
    pub(crate) fn spawn_failed_cleanup(&self, dialect: ProviderDialect, file_id: String) {
        spawn_bounded_delete_retry(DetachedDeleteTask {
            client: self.client.clone(),
            storage: self.storage.cloned(),
            provider_id: self.provider_id.to_owned(),
            dialect,
            base_url: self.base.to_owned(),
            api_key: Zeroizing::new(self.api_key.to_owned()),
            file_id,
            allow_insecure_http: self.allow_insecure_http,
        });
    }
}

/// Maximum deletion retry attempts per queued remote file before stopping retries.
pub const MAX_DELETE_ATTEMPTS: u32 = 5;
/// Initial exponential-backoff delay after a failed remote `DELETE` (5 seconds).
pub const INITIAL_RETRY_BACKOFF_MS: i64 = 5_000;
/// Upper cap on exponential-backoff delay between remote `DELETE` attempts (5 minutes).
pub const MAX_RETRY_BACKOFF_MS: i64 = 300_000;
/// Maximum due rows drained per startup batch.
pub const STARTUP_DRAIN_BATCH_LIMIT: usize = 64;
/// Per-request HTTP timeout for ephemeral remote file deletion.
const REMOTE_DELETE_TIMEOUT: Duration = Duration::from_secs(15);

/// Outcome of one remote ephemeral file `DELETE` attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeleteOutcome {
    /// Provider returned 2xx or 404 (remote file confirmed absent).
    Deleted,
    /// Transient transport failure or non-2xx/non-404 HTTP status (`0` on transport error).
    Retryable(u16),
    /// Invalid endpoint/auth configuration where retrying cannot succeed.
    Unrecoverable,
}

/// Computes bounded exponential backoff in milliseconds after `attempts` failures.
#[must_use]
pub fn next_retry_delay_ms(attempts: u32) -> i64 {
    let shift = attempts.min(10);
    INITIAL_RETRY_BACKOFF_MS
        .saturating_mul(1_i64 << shift)
        .min(MAX_RETRY_BACKOFF_MS)
}

/// Target descriptor for a single remote ephemeral file `DELETE`.
pub struct RemoteDeleteTarget<'a> {
    pub dialect: ProviderDialect,
    pub base_url: &'a str,
    pub api_key: &'a str,
    pub file_id: &'a str,
    pub allow_insecure_http: bool,
}

impl fmt::Debug for RemoteDeleteTarget<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RemoteDeleteTarget")
            .field("dialect", &self.dialect)
            .field("base_url", &self.base_url)
            .field("api_key", &"[REDACTED]")
            .field("file_id", &self.file_id)
            .field("allow_insecure_http", &self.allow_insecure_http)
            .finish()
    }
}

/// Sends one provider `DELETE` request for an ephemeral uploaded file.
/// Returns [`DeleteOutcome::Deleted`] on HTTP 2xx or 404; fails closed on non-HTTPS non-loopback
/// endpoints unless `allow_insecure_http` is set.
pub async fn attempt_delete_remote_file(
    client: &bistre_platform::http_clients::HttpClient,
    target: &RemoteDeleteTarget<'_>,
) -> DeleteOutcome {
    attempt_delete_remote_file_with_options(client, target, crate::providers::AuthMode::Native, &[])
        .await
}

/// Sends one provider `DELETE` request honoring `auth_mode`, validated `custom_headers`, and
/// [`REMOTE_DELETE_TIMEOUT`].
pub(crate) async fn attempt_delete_remote_file_with_options(
    client: &bistre_platform::http_clients::HttpClient,
    target: &RemoteDeleteTarget<'_>,
    auth_mode: crate::providers::AuthMode,
    custom_headers: &[crate::custom_headers::CustomHeader],
) -> DeleteOutcome {
    let (url, headers) =
        match super::chat_files::build_remote_delete_request(target, auth_mode, custom_headers) {
            Ok(req) => req,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    file_id = target.file_id,
                    "ephemeral remote delete request rejected"
                );
                return DeleteOutcome::Unrecoverable;
            }
        };
    match client
        .delete(&url)
        .headers(headers)
        .timeout(REMOTE_DELETE_TIMEOUT)
        .send()
        .await
    {
        Ok(resp) if resp.status().is_success() || resp.status().as_u16() == 404 => {
            DeleteOutcome::Deleted
        }
        Ok(resp) => {
            let status = resp.status().as_u16();
            tracing::warn!(
                status,
                file_id = target.file_id,
                "ephemeral remote file delete returned non-success status"
            );
            DeleteOutcome::Retryable(status)
        }
        Err(err) => {
            tracing::debug!(error = %err, file_id = target.file_id, "ephemeral remote file delete failed");
            DeleteOutcome::Retryable(0)
        }
    }
}

/// Records an ephemeral uploaded `file_id` in both the live cancellation tracker and
/// `pending_remote_deletions` so mid-upload cancels and process crashes never strand remote files.
pub(crate) async fn track_ephemeral_upload(
    storage: Option<&Arc<StorageHandle>>,
    tracker: Option<&EphemeralUploadTracker>,
    provider_id: &str,
    dialect: ProviderDialect,
    file_id: &str,
) {
    if let Some(t) = tracker {
        bistre_protocol::lock_or_recover(t, "ephemeral_tracker")
            .push((dialect, file_id.to_owned()));
    }
    enqueue_ephemeral_file_async(storage, provider_id, file_id).await;
}

/// Persists an ephemeral `file_id` in `pending_remote_deletions` synchronously (for non-Tokio
/// fallback paths). Returns the persisted row id when storage is present and inputs are non-empty.
pub(crate) fn enqueue_ephemeral_file(
    storage: Option<&Arc<StorageHandle>>,
    provider_id: &str,
    file_id: &str,
) -> Option<String> {
    let store = storage?;
    if provider_id.trim().is_empty() || file_id.trim().is_empty() {
        return None;
    }
    let now = crate::turn_context::utc_now_unix_ms();
    crate::events::note_write(
        "enqueue_pending_remote_deletion",
        store.enqueue_pending_remote_deletion(provider_id.to_owned(), file_id.to_owned(), now),
    )
}

async fn enqueue_ephemeral_file_async(
    storage: Option<&Arc<StorageHandle>>,
    provider_id: &str,
    file_id: &str,
) -> Option<String> {
    let store = storage?;
    if provider_id.trim().is_empty() || file_id.trim().is_empty() {
        return None;
    }
    let provider_id = provider_id.to_owned();
    let file_id = file_id.to_owned();
    let now = crate::turn_context::utc_now_unix_ms();
    crate::events::note_write(
        "enqueue_pending_remote_deletion",
        crate::off_worker::off_worker(store, move |db| {
            db.enqueue_pending_remote_deletion(provider_id, file_id, now)
        })
        .await,
    )
}

/// Owned payload for a detached bounded-retry ephemeral file deletion task.
pub(crate) struct DetachedDeleteTask {
    pub client: bistre_platform::http_clients::HttpClient,
    pub storage: Option<Arc<StorageHandle>>,
    pub provider_id: String,
    pub dialect: ProviderDialect,
    pub base_url: String,
    pub api_key: Zeroizing<String>,
    pub file_id: String,
    pub allow_insecure_http: bool,
}

impl fmt::Debug for DetachedDeleteTask {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DetachedDeleteTask")
            .field("provider_id", &self.provider_id)
            .field("dialect", &self.dialect)
            .field("base_url", &self.base_url)
            .field("api_key", &"[REDACTED]")
            .field("file_id", &self.file_id)
            .finish_non_exhaustive()
    }
}

/// Spawns a detached bounded-retry remote `DELETE` task with exponential backoff (up to
/// [`MAX_DELETE_ATTEMPTS`]), synchronizing state with `pending_remote_deletions` when `storage`
/// is present. Safe to invoke outside a Tokio runtime (row stays queued for startup drain).
pub(crate) fn spawn_bounded_delete_retry(task: DetachedDeleteTask) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        enqueue_ephemeral_file(task.storage.as_ref(), &task.provider_id, &task.file_id);
        return;
    };
    crate::task_spawn::spawn_on_erased(&handle, run_bounded_delete_retry(task));
}

async fn run_bounded_delete_retry(task: DetachedDeleteTask) {
    let row_id =
        enqueue_ephemeral_file_async(task.storage.as_ref(), &task.provider_id, &task.file_id).await;
    for attempt in 0..MAX_DELETE_ATTEMPTS {
        let target = RemoteDeleteTarget {
            dialect: task.dialect,
            base_url: &task.base_url,
            api_key: task.api_key.as_str(),
            file_id: &task.file_id,
            allow_insecure_http: task.allow_insecure_http,
        };
        match attempt_delete_remote_file(&task.client, &target).await {
            DeleteOutcome::Deleted | DeleteOutcome::Unrecoverable => {
                remove_queued_by_file_async(
                    task.storage.as_ref(),
                    &task.provider_id,
                    &task.file_id,
                )
                .await;
                return;
            }
            DeleteOutcome::Retryable(_) => {
                let delay_ms = next_retry_delay_ms(attempt);
                if let (Some(store), Some(id)) = (task.storage.as_ref(), row_id.as_ref()) {
                    mark_retry_attempt_async(store, id, delay_ms).await;
                }
                if attempt + 1 < MAX_DELETE_ATTEMPTS {
                    let sleep_ms = u64::try_from(delay_ms.max(100)).unwrap_or(5_000);
                    tokio::time::sleep(Duration::from_millis(sleep_ms)).await;
                }
            }
        }
    }
}

async fn mark_retry_attempt_async(store: &Arc<StorageHandle>, row_id: &str, delay_ms: i64) {
    let id = row_id.to_owned();
    let next_at = crate::turn_context::utc_now_unix_ms().saturating_add(delay_ms);
    crate::events::note_write(
        "mark_pending_remote_deletion_attempt",
        crate::off_worker::off_worker(store, move |db| {
            db.mark_pending_remote_deletion_attempt(id, next_at)
        })
        .await,
    );
}

async fn remove_queued_by_file_async(
    storage: Option<&Arc<StorageHandle>>,
    provider_id: &str,
    file_id: &str,
) {
    let Some(store) = storage else {
        return;
    };
    let provider_id = provider_id.to_owned();
    let file_id = file_id.to_owned();
    crate::events::note_write(
        "remove_pending_remote_deletion",
        crate::off_worker::off_worker(store, move |db| {
            db.remove_pending_remote_deletion_by_file(provider_id, file_id)
        })
        .await,
    );
}

/// Context for cleaning up ephemeral uploads at the end of a streaming turn.
pub(crate) struct EphemeralCleanupCtx<'a> {
    pub client: &'a bistre_platform::http_clients::HttpClient,
    pub storage: Option<&'a Arc<StorageHandle>>,
    pub provider_id: &'a str,
    pub base_url: &'a str,
    pub api_key: &'a str,
    pub allow_insecure_http: bool,
}

/// Immediately attempts remote `DELETE` for every ephemeral upload; removes confirmed deletions
/// from `pending_remote_deletions` and spawns a detached bounded-retry task on transient errors.
pub(crate) async fn cleanup_ephemeral_uploads(
    ctx: &EphemeralCleanupCtx<'_>,
    ids: &[(ProviderDialect, String)],
) {
    for (dialect, file_id) in ids {
        let target = RemoteDeleteTarget {
            dialect: *dialect,
            base_url: ctx.base_url,
            api_key: ctx.api_key,
            file_id,
            allow_insecure_http: ctx.allow_insecure_http,
        };
        match attempt_delete_remote_file(ctx.client, &target).await {
            DeleteOutcome::Deleted | DeleteOutcome::Unrecoverable => {
                remove_queued_by_file_async(ctx.storage, ctx.provider_id, file_id).await;
            }
            DeleteOutcome::Retryable(_) => {
                spawn_bounded_delete_retry(DetachedDeleteTask {
                    client: ctx.client.clone(),
                    storage: ctx.storage.cloned(),
                    provider_id: ctx.provider_id.to_owned(),
                    dialect: *dialect,
                    base_url: ctx.base_url.to_owned(),
                    api_key: Zeroizing::new(ctx.api_key.to_owned()),
                    file_id: file_id.clone(),
                    allow_insecure_http: ctx.allow_insecure_http,
                });
            }
        }
    }
}

#[cfg(test)]
#[path = "remote_cleanup_tests.rs"]
mod tests;
