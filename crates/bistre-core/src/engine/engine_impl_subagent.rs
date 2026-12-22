//! Phase 4 `InProcessEngine` subagent control, worktree conflict resolution, and skill-state RPCs.

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus,
    SkillStateEntry, SubagentControlAction, SubagentControlRequest, SubagentControlResult,
    SubagentInspectMode, SubagentTranscriptSlice, ToolApprovalDecision, WorktreeConflictResult,
};
use tokio::sync::Notify;

use super::engine_impl::async_methods;
use crate::agent::subagent::{control, runtime::SubagentResumeEnv, worktree};
use crate::events::emit;
use crate::off_worker::off_worker;
use crate::{BoxFuture, InProcessEngine};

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
    }

    fn control_subagent_user(
        &self,
        request: &SubagentControlRequest,
    ) -> BistreResult<SubagentControlResult> {
        let resume_env = if request.action == SubagentControlAction::Continue {
            let run = self
                .storage
                .get_agent_run(&request.sub_run_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            Some(self.build_subagent_resume_env(&run.thread_id)?)
        } else {
            None
        };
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
        let prepared = self.prepare_thread_turn(thread_id)?;
        let wake = Arc::new(Notify::new());
        let services = self.stream_services(&wake)?;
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
    ) -> BistreResult<(AgentRunRecord, PathBuf, PathBuf)> {
        let run = self
            .storage
            .get_agent_run(sub_run_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let roots = crate::projects::workspace_roots_for(&self.storage, Some(&run.thread_id))?;
        let repo_root = match roots.first().cloned() {
            Some(root) => root,
            None if fallback_data_dir => self.data_dir.clone(),
            None => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::StorageNotFound,
                    "no_workspace",
                ));
            }
        };
        let wt_dir = run.worktree_path.as_deref().map_or_else(
            || {
                self.data_dir
                    .join(worktree::SUBAGENT_WORKTREES_DIR)
                    .join(format!("wt-{sub_run_id}"))
            },
            PathBuf::from,
        );
        Ok((run, repo_root, wt_dir))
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

    pub fn manage_subagent_worktree(
        &self,
        action: String,
        sub_run_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        Box::pin(async move {
            let need_id = || {
                sub_run_id.ok_or_else(|| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_sub_run_id")
                })
            };
            match action.trim().to_ascii_lowercase().as_str() {
                "apply" => self.apply_subagent_worktree(need_id()?).await,
                "discard" => self.discard_subagent_worktree(need_id()?).await,
                "diff" => self.get_subagent_conflict_diff(need_id()?).await,
                "gc" => Ok(WorktreeConflictResult {
                    sub_run_id: String::new(),
                    status: RunStatus::Completed,
                    applied: false,
                    discarded: true,
                    unified_diff: None,
                    message: self.gc_subagent_worktrees().await?.to_string(),
                }),
                _ => Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "unknown_worktree_action",
                )),
            }
        })
    }

    pub fn get_subagent_conflict_diff(
        &self,
        sub_run_id: String,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        Box::pin(async move {
            let (run, repo_root, wt_dir) = self.resolve_subagent_worktree(&sub_run_id, true)?;
            let unified_diff =
                if let Some(saved) = run.conflict_diff.clone().filter(|d| !d.trim().is_empty()) {
                    Some(saved)
                } else if std::fs::metadata(&wt_dir).is_ok_and(|m| m.is_dir()) {
                    let state = worktree::SubagentWorktreeState {
                        sub_run_id: sub_run_id.clone(),
                        source_root: repo_root.display().to_string(),
                        worktree_path: wt_dir.display().to_string(),
                        base_commit_sha: run.base_commit_sha.clone(),
                        used_git_worktree: true,
                    };
                    worktree::compute_worktree_diff(&state).await?
                } else {
                    None
                };
            Ok(WorktreeConflictResult {
                sub_run_id,
                status: run.status,
                applied: false,
                discarded: false,
                unified_diff,
                message: "Loaded subagent conflict diff.".to_owned(),
            })
        })
    }

    pub fn apply_subagent_worktree(
        &self,
        sub_run_id: String,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        Box::pin(async move {
            let (run, repo_root, wt_dir) = self.resolve_subagent_worktree(&sub_run_id, false)?;
            let state = worktree::SubagentWorktreeState {
                sub_run_id: sub_run_id.clone(),
                source_root: repo_root.display().to_string(),
                worktree_path: wt_dir.display().to_string(),
                base_commit_sha: run.base_commit_sha,
                used_git_worktree: true,
            };
            let (status, applied, unified_diff, message) =
                match worktree::apply_worktree_diff(&state).await? {
                    worktree::WorktreeApplyOutcome::Clean { unified_diff } => {
                        worktree::cleanup_subagent_worktree(&repo_root, &wt_dir).await?;
                        self.emit_subagent_status(
                            &sub_run_id,
                            RunStatus::Completed,
                            None,
                            Some(None),
                        )?;
                        (
                            RunStatus::Completed,
                            true,
                            Some(unified_diff),
                            "Applied subagent worktree diff.".to_owned(),
                        )
                    }
                    worktree::WorktreeApplyOutcome::NoChanges => {
                        worktree::cleanup_subagent_worktree(&repo_root, &wt_dir).await?;
                        self.emit_subagent_status(
                            &sub_run_id,
                            RunStatus::Completed,
                            None,
                            Some(None),
                        )?;
                        (
                            RunStatus::Completed,
                            true,
                            None,
                            "No changes to apply.".to_owned(),
                        )
                    }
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
                        (
                            RunStatus::ConflictPreserved,
                            false,
                            Some(unified_diff),
                            reason,
                        )
                    }
                };
            Ok(WorktreeConflictResult {
                sub_run_id,
                status,
                applied,
                discarded: false,
                unified_diff,
                message,
            })
        })
    }

    pub fn discard_subagent_worktree(
        &self,
        sub_run_id: String,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        Box::pin(async move {
            let (_run, repo_root, wt_dir) = self.resolve_subagent_worktree(&sub_run_id, true)?;
            worktree::discard_subagent_worktree(&repo_root, &wt_dir).await?;
            self.emit_subagent_status(
                &sub_run_id,
                RunStatus::Cancelled,
                Some("worktree_discarded"),
                Some(None),
            )?;
            Ok(WorktreeConflictResult {
                sub_run_id,
                status: RunStatus::Cancelled,
                applied: false,
                discarded: true,
                unified_diff: None,
                message: "Discarded subagent worktree.".to_owned(),
            })
        })
    }
}
