//! Phase 4 `InProcessEngine` subagent control, worktree conflict resolution, and skill-state RPCs.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus, SkillStateEntry,
    SubagentControlRequest, SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice,
    ToolApprovalDecision, WorktreeConflictResult,
};

use crate::agent::subagent::{control, worktree};
use crate::events::emit;
use crate::off_worker::off_worker;
use crate::{BoxFuture, InProcessEngine};

impl InProcessEngine {
    pub fn list_subagent_transcript(
        &self,
        sub_run_id: String,
        cursor: Option<u32>,
        mode: SubagentInspectMode,
        step_range: Option<(u32, u32)>,
        max_chars: Option<u32>,
    ) -> BoxFuture<'_, BistreResult<SubagentTranscriptSlice>> {
        Box::pin(off_worker(&self.storage, move |s| {
            control::list_subagent_transcript(s, &sub_run_id, cursor, mode, step_range, max_chars)
        }))
    }

    pub fn control_subagent(
        &self,
        request: SubagentControlRequest,
    ) -> BoxFuture<'_, BistreResult<SubagentControlResult>> {
        Box::pin(async move {
            control::control_subagent(
                &self.storage,
                &self.events_tx,
                &self.subagent_registry,
                &self.bg_tasks,
                control::ControlActor::User,
                &request,
            )
        })
    }

    pub fn manage_subagent_worktree(
        &self,
        action: String,
        sub_run_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        Box::pin(async move {
            match action.trim().to_ascii_lowercase().as_str() {
                "apply" => {
                    let id = sub_run_id.ok_or_else(|| {
                        BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_sub_run_id")
                    })?;
                    self.apply_subagent_worktree(id).await
                }
                "discard" => {
                    let id = sub_run_id.ok_or_else(|| {
                        BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_sub_run_id")
                    })?;
                    self.discard_subagent_worktree(id).await
                }
                "gc" => {
                    let pruned = self.gc_subagent_worktrees().await?;
                    Ok(WorktreeConflictResult {
                        sub_run_id: String::new(),
                        status: RunStatus::Completed,
                        applied: false,
                        discarded: true,
                        unified_diff: None,
                        message: pruned.to_string(),
                    })
                }
                _ => Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "unknown_worktree_action",
                )),
            }
        })
    }

    pub fn respond_tool_approval_scoped(
        &self,
        thread_id: String,
        run_id: String,
        call_id: String,
        decision: ToolApprovalDecision,
    ) -> BoxFuture<'_, BistreResult<bool>> {
        self.respond_tool_approval(thread_id, run_id, call_id, decision.into())
    }

    pub fn apply_subagent_worktree(
        &self,
        sub_run_id: String,
    ) -> BoxFuture<'_, BistreResult<WorktreeConflictResult>> {
        let data_dir = self.data_dir.clone();
        let events_tx = self.events_tx.clone();
        Box::pin(async move {
            let run = self
                .storage
                .get_agent_run(&sub_run_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let roots = crate::projects::workspace_roots_for(&self.storage, Some(&run.thread_id))?;
            let repo_root = roots.first().cloned().ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_workspace")
            })?;
            let wt_dir = data_dir
                .join(worktree::SUBAGENT_WORKTREES_DIR)
                .join(format!("wt-{sub_run_id}"));
            let state = worktree::SubagentWorktreeState {
                sub_run_id: sub_run_id.clone(),
                source_root: repo_root.display().to_string(),
                worktree_path: wt_dir.display().to_string(),
                base_commit_sha: None,
                used_git_worktree: true,
            };
            let outcome = worktree::apply_worktree_diff(&state).await?;
            let (status, applied, unified_diff, message) = match outcome {
                worktree::WorktreeApplyOutcome::Clean { unified_diff } => {
                    worktree::cleanup_subagent_worktree(&repo_root, &wt_dir).await?;
                    let updated = self.storage.update_agent_run(
                        sub_run_id.clone(),
                        bistre_storage::AgentRunUpdate {
                            status: Some(RunStatus::Completed),
                            ..bistre_storage::AgentRunUpdate::default()
                        },
                    )?;
                    emit(&events_tx, EngineEvent::RunStateChanged { run: updated });
                    (
                        RunStatus::Completed,
                        true,
                        Some(unified_diff),
                        "Applied subagent worktree diff.".to_owned(),
                    )
                }
                worktree::WorktreeApplyOutcome::NoChanges => {
                    worktree::cleanup_subagent_worktree(&repo_root, &wt_dir).await?;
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
                    let updated = self.storage.update_agent_run(
                        sub_run_id.clone(),
                        bistre_storage::AgentRunUpdate {
                            status: Some(RunStatus::ConflictPreserved),
                            ..bistre_storage::AgentRunUpdate::default()
                        },
                    )?;
                    emit(&events_tx, EngineEvent::RunStateChanged { run: updated });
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
        let data_dir = self.data_dir.clone();
        let events_tx = self.events_tx.clone();
        Box::pin(async move {
            let run = self
                .storage
                .get_agent_run(&sub_run_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let roots = crate::projects::workspace_roots_for(&self.storage, Some(&run.thread_id))?;
            let repo_root = roots.first().cloned().unwrap_or_else(|| data_dir.clone());
            let worktree_dir = data_dir
                .join(worktree::SUBAGENT_WORKTREES_DIR)
                .join(format!("wt-{sub_run_id}"));
            worktree::discard_subagent_worktree(&repo_root, &worktree_dir).await?;
            let updated = self.storage.update_agent_run(
                sub_run_id.clone(),
                bistre_storage::AgentRunUpdate {
                    status: Some(RunStatus::Cancelled),
                    stop_reason: Some(Some("worktree_discarded".to_owned())),
                    ..bistre_storage::AgentRunUpdate::default()
                },
            )?;
            emit(&events_tx, EngineEvent::RunStateChanged { run: updated });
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

    pub fn gc_subagent_worktrees(&self) -> BoxFuture<'_, BistreResult<u32>> {
        let data_dir = self.data_dir.clone();
        let storage = self.storage.clone();
        Box::pin(async move {
            worktree::gc_expired_subagent_worktrees(
                &storage,
                &data_dir,
                std::time::Duration::from_hours(24),
            )
            .await
        })
    }

    pub fn list_skills_state(
        &self,
        thread_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<SkillStateEntry>>> {
        let data_dir = self.data_dir.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            let roots = crate::projects::workspace_roots_for(s, thread_id.as_deref())?;
            crate::context::skills::list_skills_state(s, &data_dir, &roots, thread_id.as_deref())
        }))
    }

    pub fn set_skill_enabled(
        &self,
        slug: String,
        enabled: bool,
        thread_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<SkillStateEntry>> {
        let data_dir = self.data_dir.clone();
        let events_tx = self.events_tx.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            let roots = crate::projects::workspace_roots_for(s, thread_id.as_deref())?;
            let updated = crate::context::skills::set_skill_enabled(
                s,
                &data_dir,
                &roots,
                &slug,
                enabled,
                thread_id.as_deref(),
            )?;
            emit(
                &events_tx,
                EngineEvent::ContextStateInvalidated {
                    thread_id,
                    domain: "skills".to_owned(),
                },
            );
            Ok(updated)
        }))
    }
}
