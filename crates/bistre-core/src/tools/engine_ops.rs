//! Engine-level workspace rewind preview, execution, and active-run guards.

use std::{collections::HashSet, path::Path};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RewindExecutionResult, RewindMode, RewindPreview,
    RewindTarget, lock_or_recover,
};

use crate::{BoxFuture, InProcessEngine, tools};

/// Companion RPC table for [`EngineRewindClient`] methods dispatched over daemon IPC.
macro_rules! with_rewind_rpc_table {
    ($cb:ident) => {
        $cb! {
            Work Mutating fn rewind_checkpoint(workspace_root: String, checkpoint_id: String) -> String;
            Work Idempotent fn preview_rewind(thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget) -> bistre_protocol::RewindPreview;
            Reply Idempotent fn get_checkpoint_diff(workspace_root: String, checkpoint_id: String) -> Option<String>;
            Work Mutating fn execute_rewind(thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget, mode: bistre_protocol::RewindMode, overwrite_conflict_paths: Vec<String>, skip_paths: Vec<String>) -> bistre_protocol::RewindExecutionResult;
        }
    };
}
#[cfg(feature = "desktop-ipc")]
pub(crate) use with_rewind_rpc_table;

macro_rules! rewind_trait {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        #[expect(clippy::too_many_arguments, reason = "Matches JSON-RPC wire signature for execute_rewind.")]
        pub trait EngineRewindClient: Send + Sync { $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>>;)* }
    };
}
with_rewind_rpc_table!(rewind_trait);

macro_rules! rewind_impl {
    ($($this:ident . $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty => $body:expr;)*) => {
        $(fn $name(&$this $(, $arg: $ty)*) -> BoxFuture<'_, BistreResult<$ret>> { Box::pin(async move { $body }) })*
    };
}

impl EngineRewindClient for InProcessEngine {
    rewind_impl! {
        self.rewind_checkpoint(workspace_root: String, checkpoint_id: String) -> String => { let cp = self.storage.get_workspace_checkpoint(&checkpoint_id)?.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?; self.ensure_no_active_run(&cp.thread_id)?; let rel = tools::tool_rewind_checkpoint(&self.storage, Path::new(&workspace_root), &checkpoint_id)?; self.read_ledger.invalidate_path(&rel); Ok(rel) };
        self.preview_rewind(thread_id: String, workspace_root: String, target: RewindTarget) -> RewindPreview => { let active = self.has_active_run_on_thread(&thread_id); crate::off_worker::off_worker(&self.storage, move |s| tools::rewind::preview_workspace_rewind(s, Path::new(&workspace_root), &thread_id, &target, active)).await };
        self.get_checkpoint_diff(workspace_root: String, checkpoint_id: String) -> Option<String> => crate::off_worker::off_worker(&self.storage, move |s| tools::rewind::checkpoint_forward_diff(s, Path::new(&workspace_root), &checkpoint_id)).await;
        self.execute_rewind(thread_id: String, workspace_root: String, target: RewindTarget, mode: RewindMode, overwrite_conflict_paths: Vec<String>, skip_paths: Vec<String>) -> RewindExecutionResult => { if mode == RewindMode::Unknown { return Err(crate::tool_spill::err_invalid("unsupported_rewind_mode")); } self.ensure_no_active_run(&thread_id)?; let mut res = if mode == RewindMode::ConversationOnly { RewindExecutionResult::default() } else { let (tid, tgt) = (thread_id.clone(), target.clone()); let (ov, sk): (HashSet<_>, HashSet<_>) = (overwrite_conflict_paths.into_iter().collect(), skip_paths.into_iter().collect()); let (rw, touched) = crate::off_worker::off_worker(&self.storage, move |s| Ok(tools::rewind::execute_workspace_rewind_tracked(s, Path::new(&workspace_root), &tid, &tgt, &ov, &sk))).await?; for rel in &touched { self.read_ledger.invalidate_path(rel); } rw? }; if mode != RewindMode::CodeOnly && let RewindTarget::Turn { node_id } = target { self.storage.delete_from_node(thread_id, node_id)?; res.conversation_rewound = true; } Ok(res) };
    }
}

impl InProcessEngine {
    fn has_active_run_on_thread(&self, thread_id: &str) -> bool {
        lock_or_recover(&self.cancellations, "cancellations").contains_key(thread_id)
    }

    fn ensure_no_active_run(&self, thread_id: &str) -> BistreResult<()> {
        (!self.has_active_run_on_thread(thread_id))
            .then_some(())
            .ok_or_else(|| crate::tool_spill::err_running("rewind_active_run"))
    }
}
