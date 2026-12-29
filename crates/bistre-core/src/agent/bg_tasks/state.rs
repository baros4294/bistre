//! In-memory state, bounded queues, and error helpers for [`super::BackgroundTaskManager`].

use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
};

use bistre_protocol::{BackgroundTaskRecord, BistreError};
use tokio::sync::{Notify, mpsc, oneshot};

use super::lifecycle::{CompletedWakeup, TaskLifecycleMachine};
use crate::agent::bg_task_io::MAX_TAIL_BYTES;

/// Maximum buffered completed wakeups retained per thread.
#[cfg(feature = "desktop-host")]
const MAX_QUEUED_WAKEUPS_PER_THREAD: usize = 64;
/// Maximum UTF-8 bytes accepted in one `send_input_for_thread` call (`64 KiB`).
pub(super) const MAX_STDIN_BYTES: usize = 64 * 1024;
/// Maximum UTF-8 bytes returned from `read_task_output` (`4 * MAX_TAIL_BYTES`).
pub(super) const MAX_TASK_OUTPUT_TAIL_BYTES: usize = MAX_TAIL_BYTES * 4;

pub(super) struct LiveTaskEntry {
    pub(super) thread_id: String,
    pub(super) is_daemon: bool,
    pub(super) lifecycle: TaskLifecycleMachine,
    pub(super) kill_tx: Option<oneshot::Sender<()>>,
    pub(super) stdin_tx: Option<mpsc::Sender<Vec<u8>>>,
    pub(super) snapshot: Arc<Mutex<BackgroundTaskRecord>>,
}

#[derive(Default)]
pub(super) struct ManagerState {
    pub(super) tasks: HashMap<String, LiveTaskEntry>,
    pub(super) wakeups: HashMap<String, VecDeque<CompletedWakeup>>,
    pub(super) notifiers: HashMap<String, Arc<Notify>>,
    pub(super) thread_epochs: HashMap<String, u64>,
}

impl ManagerState {
    pub(super) fn ensure_notifier(&mut self, thread_id: &str) -> Arc<Notify> {
        Arc::clone(
            self.notifiers
                .entry(thread_id.to_owned())
                .or_insert_with(|| Arc::new(Notify::new())),
        )
    }

    #[cfg(feature = "desktop-host")]
    pub(super) fn ensure_thread_epoch(&mut self, thread_id: &str) -> u64 {
        *self.thread_epochs.entry(thread_id.to_owned()).or_insert(0)
    }

    #[cfg(feature = "desktop-host")]
    pub(super) fn current_thread_epoch(&self, thread_id: &str) -> u64 {
        self.thread_epochs.get(thread_id).copied().unwrap_or(0)
    }

    pub(super) fn advance_thread_epoch(&mut self, thread_id: &str) {
        let entry = self.thread_epochs.entry(thread_id.to_owned()).or_insert(0);
        *entry = entry.saturating_add(1);
    }

    pub(super) fn advance_all_thread_epochs(&mut self) {
        for epoch in self.thread_epochs.values_mut() {
            *epoch = epoch.saturating_add(1);
        }
        for task in self.tasks.values() {
            self.thread_epochs
                .entry(task.thread_id.clone())
                .or_insert(1);
        }
    }

    #[cfg(feature = "desktop-host")]
    pub(super) fn push_wakeup(
        &mut self,
        thread_id: &str,
        wakeup: CompletedWakeup,
    ) -> Option<Arc<Notify>> {
        let queue = self.wakeups.entry(thread_id.to_owned()).or_default();
        if queue.len() >= MAX_QUEUED_WAKEUPS_PER_THREAD {
            let _dropped = queue.pop_front();
        }
        queue.push_back(wakeup);
        self.notifiers.get(thread_id).cloned()
    }
}

pub(super) fn thread_mismatch_err() -> BistreError {
    crate::tool_spill::err_tier("task_thread_mismatch")
}

pub(super) fn task_not_running_err() -> BistreError {
    crate::tool_spill::err_not_found("task_not_running")
}

pub(super) fn stdin_too_large_err() -> BistreError {
    crate::tool_spill::err_invalid("task_stdin_too_large")
}

pub(super) fn send_kills(killers: Vec<oneshot::Sender<()>>, reason: &str) {
    for tx in killers {
        if tx.send(()).is_err() {
            tracing::debug!("{reason}");
        }
    }
}
