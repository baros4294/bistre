//! `InProcessEngine` skill-state, scoped approval, and stateless subagent compatibility RPCs.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, SkillStateEntry, SubagentControlRequest,
    SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice, ToolApprovalDecision,
};

use super::engine_impl::async_methods;
use crate::{BoxFuture, InProcessEngine, events::emit, off_worker::off_worker};

impl InProcessEngine {
    async_methods! {
        self.list_subagent_transcript(_sub_run_id: String, _cursor: Option<u32>, _mode: SubagentInspectMode, _step_range: Option<(u32, u32)>, _max_chars: Option<u32>) -> SubagentTranscriptSlice => Err(BistreError::new(DiagnosticKey::StorageNotFound));
        self.control_subagent(_request: SubagentControlRequest) -> SubagentControlResult => Err(BistreError::new(DiagnosticKey::StorageNotFound));
        self.respond_tool_approval_scoped(thread_id: String, run_id: String, call_id: String, decision: ToolApprovalDecision) -> bool => self.respond_tool_approval(thread_id, run_id, call_id, decision.into()).await;
        self.list_skills_state(thread_id: Option<String>) -> Vec<SkillStateEntry> => {
            let data_dir = self.data_dir.clone();
            off_worker(&self.storage, move |s| {
                Ok(crate::tools::skills::list_skills_state_entries(s, &data_dir, thread_id.as_deref()))
            }).await
        };
        self.set_skill_enabled(slug: String, enabled: bool, thread_id: Option<String>) -> SkillStateEntry => {
            let tx = self.events_tx.clone();
            off_worker(&self.storage, move |s| {
                let u = crate::tools::skills::set_skill_enabled_state(s, &slug, enabled, thread_id.as_deref())?;
                emit(&tx, EngineEvent::ContextStateInvalidated { thread_id, domain: "skills".to_owned() });
                Ok(u)
            }).await
        };
    }
}
