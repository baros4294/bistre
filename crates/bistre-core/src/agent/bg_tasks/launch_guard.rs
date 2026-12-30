//! Drop guards and abort-safe initial persistence for background shell launches.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, EngineEvent, lock_or_recover};

use super::{
    BackgroundTaskManager, ManagerState,
    lifecycle::{CancelReason, TaskLifecycleEvent},
};
use crate::{
    events::{emit, note_write},
    process_util::{ChildContainment, ContainedChild},
    turn_context::utc_now_unix_ms,
};

/// Kill-on-drop guard for synchronous shell waits; disarms on normal completion or promotion.
pub(super) struct SyncTaskKillGuard<'a> {
    pub(super) manager: &'a BackgroundTaskManager,
    pub(super) task_id: &'a str,
    pub(super) armed: bool,
}

impl SyncTaskKillGuard<'_> {
    pub(super) fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for SyncTaskKillGuard<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.manager
                .kill_task_with_reason(self.task_id, CancelReason::SyncCancel);
        }
    }
}

/// Pre-supervisor drop guard covering initial async persistence in `run_or_background_shell_impl`.
pub(super) struct LaunchDropGuard<'a> {
    pub(super) manager: &'a BackgroundTaskManager,
    pub(super) task_id: &'a str,
    pub(super) child: Option<ContainedChild>,
    pub(super) containment: Option<ChildContainment>,
    pub(super) aborted: Arc<AtomicBool>,
    pub(super) persisted: Arc<AtomicBool>,
    pub(super) armed: bool,
}

impl LaunchDropGuard<'_> {
    pub(super) fn disarm_into_parts(mut self) -> Option<(ContainedChild, ChildContainment)> {
        self.armed = false;
        self.child.take().zip(self.containment.take())
    }
}

impl Drop for LaunchDropGuard<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.aborted.store(true, Ordering::SeqCst);
        if let Some(containment) = self.containment.take()
            && !containment.kill_tree()
        {
            tracing::debug!(
                task_id = self.task_id,
                "launch abort had no containment tree"
            );
        }
        if let Some(mut child) = self.child.take()
            && let Err(err) = child.start_kill()
        {
            tracing::debug!(task_id = self.task_id, %err, "launch abort child kill skipped");
        }
        let killed_rec = {
            let mut guard = lock_or_recover(&self.manager.state, "bg_task_launch_abort");
            guard.tasks.remove(self.task_id).map(|mut entry| {
                if let Err(reason) = entry.lifecycle.apply(TaskLifecycleEvent::AbortCleanup) {
                    tracing::debug!(
                        task_id = self.task_id,
                        reason,
                        "launch abort transition skipped"
                    );
                }
                let mut rec = lock_or_recover(&entry.snapshot, "bg_task_launch_abort_snap");
                rec.status = BackgroundTaskStatus::Killed;
                rec.finished_at_ms = Some(utc_now_unix_ms());
                rec.clone()
            })
        };
        if self.persisted.load(Ordering::SeqCst)
            && let Some(rec) = killed_rec
        {
            let storage = Arc::clone(&self.manager.storage);
            let events_tx = self.manager.events_tx.clone();
            let persist = move || {
                if note_write(
                    "bg_task_launch_abort",
                    storage.upsert_background_task(rec.clone()),
                ) == Some(true)
                {
                    emit(&events_tx, EngineEvent::BackgroundTaskUpdated { task: rec });
                }
            };
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                drop(crate::task_spawn::spawn_blocking_on_erased(
                    &handle, persist,
                ));
            } else {
                persist();
            }
        }
    }
}

pub(super) async fn persist_initial_and_emit_async(
    manager: &BackgroundTaskManager,
    record: BackgroundTaskRecord,
    aborted: Arc<AtomicBool>,
    persisted: Arc<AtomicBool>,
) {
    let to_persist = record.clone();
    let res = crate::off_worker::off_worker(&manager.storage, move |s| {
        if aborted.load(Ordering::SeqCst) {
            return Ok(false);
        }
        let inserted = s.upsert_background_task(to_persist.clone())?;
        persisted.store(inserted, Ordering::SeqCst);
        if aborted.load(Ordering::SeqCst) {
            if inserted {
                let mut killed = to_persist;
                killed.status = BackgroundTaskStatus::Killed;
                killed.finished_at_ms = Some(utc_now_unix_ms());
                if !s.upsert_background_task(killed)? {
                    tracing::debug!("launch abort kill skipped for already terminal row");
                }
            }
            return Ok(false);
        }
        Ok(inserted)
    })
    .await;
    if note_write("bg_task_upsert", res) == Some(true) {
        emit(
            &manager.events_tx,
            EngineEvent::BackgroundTaskUpdated { task: record },
        );
    }
}

/// Guarantees process-tree termination and registry cleanup if a supervisor future is aborted.
pub(super) struct SupervisorDropGuard {
    pub(super) state: Arc<Mutex<ManagerState>>,
    pub(super) task_id: String,
    pub(super) containment: Option<ChildContainment>,
    pub(super) armed: bool,
}

impl SupervisorDropGuard {
    pub(super) fn disarm(&mut self) {
        self.armed = false;
    }

    pub(super) fn kill_tree(&self) {
        if let Some(ref containment) = self.containment
            && !containment.kill_tree()
        {
            tracing::debug!(
                task_id = %self.task_id,
                "background task had no containment tree to terminate"
            );
        }
    }

    pub(super) fn release_containment(&mut self) {
        drop(self.containment.take());
    }
}

impl Drop for SupervisorDropGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.kill_tree();
        self.release_containment();
        let mut guard = lock_or_recover(&self.state, "bg_task_abort_cleanup");
        if let Some(mut entry) = guard.tasks.remove(&self.task_id) {
            if let Err(reason) = entry.lifecycle.apply(TaskLifecycleEvent::AbortCleanup) {
                tracing::debug!(task_id = %self.task_id, reason, "abort cleanup transition skipped");
            }
            let mut rec = lock_or_recover(&entry.snapshot, "bg_task_abort_snap");
            rec.status = BackgroundTaskStatus::Killed;
            rec.finished_at_ms = Some(utc_now_unix_ms());
        }
    }
}
