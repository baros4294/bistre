//! Crash-durable startup drain for `pending_remote_deletions` (`D4-03`), keeping all SQLite and
//! `LocalSecretVault` I/O off Tokio async worker threads.

use std::sync::Arc;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreResult, ProviderDialect};
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

use super::remote_cleanup::{
    DeleteOutcome, MAX_DELETE_ATTEMPTS, RemoteDeleteTarget, STARTUP_DRAIN_BATCH_LIMIT,
    attempt_delete_remote_file_with_options, next_retry_delay_ms,
};
use crate::credentials::KeyRing;
use crate::custom_headers::CustomHeader;
use crate::providers::AuthMode;

struct PreparedDrainTarget {
    dialect: ProviderDialect,
    base_url: String,
    api_key: Zeroizing<String>,
    allow_insecure_http: bool,
    auth_mode: AuthMode,
    custom_headers: Vec<CustomHeader>,
}

enum DrainRowPrep {
    Removed,
    Deferred,
    Ready(PreparedDrainTarget),
}

async fn prepare_drain_row(
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    row_id: String,
    provider_id: String,
) -> BistreResult<DrainRowPrep> {
    let store = Arc::clone(storage);
    let vault = Arc::clone(vault);
    crate::off_worker::blocking(move || {
        let Some(profile) = store.get_provider(&provider_id)? else {
            store.remove_pending_remote_deletion(row_id)?;
            return Ok(DrainRowPrep::Removed);
        };
        let adv = crate::provider_prefs::load_provider_advanced(&store, &provider_id);
        let wired = adv.speaking(&profile);
        // Vault is locked/unreadable: defer without dropping the row or burning retries.
        let Ok(api_key) = load_primary_vault_key(&vault, &provider_id) else {
            return Ok(DrainRowPrep::Deferred);
        };
        let custom_headers = crate::events::ok_or_debug(
            crate::provider_prefs::load_provider_overrides(&store, &provider_id),
            "failed to load provider overrides for remote delete",
        )
        .map_or_else(Vec::new, |o| o.headers);
        Ok(DrainRowPrep::Ready(PreparedDrainTarget {
            dialect: wired.dialect,
            base_url: wired.base_url.trim_end_matches('/').to_owned(),
            api_key,
            allow_insecure_http: adv.allow_insecure_http,
            auth_mode: adv.auth_mode,
            custom_headers,
        }))
    })
    .await
}

/// Drains due rows from `pending_remote_deletions` at engine/daemon startup (`D4-03`).
/// Allocates zero HTTP clients when the queue is empty. Returns the number of rows removed.
pub async fn drain_pending_remote_deletions(
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    http: Option<bistre_platform::http_clients::HttpClient>,
    now_ms: i64,
) -> BistreResult<usize> {
    let due = crate::off_worker::off_worker(storage, move |store| {
        store.list_due_pending_remote_deletions(
            now_ms,
            MAX_DELETE_ATTEMPTS,
            STARTUP_DRAIN_BATCH_LIMIT,
        )
    })
    .await?;
    if due.is_empty() {
        return Ok(0);
    }
    let client = match http {
        Some(c) => c,
        None => crate::providers::build_http_client()?,
    };
    let mut drained = 0_usize;
    for row in due {
        let prep = prepare_drain_row(storage, vault, row.id.clone(), row.provider_id).await?;
        let prepared = match prep {
            DrainRowPrep::Removed => {
                drained = drained.saturating_add(1);
                continue;
            }
            DrainRowPrep::Deferred => continue,
            DrainRowPrep::Ready(target) => target,
        };
        let target = RemoteDeleteTarget {
            dialect: prepared.dialect,
            base_url: &prepared.base_url,
            api_key: prepared.api_key.as_str(),
            file_id: &row.file_id,
            allow_insecure_http: prepared.allow_insecure_http,
        };
        match attempt_delete_remote_file_with_options(
            &client,
            &target,
            prepared.auth_mode,
            &prepared.custom_headers,
        )
        .await
        {
            DeleteOutcome::Deleted | DeleteOutcome::Unrecoverable => {
                let row_id = row.id;
                crate::off_worker::off_worker(storage, move |store| {
                    store.remove_pending_remote_deletion(row_id)
                })
                .await?;
                drained = drained.saturating_add(1);
            }
            DeleteOutcome::Retryable(_) => {
                let row_id = row.id;
                let next_retry = now_ms.saturating_add(next_retry_delay_ms(row.attempts));
                crate::off_worker::off_worker(storage, move |store| {
                    store.mark_pending_remote_deletion_attempt(row_id, next_retry)
                })
                .await?;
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
            crate::events::warn_err(
                &err,
                "vault key unreadable while draining pending remote deletions; deferring",
            );
            Err(())
        }
    }
}

/// Spawns the non-blocking startup drain for `pending_remote_deletions` when running inside a
/// Tokio runtime. Safe no-op if called from a synchronous test thread without a runtime.
pub(crate) fn spawn_startup_drain(
    engine: std::sync::Weak<crate::InProcessEngine>,
    storage: Arc<StorageHandle>,
    preseeded_http: Option<bistre_platform::http_clients::HttpClient>,
) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    crate::task_spawn::spawn_on_erased(&handle, async move {
        let now = crate::turn_context::utc_now_unix_ms();
        let has_due = {
            let s = Arc::clone(&storage);
            crate::off_worker::blocking(move || {
                Ok(!s
                    .list_due_pending_remote_deletions(
                        now,
                        MAX_DELETE_ATTEMPTS,
                        STARTUP_DRAIN_BATCH_LIMIT,
                    )?
                    .is_empty())
            })
            .await
        };
        match has_due {
            Ok(false) => return,
            Ok(true) => {}
            Err(err) => {
                crate::events::warn_err(&err, "startup check of pending remote deletions failed");
                return;
            }
        }
        let Some(engine) = engine.upgrade() else {
            return;
        };
        let vault = engine.vault();
        match drain_pending_remote_deletions(&storage, &vault, preseeded_http, now).await {
            Ok(count) if count > 0 => {
                tracing::info!(
                    count,
                    "drained pending remote ephemeral deletions on startup"
                );
            }
            Ok(_) => {}
            Err(err) => {
                crate::events::warn_err(&err, "startup drain of pending remote deletions failed");
            }
        }
    });
}
