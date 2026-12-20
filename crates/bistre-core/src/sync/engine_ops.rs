//! Inherent `InProcessEngine` entry points for local SQLite restore and encrypted snapshot sync.

use std::path::Path;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RestoreDatabaseResult, SyncConfigInput,
    SyncConfigView, SyncPullResult, SyncPushResult, SyncTestResult,
};

use crate::off_worker::off_worker;
use crate::sync::service;
use crate::{BoxFuture, InProcessEngine};

impl InProcessEngine {
    pub fn restore_database(
        &self,
        src_path: String,
    ) -> BoxFuture<'_, BistreResult<RestoreDatabaseResult>> {
        Box::pin(async move {
            if self.active_runs.load(Ordering::Relaxed) > 0 {
                return Err(BistreError::with_detail(
                    DiagnosticKey::RuntimeAlreadyRunning,
                    "restore_active_runs",
                ));
            }
            let report = off_worker(&self.storage, move |s| {
                s.restore_database(Path::new(&src_path))
            })
            .await?;
            self.revoke_approvals();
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
                return Err(BistreError::with_detail(
                    DiagnosticKey::RuntimeAlreadyRunning,
                    "sync_pull_active_runs",
                ));
            }
            let res =
                service::pull_sync_snapshot(&self.data_dir, &self.storage, &self.vault, passphrase)
                    .await?;
            self.revoke_approvals();
            Ok(res)
        })
    }
}
