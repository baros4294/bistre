//! Inherent `InProcessEngine` entry points for local SQLite restore and encrypted snapshot sync.

use std::{path::Path, sync::atomic::Ordering};

use bistre_protocol::{
    BistreResult, RestoreDatabaseResult, SyncConfigInput, SyncConfigView, SyncPullResult,
    SyncPushResult, SyncTestResult,
};

use crate::{
    off_worker::off_worker,
    sync::service,
    {BoxFuture, InProcessEngine},
};

/// Restore and encrypted snapshot sync operations implemented by every `EngineClient`.
pub trait EngineSyncClient: Send + Sync {
    fn restore_database(
        &self,
        src_path: String,
    ) -> BoxFuture<'_, BistreResult<RestoreDatabaseResult>>;
    fn get_sync_config(&self) -> BoxFuture<'_, BistreResult<SyncConfigView>>;
    fn save_sync_config(
        &self,
        input: SyncConfigInput,
    ) -> BoxFuture<'_, BistreResult<SyncConfigView>>;
    fn test_sync_connection(&self) -> BoxFuture<'_, BistreResult<SyncTestResult>>;
    fn push_sync_snapshot(
        &self,
        passphrase: Option<String>,
        force_overwrite: bool,
    ) -> BoxFuture<'_, BistreResult<SyncPushResult>>;
    fn pull_sync_snapshot(
        &self,
        passphrase: Option<String>,
    ) -> BoxFuture<'_, BistreResult<SyncPullResult>>;
}

/// Companion RPC table for [`EngineSyncClient`] methods dispatched over daemon IPC.
macro_rules! with_sync_rpc_table {
    ($callback:ident) => {
        $callback! {
            Work Mutating fn restore_database(src_path: String) -> RestoreDatabaseResult;
            Reply Idempotent fn get_sync_config() -> SyncConfigView;
            Reply Mutating fn save_sync_config(input: SyncConfigInput) -> SyncConfigView;
            Work Idempotent fn test_sync_connection() -> SyncTestResult;
            Work Mutating fn push_sync_snapshot(
                passphrase: Option<String>,
                force_overwrite: bool,
            ) -> SyncPushResult;
            Work Mutating fn pull_sync_snapshot(passphrase: Option<String>) -> SyncPullResult;
        }
    };
}
pub(crate) use with_sync_rpc_table;

impl EngineSyncClient for InProcessEngine {
    fn restore_database(
        &self,
        src_path: String,
    ) -> BoxFuture<'_, BistreResult<RestoreDatabaseResult>> {
        InProcessEngine::restore_database(self, src_path)
    }

    fn get_sync_config(&self) -> BoxFuture<'_, BistreResult<SyncConfigView>> {
        InProcessEngine::get_sync_config(self)
    }

    fn save_sync_config(
        &self,
        input: SyncConfigInput,
    ) -> BoxFuture<'_, BistreResult<SyncConfigView>> {
        InProcessEngine::save_sync_config(self, input)
    }

    fn test_sync_connection(&self) -> BoxFuture<'_, BistreResult<SyncTestResult>> {
        InProcessEngine::test_sync_connection(self)
    }

    fn push_sync_snapshot(
        &self,
        passphrase: Option<String>,
        force_overwrite: bool,
    ) -> BoxFuture<'_, BistreResult<SyncPushResult>> {
        InProcessEngine::push_sync_snapshot(self, passphrase, force_overwrite)
    }

    fn pull_sync_snapshot(
        &self,
        passphrase: Option<String>,
    ) -> BoxFuture<'_, BistreResult<SyncPullResult>> {
        InProcessEngine::pull_sync_snapshot(self, passphrase)
    }
}

impl InProcessEngine {
    fn on_database_swapped(&self) {
        self.revoke_approvals();
        crate::cron::notify_cron_scheduler();
        self.tray_config_changed.notify_waiters();
        crate::events::emit(
            &self.events_tx,
            bistre_protocol::EngineEvent::EventStreamRestored,
        );
    }

    pub fn restore_database(
        &self,
        src_path: String,
    ) -> BoxFuture<'_, BistreResult<RestoreDatabaseResult>> {
        Box::pin(async move {
            if self.active_runs.load(Ordering::Relaxed) > 0 {
                return Err(crate::tool_spill::err_running("restore_active_runs"));
            }
            let report = off_worker(&self.storage, move |s| {
                s.restore_database(Path::new(&src_path))
            })
            .await?;
            self.on_database_swapped();
            Ok(report)
        })
    }

    pub fn get_sync_config(&self) -> BoxFuture<'_, BistreResult<SyncConfigView>> {
        Box::pin(async move { service::get_sync_config(&self.storage, &self.vault) })
    }

    pub fn save_sync_config(
        &self,
        input: SyncConfigInput,
    ) -> BoxFuture<'_, BistreResult<SyncConfigView>> {
        Box::pin(async move { service::save_sync_config(&self.storage, &self.vault, input) })
    }

    pub fn test_sync_connection(&self) -> BoxFuture<'_, BistreResult<SyncTestResult>> {
        Box::pin(async move { service::test_sync_connection(&self.storage, &self.vault).await })
    }

    pub fn push_sync_snapshot(
        &self,
        passphrase: Option<String>,
        force_overwrite: bool,
    ) -> BoxFuture<'_, BistreResult<SyncPushResult>> {
        Box::pin(async move {
            service::push_sync_snapshot(
                &self.data_dir,
                &self.storage,
                &self.vault,
                passphrase,
                force_overwrite,
            )
            .await
        })
    }

    pub fn pull_sync_snapshot(
        &self,
        passphrase: Option<String>,
    ) -> BoxFuture<'_, BistreResult<SyncPullResult>> {
        Box::pin(async move {
            if self.active_runs.load(Ordering::Relaxed) > 0 {
                return Err(crate::tool_spill::err_running("sync_pull_active_runs"));
            }
            let res =
                service::pull_sync_snapshot(&self.data_dir, &self.storage, &self.vault, passphrase)
                    .await?;
            self.on_database_swapped();
            Ok(res)
        })
    }
}
