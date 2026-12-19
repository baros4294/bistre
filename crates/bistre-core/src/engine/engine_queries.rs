//! Lightweight backend query methods on [`InProcessEngine`]:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - `A-076` lightweight thread projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//!
//! Exposed on `InProcessEngine` without breaking existing `EngineClient` / IPC wire signatures
//! ahead of `2E-Finalizer-Build`.

use std::path::Path;
use std::sync::Arc;

use bistre_protocol::{BistreResult, NodeRecord};
use bistre_storage::StorageHandle;
pub use bistre_storage::{CheckpointMetadata, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry};
use tokio::sync::Notify;

use crate::engine_runs::StreamServices;
use crate::off_worker::off_worker;
use crate::power::{PowerCoordinator, PowerLeasePolicy};
use crate::{
    BoxFuture, CORE_VERSION, InProcessEngine, http_clients, media_jobs, ota_install, providers,
    registry, ssrf, turn_context,
};

/// Performs non-fatal startup housekeeping (wallet reservation release, cut-off video billing,
/// power policy hydration, finished OTA cleanup, startup drain of `pending_remote_deletions`,
/// and conditional pricing sync).
pub(crate) fn run_boot_housekeeping(
    dir: &Path,
    storage: &Arc<StorageHandle>,
    vault: &Arc<bistre_crypto::LocalSecretVault>,
    power: &PowerCoordinator,
    web: &ssrf::PublicWebTransport,
    preseeded_http: Option<&reqwest::Client>,
) -> BistreResult<Arc<registry::PricingRegistry>> {
    storage.release_all_wallet_reservations()?;
    if let Err(err) = media_jobs::book_cut_off(storage, turn_context::utc_now_unix_ms()) {
        tracing::warn!(key = err.key.as_key(), "cut-off video jobs not booked");
    }
    let settings = match storage.load_settings() {
        Ok(settings) => Some(settings),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable at engine start"
            );
            None
        }
    };
    if let Some(settings) = &settings {
        power.update_policy(PowerLeasePolicy {
            keep_awake_while_running: settings.keep_awake_while_running,
            windows_keep_awake_on_battery: settings.windows_keep_awake_on_battery,
        });
    }
    if let Err(err) = ota_install::clear_finished_updates(dir, CORE_VERSION) {
        tracing::warn!(
            key = err.key.as_key(),
            detail = err.detail_code.as_deref().unwrap_or(""),
            "finished update files not cleared"
        );
    }
    crate::remote_cleanup::spawn_startup_drain(
        Arc::clone(storage),
        Arc::clone(vault),
        preseeded_http.cloned(),
    );
    let pricing = Arc::new(registry::PricingRegistry::with_cache(
        dir.join("pricing_cache.json"),
    ));
    let has_provider = storage
        .list_providers()
        .is_ok_and(|list| list.iter().any(|p| p.has_api_key));
    if has_provider && settings.as_ref().is_some_and(|s| s.pricing_auto_refresh) {
        pricing.ensure_fresh(web);
    }
    Ok(pricing)
}

/// Initializes the lazily populated provider HTTP client slot, pre-seeding a test client if given.
pub(crate) fn init_http_lock(
    preseeded: Option<reqwest::Client>,
) -> std::sync::OnceLock<BistreResult<reqwest::Client>> {
    let lock = std::sync::OnceLock::new();
    if let Some(client) = preseeded
        && lock.set(Ok(client)).is_err()
    {
        tracing::debug!("preseeded HTTP client lock already populated");
    }
    lock
}

/// Runs interrupted-run recovery during engine open, logging any non-fatal failure.
pub(crate) fn recover_interrupted_on_boot(
    storage: &StorageHandle,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
) {
    if let Err(err) = crate::durability::recover_interrupted_runs(storage, events_tx) {
        tracing::warn!(
            key = err.key.as_key(),
            "boot recovery of interrupted agent runs failed"
        );
    }
}

impl InProcessEngine {
    /// Lazily builds the primary provider HTTP client on first use (0 network clients at cold boot).
    pub(crate) fn http_client(&self) -> BistreResult<&reqwest::Client> {
        self.http
            .get_or_init(providers::build_http_client)
            .as_ref()
            .map_err(Clone::clone)
    }

    /// Lazily builds the credential-free OTA HTTP client on first update check/stage.
    pub(crate) fn ota_http_client(&self) -> BistreResult<&reqwest::Client> {
        self.ota_http
            .get_or_init(http_clients::ota_client)
            .as_ref()
            .map_err(Clone::clone)
    }

    /// The shared services one run's task needs, bound to that run's `wake` signal.
    pub(crate) fn stream_services(&self, wake: &Arc<Notify>) -> BistreResult<StreamServices> {
        Ok(StreamServices {
            http: self.http_client()?.clone(),
            web: self.web.clone(),
            mcp_http: self.mcp_http.clone(),
            vault: Arc::clone(&self.vault),
            pricing: Arc::clone(&self.pricing),
            wake: Arc::clone(wake),
            data_dir: self.data_dir.clone(),
            reasoning_unsupported: Arc::clone(&self.reasoning_unsupported),
            provider_backoff: Arc::clone(&self.provider_backoff),
            read_ledger: Arc::clone(&self.read_ledger),
            broker: Arc::clone(&self.broker),
            pending_approvals: Arc::clone(&self.pending_approvals),
            thread_auto_approvals: Arc::clone(&self.thread_auto_approvals),
            power: Arc::clone(&self.power),
            unpriced_allowed: Arc::clone(&self.unpriced_allowed),
            host_actions: Arc::clone(&self.host_actions),
            bg_tasks: Arc::clone(&self.bg_tasks),
        })
    }

    /// Lists checkpoint metadata for `thread_id` without reading `pre_image_blob` bytes.
    pub fn list_checkpoints_metadata(
        &self,
        thread_id: String,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<CheckpointMetadata>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_checkpoints_metadata(&thread_id, limit)
        }))
    }

    /// Fetches the raw pre-image bytes for one workspace checkpoint on demand.
    pub fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.get_checkpoint_blob(&checkpoint_id)
        }))
    }

    /// Returns every thread with a finished non-cancelled run newer than its last-viewed revision.
    pub fn list_unread_done_summary(&self) -> BoxFuture<'_, BistreResult<Vec<UnreadDoneEntry>>> {
        Box::pin(off_worker(
            &self.storage,
            StorageHandle::list_unread_done_summary,
        ))
    }

    /// Returns lightweight thread counts, token usage, and settled spend (`A-076`).
    pub fn list_thread_summary(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<ThreadNodeSummary>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_thread_summary(&thread_id)
        }))
    }

    /// Returns only the pinned nodes of `thread_id` in chronological order (`A-076`).
    pub fn list_pinned_nodes(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<NodeRecord>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_pinned_nodes(&thread_id)
        }))
    }

    /// Returns the compact tree outline (without full bodies or metadata) for `thread_id` (`A-076`).
    pub fn list_tree_outline(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<TreeOutlineNode>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_tree_outline(&thread_id)
        }))
    }

    /// Returns a chronological window of nodes centered around `anchor_node_id` (`A-076`).
    pub fn list_nodes_window_around(
        &self,
        thread_id: String,
        anchor_node_id: String,
        before: u32,
        after: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<NodeRecord>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_nodes_window_around(&thread_id, &anchor_node_id, before, after)
        }))
    }
}
