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

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreResult, ProviderDialect};
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

use crate::credentials::{KeyRing, apply_auth_header};

/// Live tracker of ephemeral uploaded `(dialect, file_id)` pairs for cancellation cleanup.
pub(crate) type EphemeralUploadTracker = Arc<Mutex<Vec<(ProviderDialect, String)>>>;

/// Context for durable ephemeral pre-uploads with `v17` `pending_remote_deletions` tracking.
pub(crate) struct DurablePreuploadCtx<'a> {
    pub client: &'a reqwest::Client,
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
        client: &'a reqwest::Client,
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
/// Per-request HTTP timeout for ephemeral remote file deletion (`R2-E14`).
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
/// endpoints unless `allow_insecure_http` is set (`A-029`).
pub async fn attempt_delete_remote_file(
    client: &reqwest::Client,
    target: &RemoteDeleteTarget<'_>,
) -> DeleteOutcome {
    attempt_delete_remote_file_with_options(client, target, crate::providers::AuthMode::Native, &[])
        .await
}

/// Sends one provider `DELETE` request honoring `auth_mode`, validated `custom_headers`, and
/// [`REMOTE_DELETE_TIMEOUT`] (`R2-E14`).
pub(crate) async fn attempt_delete_remote_file_with_options(
    client: &reqwest::Client,
    target: &RemoteDeleteTarget<'_>,
    auth_mode: crate::providers::AuthMode,
    custom_headers: &[crate::custom_headers::CustomHeader],
) -> DeleteOutcome {
    if let Err(err) = crate::privacy_policy::require_secure_provider_url(
        target.base_url,
        target.allow_insecure_http,
    ) {
        tracing::warn!(
            key = err.key.as_key(),
            file_id = target.file_id,
            "ephemeral remote delete blocked by HTTPS policy"
        );
        return DeleteOutcome::Unrecoverable;
    }
    let mut url = if target.dialect == ProviderDialect::GoogleGemini {
        let clean_base = target.dialect.api_root(target.base_url);
        let clean_name = target.file_id.trim_start_matches('/');
        format!("{clean_base}/v1beta/{clean_name}")
    } else {
        format!(
            "{}/files/{}",
            target.base_url.trim_end_matches('/'),
            target.file_id
        )
    };
    let mut headers = reqwest::header::HeaderMap::new();
    for h in custom_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    if target.dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            reqwest::header::HeaderValue::from_static(
                bistre_protocol::dialect::ANTHROPIC_API_VERSION,
            ),
        );
        headers.insert(
            "anthropic-beta",
            reqwest::header::HeaderValue::from_static(
                bistre_protocol::dialect::ANTHROPIC_BETA_FILES,
            ),
        );
    }
    let auth_res = match auth_mode {
        crate::providers::AuthMode::Query => {
            let trimmed_key = target.api_key.trim();
            if trimmed_key.is_empty() {
                Err(bistre_protocol::BistreError::new(
                    bistre_protocol::DiagnosticKey::ProviderAuthFailed,
                ))
            } else if let Ok(mut parsed) = reqwest::Url::parse(&url) {
                parsed.query_pairs_mut().append_pair("key", trimmed_key);
                url = parsed.to_string();
                Ok(())
            } else {
                Err(bistre_protocol::BistreError::new(
                    bistre_protocol::DiagnosticKey::InvalidInput,
                ))
            }
        }
        crate::providers::AuthMode::Bearer => {
            apply_auth_header(ProviderDialect::CustomOpenAi, target.api_key, &mut headers)
        }
        crate::providers::AuthMode::Native => {
            apply_auth_header(target.dialect, target.api_key, &mut headers)
        }
    };
    if let Err(err) = auth_res {
        tracing::debug!(
            key = err.key.as_key(),
            file_id = target.file_id,
            "ephemeral remote file auth invalid"
        );
        return DeleteOutcome::Unrecoverable;
    }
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

