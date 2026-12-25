//! Inherent `InProcessEngine` entry points for local SQLite restore and encrypted snapshot sync.

use std::{path::Path, sync::Arc};

use bistre_protocol::{
    BistreResult, RestoreDatabaseResult, SyncConfigInput, SyncConfigView, SyncPullResult,
    SyncPushResult, SyncTestResult,
};

use crate::{
    engine::engine_impl::async_methods,
    off_worker::off_worker,
    sync::service,
    {BoxFuture, InProcessEngine},
};

/// Companion RPC table for [`EngineSyncClient`] methods dispatched over daemon IPC.
macro_rules! with_sync_rpc_table {
    ($callback:ident) => {
        $callback! {
            Work Mutating fn restore_database(src_path: String) -> RestoreDatabaseResult;
            Reply Idempotent fn get_sync_config() -> SyncConfigView;
            Reply Mutating fn save_sync_config(input: SyncConfigInput) -> SyncConfigView;
            Work Idempotent fn test_sync_connection() -> SyncTestResult;
            Work Mutating fn push_sync_snapshot(passphrase: Option<String>, force_overwrite: bool) -> SyncPushResult;
            Work Mutating fn pull_sync_snapshot(passphrase: Option<String>) -> SyncPullResult;
        }
    };
}
pub(crate) use with_sync_rpc_table;

macro_rules! sync_trait_and_impl { ($($t:tt)*) => { crate::engine::engine_impl::companion_engine_trait!(EngineSyncClient; $($t)*); }; }
with_sync_rpc_table!(sync_trait_and_impl);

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

    async_methods! {
        self.restore_database(src_path: String) -> RestoreDatabaseResult => {
            let _maint = self.maintenance_lock.lock().await;
            let _barrier = self
                .maintenance_barrier
                .try_write()
                .map_err(|_| crate::tool_spill::err_running("restore_active_runs"))?;
            let report = off_worker(&self.storage, move |s| s.restore_database(Path::new(&src_path))).await?;
            self.on_database_swapped();
            Ok(report)
        };
        self.get_sync_config() -> SyncConfigView => service::get_sync_config(&self.storage, &self.vault);
        self.save_sync_config(input: SyncConfigInput) -> SyncConfigView => service::save_sync_config(&self.storage, &self.vault, input);
        self.test_sync_connection() -> SyncTestResult => service::test_sync_connection(&self.storage, &self.vault).await;
        self.push_sync_snapshot(passphrase: Option<String>, force_overwrite: bool) -> SyncPushResult => {
            let _maint = self.maintenance_lock.lock().await;
            service::push_sync_snapshot(&self.data_dir, &self.storage, &self.vault, passphrase, force_overwrite).await
        };
        self.pull_sync_snapshot(passphrase: Option<String>) -> SyncPullResult => {
            let staged = service::stage_sync_pull(&self.data_dir, &self.storage, &self.vault, passphrase).await?;
            let _maint = self.maintenance_lock.lock().await;
            let _barrier = self
                .maintenance_barrier
                .try_write()
                .map_err(|_| crate::tool_spill::err_running("sync_pull_active_runs"))?;
            let (data_dir, storage, vault) = (
                self.data_dir.clone(),
                Arc::clone(&self.storage),
                Arc::clone(&self.vault),
            );
            let res = crate::off_worker::blocking(move || {
                service::commit_sync_pull(&data_dir, &storage, &vault, staged)
            })
            .await?;
            self.on_database_swapped();
            Ok(res)
        };
    }
}
