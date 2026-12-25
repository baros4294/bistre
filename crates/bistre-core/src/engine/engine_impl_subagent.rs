//! Phase 4 `InProcessEngine` subagent control, worktree conflict resolution, and skill-state RPCs.

use std::{sync::Arc, sync::atomic::AtomicBool};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus as S, SkillStateEntry,
    SubagentControlAction, SubagentControlRequest, SubagentControlResult, SubagentInspectMode,
    SubagentTranscriptSlice, ToolApprovalDecision, WorktreeConflictResult, WorktreePreviewResult,
    lock_or_recover,
};
use tokio::sync::Notify;

use super::engine_impl::async_methods;
use crate::{
    BoxFuture, InProcessEngine,
    agent::subagent::{control, runtime::SubagentResumeEnv, worktree, worktree_ops},
    events::emit,
    off_worker::off_worker,
};

impl InProcessEngine {
    async_methods! {
        self.list_subagent_transcript(sub_run_id: String, cursor: Option<u32>, mode: SubagentInspectMode, step_range: Option<(u32, u32)>, max_chars: Option<u32>) -> SubagentTranscriptSlice => off_worker(&self.storage, move |s| control::list_subagent_transcript(s, &sub_run_id, cursor, mode, step_range, max_chars)).await;
        self.control_subagent(request: SubagentControlRequest) -> SubagentControlResult => self.control_subagent_user(&request);
        self.respond_tool_approval_scoped(thread_id: String, run_id: String, call_id: String, decision: ToolApprovalDecision) -> bool => self.respond_tool_approval(thread_id, run_id, call_id, decision.into()).await;
        self.gc_subagent_worktrees() -> u32 => worktree::gc_expired_subagent_worktrees(&self.storage, &self.data_dir, std::time::Duration::from_hours(24)).await;
        self.list_skills_state(thread_id: Option<String>) -> Vec<SkillStateEntry> => { let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| { let roots = crate::agent_context::workspace_roots_for(s, thread_id.as_deref()); crate::context::skills::list_skills_state(s, &dir, &roots, thread_id.as_deref()) }).await };
        self.set_skill_enabled(slug: String, enabled: bool, thread_id: Option<String>) -> SkillStateEntry => { let (dir, tx) = (self.data_dir.clone(), self.events_tx.clone()); off_worker(&self.storage, move |s| { let roots = crate::agent_context::workspace_roots_for(s, thread_id.as_deref()); let u = crate::context::skills::set_skill_enabled(s, &dir, &roots, &slug, enabled, thread_id.as_deref())?; emit(&tx, EngineEvent::ContextStateInvalidated { thread_id, domain: "skills".to_owned() }); Ok(u) }).await };
        self.preview_subagent_worktree(sub_run_id: String) -> WorktreePreviewResult => worktree_ops::preview_subagent_worktree(&self.storage, &self.data_dir, sub_run_id).await;
        self.manage_subagent_worktree(action: String, sub_run_id: Option<String>) -> WorktreeConflictResult => self.manage_subagent_worktree_inner(&action, sub_run_id).await;
        self.get_subagent_conflict_diff(sub_run_id: String) -> WorktreeConflictResult => worktree_ops::get_subagent_conflict_diff(&self.storage, &self.data_dir, sub_run_id).await;
        self.apply_subagent_worktree(sub_run_id: String) -> WorktreeConflictResult => worktree_ops::apply_subagent_worktree(&self.storage, &self.events_tx, &self.subagent_scheduler, &self.data_dir, sub_run_id).await;
        self.discard_subagent_worktree(sub_run_id: String) -> WorktreeConflictResult => worktree_ops::discard_subagent_worktree(&self.storage, &self.events_tx, &self.subagent_scheduler, &self.data_dir, sub_run_id).await;
    }

    fn control_subagent_user(
        &self,
        request: &SubagentControlRequest,
    ) -> BistreResult<SubagentControlResult> {
        let resume_env = (request.action == SubagentControlAction::Continue)
            .then(|| {
                let run = self
                    .storage
                    .get_agent_run(&request.sub_run_id)?
                    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
                self.build_subagent_resume_env(&run.thread_id)
            })
            .transpose()?;
        control::control_subagent(
            &self.storage,
            &self.events_tx,
            &self.subagent_registry,
            &self.bg_tasks,
            resume_env,
            control::ControlActor::User,
            request,
        )
    }

    fn build_subagent_resume_env(&self, thread_id: &str) -> BistreResult<SubagentResumeEnv> {
        let prepared = self.prepare_thread_turn(thread_id, (None, None))?;
        let services = self.stream_services(&Arc::new(Notify::new()))?;
        let (tid, mode) = (Some(prepared.thread.id.as_str()), prepared.thread.mode);
        let catalog = crate::agent_tools::resolve_active_tool_catalog(&self.storage, tid, mode)?;
        let parent_cancel_flag = lock_or_recover(&self.cancellations, "cancellations")
            .get(thread_id)
            .cloned()
            .unwrap_or_else(|| Arc::new(AtomicBool::new(false)));
        Ok(SubagentResumeEnv {
            storage: Arc::clone(&self.storage),
            services,
            events_tx: self.events_tx.clone(),
            provider: prepared.provider,
            keys: prepared.api_key,
            model: prepared.model,
            catalog,
            parent_cancel_flag,
        })
    }

    async fn manage_subagent_worktree_inner(
        &self,
        action: &str,
        sub_run_id: Option<String>,
    ) -> BistreResult<WorktreeConflictResult> {
        let need =
            || sub_run_id.ok_or_else(|| crate::tool_spill::err_invalid("missing_sub_run_id"));
        match action.trim().to_ascii_lowercase().as_str() {
            "apply" => {
                worktree_ops::apply_subagent_worktree(
                    &self.storage,
                    &self.events_tx,
                    &self.subagent_scheduler,
                    &self.data_dir,
                    need()?,
                )
                .await
            }
            "discard" => {
                worktree_ops::discard_subagent_worktree(
                    &self.storage,
                    &self.events_tx,
                    &self.subagent_scheduler,
                    &self.data_dir,
                    need()?,
                )
                .await
            }
            "diff" => {
                worktree_ops::get_subagent_conflict_diff(&self.storage, &self.data_dir, need()?)
                    .await
            }
            "gc" => {
                let n = self.gc_subagent_worktrees().await?.to_string();
                Ok(worktree_ops::wt_result(
                    String::new(),
                    S::Completed,
                    (false, true),
                    None,
                    n,
                ))
            }
            _ => Err(crate::tool_spill::err_invalid("unknown_worktree_action")),
        }
    }
}