/// Records an ephemeral uploaded `file_id` in both `pending_remote_deletions` and the live
/// cancellation tracker so mid-upload cancels and process crashes never strand remote files.
pub(crate) fn track_ephemeral_upload(
    storage: Option<&Arc<StorageHandle>>,
    tracker: Option<&EphemeralUploadTracker>,
    provider_id: &str,
    dialect: ProviderDialect,
    file_id: &str,
) {
    enqueue_ephemeral_file(storage, provider_id, file_id);
    if let Some(t) = tracker {
        bistre_protocol::lock_or_recover(t, "ephemeral_tracker")
            .push((dialect, file_id.to_owned()));
    }
}

/// Persists an ephemeral `file_id` in `pending_remote_deletions` immediately after upload.
pub(crate) fn enqueue_ephemeral_file(
    storage: Option<&Arc<StorageHandle>>,
    provider_id: &str,
    file_id: &str,
) {
    let Some(store) = storage else {
        return;
    };
    if provider_id.trim().is_empty() || file_id.trim().is_empty() {
        return;
    }
    let now = crate::turn_context::utc_now_unix_ms();
    if let Err(err) =
        store.enqueue_pending_remote_deletion(provider_id.to_owned(), file_id.to_owned(), now)
    {
        tracing::warn!(
            key = err.key.as_key(),
            provider_id,
            file_id,
            "failed to enqueue pending remote deletion"
        );
    }
}

/// Owned payload for a detached bounded-retry ephemeral file deletion task.
pub(crate) struct DetachedDeleteTask {
    pub client: reqwest::Client,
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
    enqueue_ephemeral_file(task.storage.as_ref(), &task.provider_id, &task.file_id);
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    handle.spawn(async move {
        let row_id = task.storage.as_ref().and_then(|store| {
            let now = crate::turn_context::utc_now_unix_ms();
            match store.enqueue_pending_remote_deletion(
                task.provider_id.clone(),
                task.file_id.clone(),
                now,
            ) {
                Ok(id) => Some(id),
                Err(err) => {
                    tracing::warn!(
                        key = err.key.as_key(),
                        "could not resolve queued remote deletion row id"
                    );
                    None
                }
            }
        });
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
                    remove_queued_by_file(task.storage.as_ref(), &task.provider_id, &task.file_id);
                    return;
                }
                DeleteOutcome::Retryable(_) => {
                    let delay_ms = next_retry_delay_ms(attempt);
                    if let (Some(store), Some(id)) = (task.storage.as_ref(), row_id.as_ref()) {
                        let next_at =
                            crate::turn_context::utc_now_unix_ms().saturating_add(delay_ms);
                        if let Err(err) =
                            store.mark_pending_remote_deletion_attempt(id.clone(), next_at)
                        {
                            tracing::warn!(
                                key = err.key.as_key(),
                                "failed to mark pending remote deletion attempt"
                            );
                        }
                    }
                    if attempt + 1 < MAX_DELETE_ATTEMPTS {
                        let sleep_ms = u64::try_from(delay_ms.max(100)).unwrap_or(5_000);
                        tokio::time::sleep(Duration::from_millis(sleep_ms)).await;
                    }
                }
            }
        }
    });
}

fn remove_queued_by_file(storage: Option<&Arc<StorageHandle>>, provider_id: &str, file_id: &str) {
    let Some(store) = storage else {
        return;
    };
    if let Err(err) =
        store.remove_pending_remote_deletion_by_file(provider_id.to_owned(), file_id.to_owned())
    {
        tracing::warn!(
            key = err.key.as_key(),
            provider_id,
            file_id,
            "failed to remove completed pending remote deletion"
        );
    }
}

/// Context for cleaning up ephemeral uploads at the end of a streaming turn.
pub(crate) struct EphemeralCleanupCtx<'a> {
    pub client: &'a reqwest::Client,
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
                remove_queued_by_file(ctx.storage, ctx.provider_id, file_id);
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

