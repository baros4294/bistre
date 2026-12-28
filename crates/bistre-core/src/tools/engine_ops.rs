//! Engine-level workspace rewind preview, execution, and active-run guards.

#[cfg(feature = "desktop-host")]
use std::{collections::HashSet, path::PathBuf};

#[cfg(feature = "desktop-host")]
use bistre_protocol::BistreError;
#[cfg(feature = "desktop-host")]
use bistre_protocol::DiagnosticKey;
use bistre_protocol::{
    BistreResult, RewindExecutionResult, RewindMode, RewindPreview, RewindTarget,
};
#[cfg(feature = "desktop-host")]
use bistre_storage::StorageHandle;

#[cfg(feature = "desktop-host")]
use crate::tools;
use crate::{BoxFuture, InProcessEngine};

#[cfg(feature = "desktop-host")]
fn rewind_workspace_roots(storage: &StorageHandle, workspace_root: &str) -> Vec<PathBuf> {
    let trimmed = workspace_root.trim();
    if trimmed.is_empty() || crate::net::is_windows_unc_path(trimmed) {
        return Vec::new();
    }
    let mut roots = vec![PathBuf::from(trimmed)];
    for extra in crate::agent_context::load_workspace_roots(storage) {
        if !roots.iter().any(|r| r == &extra) {
            roots.push(extra);
        }
    }
    roots
}

/// Companion RPC table for [`EngineRewindClient`] methods dispatched over daemon IPC.
macro_rules! with_rewind_rpc_table {
    ($cb:ident) => {
        $cb! {
            Work Mutating Json fn rewind_checkpoint(workspace_root: String, checkpoint_id: String) -> String;
            Work Idempotent BinExtra fn preview_rewind(thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget) -> bistre_protocol::RewindPreview;
            Reply Idempotent Json fn get_checkpoint_diff(workspace_root: String, checkpoint_id: String) -> Option<String>;
            Work Mutating BinExtra fn execute_rewind(thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget, mode: bistre_protocol::RewindMode, overwrite_conflict_paths: Vec<String>, skip_paths: Vec<String>) -> bistre_protocol::RewindExecutionResult;
        }
    };
}
pub(crate) use with_rewind_rpc_table;

macro_rules! rewind_trait {
    ($($wait:ident $mutability:ident $wire:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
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

#[cfg(feature = "desktop-host")]
impl EngineRewindClient for InProcessEngine {
    rewind_impl! {
        self.rewind_checkpoint(workspace_root: String, checkpoint_id: String) -> String => { let cp_id = checkpoint_id.clone(); let cp = crate::off_worker::off_worker(&self.storage, move |s| s.get_workspace_checkpoint(&cp_id)?.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))).await?; self.ensure_no_active_run(&cp.thread_id)?; let rel = crate::off_worker::off_worker(&self.storage, move |s| { let roots = rewind_workspace_roots(s, &workspace_root); tools::tool_rewind_checkpoint(s, &roots, &checkpoint_id) }).await?; self.read_ledger.invalidate_path(&rel); Ok(rel) };
        self.preview_rewind(thread_id: String, workspace_root: String, target: RewindTarget) -> RewindPreview => { let active = self.has_active_run_on_thread(&thread_id); crate::off_worker::off_worker(&self.storage, move |s| { let roots = rewind_workspace_roots(s, &workspace_root); tools::rewind::preview_workspace_rewind(s, &roots, &thread_id, &target, active) }).await };
        self.get_checkpoint_diff(workspace_root: String, checkpoint_id: String) -> Option<String> => crate::off_worker::off_worker(&self.storage, move |s| { let roots = rewind_workspace_roots(s, &workspace_root); tools::rewind::checkpoint_forward_diff(s, &roots, &checkpoint_id) }).await;
        self.execute_rewind(thread_id: String, workspace_root: String, target: RewindTarget, mode: RewindMode, overwrite_conflict_paths: Vec<String>, skip_paths: Vec<String>) -> RewindExecutionResult => { if mode == RewindMode::Unknown { return Err(crate::tool_spill::err_invalid("unsupported_rewind_mode")); } self.ensure_no_active_run(&thread_id)?; let mut res = if mode == RewindMode::ConversationOnly { RewindExecutionResult::default() } else { let (tid, tgt) = (thread_id.clone(), target.clone()); let (ov, sk): (HashSet<_>, HashSet<_>) = (overwrite_conflict_paths.into_iter().collect(), skip_paths.into_iter().collect()); let (rw, touched) = crate::off_worker::off_worker(&self.storage, move |s| { let roots = rewind_workspace_roots(s, &workspace_root); Ok(tools::rewind::execute_workspace_rewind_tracked(s, &roots, &tid, &tgt, &ov, &sk)) }).await?; for rel in &touched { self.read_ledger.invalidate_path(rel); } rw? }; if mode != RewindMode::CodeOnly && let RewindTarget::Turn { node_id } = target { crate::off_worker::off_worker(&self.storage, move |s| s.delete_from_node(thread_id, node_id)).await?; res.conversation_rewound = true; } Ok(res) };
    }
}

#[cfg(not(feature = "desktop-host"))]
impl EngineRewindClient for InProcessEngine {
    rewind_impl! {
        self.rewind_checkpoint(_workspace_root: String, _checkpoint_id: String) -> String => Err(crate::tool_spill::err_invalid("workspace_rewind_unsupported"));
        self.preview_rewind(_thread_id: String, _workspace_root: String, _target: RewindTarget) -> RewindPreview => Err(crate::tool_spill::err_invalid("workspace_rewind_unsupported"));
        self.get_checkpoint_diff(_workspace_root: String, _checkpoint_id: String) -> Option<String> => Err(crate::tool_spill::err_invalid("workspace_rewind_unsupported"));
        self.execute_rewind(thread_id: String, _workspace_root: String, target: RewindTarget, mode: RewindMode, _overwrite_conflict_paths: Vec<String>, _skip_paths: Vec<String>) -> RewindExecutionResult => {
            if mode == RewindMode::Unknown {
                return Err(crate::tool_spill::err_invalid("unsupported_rewind_mode"));
            }
            self.ensure_no_active_run(&thread_id)?;
            if mode != RewindMode::ConversationOnly {
                return Err(crate::tool_spill::err_invalid("workspace_rewind_unsupported"));
            }
            let mut res = RewindExecutionResult::default();
            if let RewindTarget::Turn { node_id } = target {
                crate::off_worker::off_worker(&self.storage, move |s| {
                    s.delete_from_node(thread_id, node_id)
                })
                .await?;
                res.conversation_rewound = true;
            }
            Ok(res)
        };
    }
}

impl InProcessEngine {
    fn has_active_run_on_thread(&self, thread_id: &str) -> bool {
        self.run_registry.is_active(thread_id)
    }

    fn ensure_no_active_run(&self, thread_id: &str) -> BistreResult<()> {
        (!self.has_active_run_on_thread(thread_id))
            .then_some(())
            .ok_or_else(|| crate::tool_spill::err_running("rewind_active_run"))
    }
}
