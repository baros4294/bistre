//! Phase 4 `InProcessEngine` subagent control, worktree conflict resolution, and skill-state RPCs.

use std::{path::Path, path::PathBuf, sync::Arc, sync::atomic::AtomicBool};

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus as S,
    SkillStateEntry, SubagentControlAction, SubagentControlRequest, SubagentControlResult,
    SubagentInspectMode, SubagentTranscriptSlice, ToolApprovalDecision, WorktreeConflictResult,
    WorktreePreviewResult,
};
use tokio::sync::Notify;

use super::engine_impl::async_methods;
use crate::{
    BoxFuture, InProcessEngine,
    agent::subagent::{control, runtime::SubagentResumeEnv, worktree},
    events::emit,
    off_worker::off_worker,
};

fn wt_result(
    sub_run_id: String,
    status: S,
    (applied, discarded): (bool, bool),
    unified_diff: Option<String>,
    message: impl Into<String>,
) -> WorktreeConflictResult {
    WorktreeConflictResult {
        sub_run_id,
        status,
        applied,
        discarded,
        unified_diff,
        message: message.into(),
    }
}

async fn cleanup_wt(state: &worktree::SubagentWorktreeState) -> BistreResult<()> {
    worktree::cleanup_subagent_worktree(
        Path::new(&state.source_root),
        Path::new(&state.worktree_path),
    )
    .await
}

impl InProcessEngine {
    async_methods! {
        self.list_subagent_transcript(sub_run_id: String, cursor: Option<u32>, mode: SubagentInspectMode, step_range: Option<(u32, u32)>, max_chars: Option<u32>) -> SubagentTranscriptSlice => off_worker(&self.storage, move |s| control::list_subagent_transcript(s, &sub_run_id, cursor, mode, step_range, max_chars)).await;
        self.control_subagent(request: SubagentControlRequest) -> SubagentControlResult => self.control_subagent_user(&request);
        self.respond_tool_approval_scoped(thread_id: String, run_id: String, call_id: String, decision: ToolApprovalDecision) -> bool => self.respond_tool_approval(thread_id, run_id, call_id, decision.into()).await;
        self.gc_subagent_worktrees() -> u32 => worktree::gc_expired_subagent_worktrees(&self.storage, &self.data_dir, std::time::Duration::from_hours(24)).await;
        self.list_skills_state(thread_id: Option<String>) -> Vec<SkillStateEntry> => {
            let data_dir = self.data_dir.clone();
            off_worker(&self.storage, move |s| {
                let roots = crate::projects::workspace_roots_for(s, thread_id.as_deref())?;
                crate::context::skills::list_skills_state(s, &data_dir, &roots, thread_id.as_deref())
            }).await
        };
        self.set_skill_enabled(slug: String, enabled: bool, thread_id: Option<String>) -> SkillStateEntry => {
            let (data_dir, events_tx) = (self.data_dir.clone(), self.events_tx.clone());
            off_worker(&self.storage, move |s| {
                let roots = crate::projects::workspace_roots_for(s, thread_id.as_deref())?;
                let updated = crate::context::skills::set_skill_enabled(s, &data_dir, &roots, &slug, enabled, thread_id.as_deref())?;
                emit(&events_tx, EngineEvent::ContextStateInvalidated { thread_id, domain: "skills".to_owned() });
                Ok(updated)
            }).await
        };
        self.preview_subagent_worktree(sub_run_id: String) -> WorktreePreviewResult => self.preview_subagent_worktree_inner(sub_run_id).await;
        self.manage_subagent_worktree(action: String, sub_run_id: Option<String>) -> WorktreeConflictResult => self.manage_subagent_worktree_inner(&action, sub_run_id).await;
        self.get_subagent_conflict_diff(sub_run_id: String) -> WorktreeConflictResult => self.get_subagent_conflict_diff_inner(sub_run_id).await;
        self.apply_subagent_worktree(sub_run_id: String) -> WorktreeConflictResult => self.apply_subagent_worktree_inner(sub_run_id).await;
        self.discard_subagent_worktree(sub_run_id: String) -> WorktreeConflictResult => self.discard_subagent_worktree_inner(sub_run_id).await;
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
        Ok(SubagentResumeEnv {
            storage: Arc::clone(&self.storage),
            services,
            events_tx: self.events_tx.clone(),
            provider: prepared.provider,
            keys: prepared.api_key,
            model: prepared.model,
            catalog,
            parent_cancel_flag: Arc::new(AtomicBool::new(false)),
        })
    }

