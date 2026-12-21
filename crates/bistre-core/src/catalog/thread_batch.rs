//! Atomic batch thread operations on [`InProcessEngine`].

use bistre_protocol::{BistreResult, ThreadPatch, ThreadSummary};

use crate::{BoxFuture, InProcessEngine};

impl InProcessEngine {
    /// Updates thread metadata, revoking cached tool approvals when workspace membership changes.
    pub fn update_thread(
        &self,
        thread_id: String,
        patch: ThreadPatch,
    ) -> BoxFuture<'_, BistreResult<ThreadSummary>> {
        Box::pin(async move {
            let workspace_changed = patch.workspace_id.is_some();
            let updated = self.storage.update_thread(thread_id, patch)?;
            if workspace_changed {
                self.revoke_approvals();
            }
            Ok(updated)
        })
    }
    /// Moves every thread in `thread_ids` into `project_id` (or out of every project with `None`)
    /// in one SQLite transaction, revoking cached tool approvals once after commit.
    pub fn move_threads_to_project_batch(
        &self,
        thread_ids: Vec<String>,
        project_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<u32>> {
        Box::pin(async move {
            let moved = self
                .storage
                .move_threads_to_project_batch(thread_ids, project_id)?;
            if moved > 0 {
                self.revoke_approvals();
            }
            Ok(moved)
        })
    }

    /// Sets `is_pinned` for every thread in `thread_ids` in one SQLite transaction.
    pub fn set_threads_pinned_batch(
        &self,
        thread_ids: Vec<String>,
        is_pinned: bool,
    ) -> BoxFuture<'_, BistreResult<u32>> {
        Box::pin(async move { self.storage.set_threads_pinned_batch(thread_ids, is_pinned) })
    }

    /// Cancels active runs/tasks and deletes every thread in `thread_ids` in one atomic
    /// SQLite transaction with one FTS5 scrub and one forensic WAL truncation pass.
    pub fn delete_threads_batch(
        &self,
        thread_ids: Vec<String>,
    ) -> BoxFuture<'_, BistreResult<u32>> {
        Box::pin(async move { self.delete_threads_batch_inner(thread_ids).await })
    }
}