/// Drains due rows from `pending_remote_deletions` at engine/daemon startup (`D4-03`).
/// Allocates zero HTTP clients when the queue is empty. Returns the number of rows removed.
pub async fn drain_pending_remote_deletions(
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    http: Option<reqwest::Client>,
    now_ms: i64,
) -> BistreResult<usize> {
    let due = storage.list_due_pending_remote_deletions(
        now_ms,
        MAX_DELETE_ATTEMPTS,
        STARTUP_DRAIN_BATCH_LIMIT,
    )?;
    if due.is_empty() {
        return Ok(0);
    }
    let client = match http {
        Some(c) => c,
        None => crate::providers::build_http_client()?,
    };
    let mut drained = 0_usize;
    for row in due {
        let Some(profile) = storage.get_provider(&row.provider_id)? else {
            storage.remove_pending_remote_deletion(row.id)?;
            drained = drained.saturating_add(1);
            continue;
        };
        let adv = crate::provider_prefs::load_provider_advanced(storage, &row.provider_id);
        let wired = adv.speaking(&profile);
        let api_key = match load_primary_vault_key(vault, &row.provider_id) {
            Ok(key) => key,
            Err(()) => {
                // Vault is locked/unreadable: defer without dropping the row or burning retries (`R2-E14`).
                continue;
            }
        };
        let custom_headers =
            crate::provider_prefs::load_provider_overrides(storage, &row.provider_id)
                .map(|o| o.headers)
                .unwrap_or_default();
        let target = RemoteDeleteTarget {
            dialect: wired.dialect,
            base_url: wired.base_url.trim_end_matches('/'),
            api_key: api_key.as_str(),
            file_id: &row.file_id,
            allow_insecure_http: adv.allow_insecure_http,
        };
        match attempt_delete_remote_file_with_options(
            &client,
            &target,
            adv.auth_mode,
            &custom_headers,
        )
        .await
        {
            DeleteOutcome::Deleted | DeleteOutcome::Unrecoverable => {
                storage.remove_pending_remote_deletion(row.id)?;
                drained = drained.saturating_add(1);
            }
            DeleteOutcome::Retryable(_) => {
                let next_retry = now_ms.saturating_add(next_retry_delay_ms(row.attempts));
                storage.mark_pending_remote_deletion_attempt(row.id, next_retry)?;
            }
        }
    }
    Ok(drained)
}

fn load_primary_vault_key(
    vault: &LocalSecretVault,
    provider_id: &str,
) -> Result<Zeroizing<String>, ()> {
    let key_name = crate::InProcessEngine::vault_key(provider_id);
    match vault.get(&key_name) {
        Ok(Some(bytes)) => match String::from_utf8(bytes.to_vec()) {
            Ok(raw) => {
                let ring = KeyRing::from_vault_text(&raw);
                Ok(Zeroizing::new(ring.primary().unwrap_or("").to_owned()))
            }
            Err(_) => Ok(Zeroizing::new(String::new())),
        },
        Ok(None) => Ok(Zeroizing::new(String::new())),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                provider_id,
                "vault key unreadable while draining pending remote deletions; deferring"
            );
            Err(())
        }
    }
}

/// Spawns the non-blocking startup drain for `pending_remote_deletions` when running inside a
/// Tokio runtime. Safe no-op if called from a synchronous test thread without a runtime.
pub(crate) fn spawn_startup_drain(
    storage: Arc<StorageHandle>,
    vault: Arc<LocalSecretVault>,
    preseeded_http: Option<reqwest::Client>,
) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    handle.spawn(async move {
        let now = crate::turn_context::utc_now_unix_ms();
        match drain_pending_remote_deletions(&storage, &vault, preseeded_http, now).await {
            Ok(count) if count > 0 => {
                tracing::info!(
                    count,
                    "drained pending remote ephemeral deletions on startup"
                );
            }
            Ok(_) => {}
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "startup drain of pending remote deletions failed"
                );
            }
        }
    });
}