    fn resolve_subagent_worktree(
        &self,
        sub_run_id: &str,
        fallback_data_dir: bool,
    ) -> BistreResult<(AgentRunRecord, worktree::SubagentWorktreeState)> {
        let run = self
            .storage
            .get_agent_run(sub_run_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let roots = crate::projects::workspace_roots_for(&self.storage, Some(&run.thread_id))?;
        let repo_root = match roots.first().cloned() {
            Some(root) => root,
            None if fallback_data_dir => self.data_dir.clone(),
            None => return Err(crate::tool_spill::err_not_found("no_workspace")),
        };
        let default_wt = || {
            self.data_dir
                .join(worktree::SUBAGENT_WORKTREES_DIR)
                .join(format!("wt-{sub_run_id}"))
        };
        let wt_dir = run
            .worktree_path
            .as_deref()
            .filter(|p| !p.trim().is_empty())
            .map_or_else(default_wt, PathBuf::from);
        let state = worktree::SubagentWorktreeState {
            sub_run_id: sub_run_id.to_owned(),
            source_root: repo_root.display().to_string(),
            worktree_path: wt_dir.display().to_string(),
            base_commit_sha: worktree::require_base_commit_sha(run.base_commit_sha.as_deref())?,
        };
        Ok((run, state))
    }

    #[expect(
        clippy::option_option,
        reason = "Tri-state conflict_diff patch: None = preserve, Some(None) = clear, Some(Some(diff)) = set."
    )]
    fn emit_subagent_status(
        &self,
        sub_run_id: &str,
        status: S,
        stop_reason: Option<&str>,
        conflict_diff: Option<Option<String>>,
    ) -> BistreResult<()> {
        let patch = bistre_storage::AgentRunUpdate {
            status: Some(status),
            stop_reason: stop_reason.map(str::to_owned).map(Some),
            conflict_diff,
            ..bistre_storage::AgentRunUpdate::default()
        };
        let run = crate::engine::run_machine::transitions::transition_agent_run(
            &self.storage,
            sub_run_id,
            patch,
        )?;
        emit(&self.events_tx, EngineEvent::RunStateChanged { run });
        Ok(())
    }

    async fn preview_subagent_worktree_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreePreviewResult> {
        let (run, state) = self.resolve_subagent_worktree(&sub_run_id, true)?;
        let preview = worktree::preview_worktree_diff(&state).await?;
        Ok(WorktreePreviewResult {
            sub_run_id,
            status: run.status,
            unified_diff: preview.unified_diff,
            files_changed: preview.files_changed,
            worktree_path: Some(state.worktree_path),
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
            "apply" => self.apply_subagent_worktree_inner(need()?).await,
            "discard" => self.discard_subagent_worktree_inner(need()?).await,
            "diff" => self.get_subagent_conflict_diff_inner(need()?).await,
            "gc" => {
                let n = self.gc_subagent_worktrees().await?.to_string();
                Ok(wt_result(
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

    async fn get_subagent_conflict_diff_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        let (run, state) = self.resolve_subagent_worktree(&sub_run_id, true)?;
        let diff = match run.conflict_diff.filter(|d| !d.trim().is_empty()) {
            Some(saved) => Some(saved),
            None => Some(worktree::preview_worktree_diff(&state).await?.unified_diff)
                .filter(|d| !d.trim().is_empty()),
        };
        let msg = "Loaded subagent conflict diff.";
        Ok(wt_result(sub_run_id, run.status, (false, false), diff, msg))
    }

    async fn apply_subagent_worktree_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        use worktree::WorktreeApplyOutcome as Outcome;
        let (_, state) = self.resolve_subagent_worktree(&sub_run_id, false)?;
        let (diff, msg) = match worktree::apply_or_check_worktree_diff(&state, true).await? {
            Outcome::Clean { unified_diff } => {
                (Some(unified_diff), "Applied subagent worktree diff.")
            }
            Outcome::NoChanges => (None, "No changes to apply."),
            Outcome::ConflictPreserved {
                unified_diff: d,
                reason,
            } => {
                self.emit_subagent_status(
                    &sub_run_id,
                    S::ConflictPreserved,
                    None,
                    Some(Some(d.clone())),
                )?;
                return Ok(wt_result(
                    sub_run_id,
                    S::ConflictPreserved,
                    (false, false),
                    Some(d),
                    reason,
                ));
            }
        };
        cleanup_wt(&state).await?;
        self.emit_subagent_status(&sub_run_id, S::Completed, None, Some(None))?;
        Ok(wt_result(
            sub_run_id,
            S::Completed,
            (true, false),
            diff,
            msg,
        ))
    }

    async fn discard_subagent_worktree_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        let (_, state) = self.resolve_subagent_worktree(&sub_run_id, true)?;
        cleanup_wt(&state).await?;
        let r = Some("worktree_discarded");
        self.emit_subagent_status(&sub_run_id, S::Cancelled, r, Some(None))?;
        let msg = "Discarded subagent worktree.";
        Ok(wt_result(
            sub_run_id,
            S::Cancelled,
            (false, true),
            None,
            msg,
        ))
    }
}
