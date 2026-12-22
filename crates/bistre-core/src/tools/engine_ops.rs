//! Engine-level workspace rewind preview, execution, and active-run guards.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RewindExecutionResult, RewindMode, RewindPreview,
    RewindTarget, lock_or_recover,
};

use crate::{BoxFuture, InProcessEngine, tools};

/// Workspace rewind preview and execution operations implemented by every `EngineClient`.
pub trait EngineRewindClient: Send + Sync {
    fn rewind_checkpoint(
        &self,
        workspace_root: String,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<String>>;
    fn preview_rewind(
        &self,
        thread_id: String,
        workspace_root: String,
        target: RewindTarget,
    ) -> BoxFuture<'_, BistreResult<RewindPreview>>;
    fn get_checkpoint_diff(
        &self,
        workspace_root: String,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<String>>>;
    #[expect(
        clippy::too_many_arguments,
        reason = "Matches JSON-RPC wire signature for execute_rewind."
    )]
    fn execute_rewind(
        &self,
        thread_id: String,
        workspace_root: String,
        target: RewindTarget,
        mode: RewindMode,
        overwrite_conflict_paths: Vec<String>,
        skip_paths: Vec<String>,
    ) -> BoxFuture<'_, BistreResult<RewindExecutionResult>>;
}

/// Companion RPC table for [`EngineRewindClient`] methods dispatched over daemon IPC.
macro_rules! with_rewind_rpc_table {
    ($cb:ident) => {
        $cb! {
            Work Mutating fn rewind_checkpoint(
                workspace_root: String, checkpoint_id: String,
            ) -> String;
            Work Idempotent fn preview_rewind(
                thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget,
            ) -> bistre_protocol::RewindPreview;
            Reply Idempotent fn get_checkpoint_diff(
                workspace_root: String, checkpoint_id: String,
            ) -> Option<String>;
            Work Mutating fn execute_rewind(
                thread_id: String, workspace_root: String, target: bistre_protocol::RewindTarget,
                mode: bistre_protocol::RewindMode, overwrite_conflict_paths: Vec<String>,
                skip_paths: Vec<String>,
            ) -> bistre_protocol::RewindExecutionResult;
        }
    };
}
pub(crate) use with_rewind_rpc_table;

macro_rules! rewind_rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        pub(crate) async fn dispatch_rewind_rpc(
            engine: &dyn crate::EngineClient,
            method: &str,
            params: serde_json::Value,
        ) -> BistreResult<serde_json::Value> {
            use crate::engine::engine_rpc::{parse_params, to_payload};
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    to_payload(&engine.$name($($arg),*).await?)
                })*
                _ => Err(BistreError::with_detail(DiagnosticKey::InvalidInput, "unknown_rpc_method")),
            }
        }
    };
}
with_rewind_rpc_table!(rewind_rpc_dispatch);

impl EngineRewindClient for InProcessEngine {
    fn rewind_checkpoint(
        &self,
        workspace_root: String,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let cp = self
                .storage
                .get_workspace_checkpoint(&checkpoint_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            self.ensure_no_active_run(&cp.thread_id)?;
            let rel_path = tools::tool_rewind_checkpoint(
                &self.storage,
                Path::new(&workspace_root),
                &checkpoint_id,
            )?;
            self.read_ledger.invalidate_path(&rel_path);
            Ok(rel_path)
        })
    }

    fn preview_rewind(
        &self,
        thread_id: String,
        workspace_root: String,
        target: RewindTarget,
    ) -> BoxFuture<'_, BistreResult<RewindPreview>> {
        Box::pin(async move {
            let active = self.has_active_run_on_thread(&thread_id);
            let storage = Arc::clone(&self.storage);
            crate::off_worker::blocking(move || {
                tools::rewind::preview_workspace_rewind(
                    &storage,
                    Path::new(&workspace_root),
                    &thread_id,
                    &target,
                    active,
                )
            })
            .await
        })
    }

    fn get_checkpoint_diff(
        &self,
        workspace_root: String,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<String>>> {
        Box::pin(async move {
            let storage = Arc::clone(&self.storage);
            crate::off_worker::blocking(move || {
                tools::rewind::checkpoint_forward_diff(
                    &storage,
                    Path::new(&workspace_root),
                    &checkpoint_id,
                )
            })
            .await
        })
    }

    fn execute_rewind(
        &self,
        thread_id: String,
        workspace_root: String,
        target: RewindTarget,
        mode: RewindMode,
        overwrite_conflict_paths: Vec<String>,
        skip_paths: Vec<String>,
    ) -> BoxFuture<'_, BistreResult<RewindExecutionResult>> {
        Box::pin(async move {
            self.ensure_no_active_run(&thread_id)?;
            let mut result = if mode == RewindMode::ConversationOnly {
                RewindExecutionResult::default()
            } else {
                let storage = Arc::clone(&self.storage);
                let (tid, ws, tgt) = (thread_id.clone(), workspace_root, target.clone());
                let ov: HashSet<String> = overwrite_conflict_paths.into_iter().collect();
                let sk: HashSet<String> = skip_paths.into_iter().collect();
                crate::off_worker::blocking(move || {
                    tools::rewind::execute_workspace_rewind(
                        &storage,
                        Path::new(&ws),
                        &tid,
                        &tgt,
                        &ov,
                        &sk,
                    )
                })
                .await?
            };
            for rel_path in &result.restored_files {
                self.read_ledger.invalidate_path(rel_path);
            }
            if mode != RewindMode::CodeOnly
                && let RewindTarget::Turn { node_id } = target
            {
                self.storage.delete_from_node(thread_id, node_id)?;
                result.conversation_rewound = true;
            }
            Ok(result)
        })
    }
}

impl InProcessEngine {
    fn has_active_run_on_thread(&self, thread_id: &str) -> bool {
        lock_or_recover(&self.cancellations, "cancellations").contains_key(thread_id)
    }

    fn ensure_no_active_run(&self, thread_id: &str) -> BistreResult<()> {
        if self.has_active_run_on_thread(thread_id) {
            return Err(BistreError::with_detail(
                DiagnosticKey::RuntimeAlreadyRunning,
                "rewind_active_run",
            ));
        }
        Ok(())
    }
}
