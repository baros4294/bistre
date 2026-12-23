//! Phase 4 `InProcessEngine` subagent control, worktree conflict resolution, and skill-state RPCs.

use std::{path::PathBuf, sync::Arc, sync::atomic::AtomicBool};

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus,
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
    status: RunStatus,
    flags: (bool, bool),
    unified_diff: Option<String>,
    message: String,
) -> WorktreeConflictResult {
    WorktreeConflictResult {
        sub_run_id,
        status,
        applied: flags.0,
        discarded: flags.1,
        unified_diff,
        message,
    }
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
        let st = &self.storage;
        let resume_env = if request.action == SubagentControlAction::Continue {
            let run = st
                .get_agent_run(&request.sub_run_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            Some(self.build_subagent_resume_env(&run.thread_id)?)
        } else {
            None
        };
        control::control_subagent(
            st,
            &self.events_tx,
            &self.subagent_registry,
            &self.bg_tasks,
            resume_env,
            control::ControlActor::User,
            request,
        )
    }

    fn build_subagent_resume_env(&self, thread_id: &str) -> BistreResult<SubagentResumeEnv> {
        let prepared = self.prepare_thread_turn(thread_id)?;
        let services = self.stream_services(&Arc::new(Notify::new()))?;
        let catalog = crate::agent_tools::resolve_active_tool_catalog(
            &self.storage,
            Some(&prepared.thread.id),
            prepared.thread.mode,
        )?;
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
        let st = &self.storage;
        let run = st
            .get_agent_run(sub_run_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let roots = crate::projects::workspace_roots_for(st, Some(&run.thread_id))?;
        let repo_root = match roots.first().cloned() {
            Some(root) => root,
            None if fallback_data_dir => self.data_dir.clone(),
            None => return Err(crate::tool_spill::err_not_found("no_workspace")),
        };
        let wt_dir = run
            .worktree_path
            .as_deref()
            .filter(|p| !p.trim().is_empty())
            .map_or_else(
                || {
                    self.data_dir
                        .join(worktree::SUBAGENT_WORKTREES_DIR)
                        .join(format!("wt-{sub_run_id}"))
                },
                PathBuf::from,
            );
        let state = worktree::SubagentWorktreeState::new(
            sub_run_id,
            &repo_root,
            &wt_dir,
            run.base_commit_sha.clone(),
            true,
        );
        Ok((run, state))
    }

    #[expect(
        clippy::option_option,
        reason = "Tri-state conflict_diff patch: None = preserve, Some(None) = clear, Some(Some(diff)) = set."
    )]
    fn emit_subagent_status(
        &self,
        sub_run_id: &str,
        status: RunStatus,
        stop_reason: Option<&str>,
        conflict_diff: Option<Option<String>>,
    ) -> BistreResult<()> {
        let updated = self.storage.update_agent_run(
            sub_run_id.to_owned(),
            bistre_storage::AgentRunUpdate {
                status: Some(status),
                stop_reason: stop_reason.map(|s| Some(s.to_owned())),
                conflict_diff,
                ..bistre_storage::AgentRunUpdate::default()
            },
        )?;
        emit(
            &self.events_tx,
            EngineEvent::RunStateChanged { run: updated },
        );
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
        let need_id =
            || sub_run_id.ok_or_else(|| crate::tool_spill::err_invalid("missing_sub_run_id"));
        match action.trim().to_ascii_lowercase().as_str() {
            "apply" => self.apply_subagent_worktree_inner(need_id()?).await,
            "discard" => self.discard_subagent_worktree_inner(need_id()?).await,
            "diff" => self.get_subagent_conflict_diff_inner(need_id()?).await,
            "gc" => Ok(wt_result(
                String::new(),
                RunStatus::Completed,
                (false, true),
                None,
                self.gc_subagent_worktrees().await?.to_string(),
            )),
            _ => Err(crate::tool_spill::err_invalid("unknown_worktree_action")),
        }
    }

    async fn get_subagent_conflict_diff_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        let (run, state) = self.resolve_subagent_worktree(&sub_run_id, true)?;
        let unified_diff =
            if let Some(saved) = run.conflict_diff.clone().filter(|d| !d.trim().is_empty()) {
                Some(saved)
            } else {
                worktree::compute_worktree_diff(&state).await?
            };
        Ok(wt_result(
            sub_run_id,
            run.status,
            (false, false),
            unified_diff,
            "Loaded subagent conflict diff.".to_owned(),
        ))
    }

    async fn apply_subagent_worktree_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        let (_, state) = self.resolve_subagent_worktree(&sub_run_id, false)?;
        let (src, wt) = (
            std::path::Path::new(&state.source_root),
            std::path::Path::new(&state.worktree_path),
        );
        let (diff, msg) = match worktree::apply_worktree_diff(&state).await? {
            worktree::WorktreeApplyOutcome::Clean { unified_diff } => {
                (Some(unified_diff), "Applied subagent worktree diff.")
            }
            worktree::WorktreeApplyOutcome::NoChanges => (None, "No changes to apply."),
            worktree::WorktreeApplyOutcome::ConflictPreserved {
                unified_diff,
                reason,
            } => {
                self.emit_subagent_status(
                    &sub_run_id,
                    RunStatus::ConflictPreserved,
                    None,
                    Some(Some(unified_diff.clone())),
                )?;
                return Ok(wt_result(
                    sub_run_id,
                    RunStatus::ConflictPreserved,
                    (false, false),
                    Some(unified_diff),
                    reason,
                ));
            }
        };
        worktree::cleanup_subagent_worktree(src, wt).await?;
        self.emit_subagent_status(&sub_run_id, RunStatus::Completed, None, Some(None))?;
        Ok(wt_result(
            sub_run_id,
            RunStatus::Completed,
            (true, false),
            diff,
            msg.to_owned(),
        ))
    }

    async fn discard_subagent_worktree_inner(
        &self,
        sub_run_id: String,
    ) -> BistreResult<WorktreeConflictResult> {
        let (_, state) = self.resolve_subagent_worktree(&sub_run_id, true)?;
        worktree::cleanup_subagent_worktree(
            std::path::Path::new(&state.source_root),
            std::path::Path::new(&state.worktree_path),
        )
        .await?;
        self.emit_subagent_status(
            &sub_run_id,
            RunStatus::Cancelled,
            Some("worktree_discarded"),
            Some(None),
        )?;
        Ok(wt_result(
            sub_run_id,
            RunStatus::Cancelled,
            (false, true),
            None,
            "Discarded subagent worktree.".to_owned(),
        ))
    }
}
