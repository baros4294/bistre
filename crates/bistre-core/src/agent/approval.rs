//! `ToolApprovalBroker`: the single dispatch gate for workspace tool execution (Spec 04 / 06).
//!
//! - A `ToolExecutionPermit` is bound to the exact `(scope, tool, arguments, policy revision)`,
//!   is neither `Clone` nor serializable, and is claimed at most once (`AtomicBool` CAS).
//! - `invalidate()` bumps the policy revision synchronously: every outstanding permit becomes
//!   unclaimable the moment permissions or the workspace change.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde_json::Value;

/// Per-tool user permission policy stored in `kv_meta["agent.tool_permissions"]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolPermission {
    Allow,
    Ask,
    Off,
}

impl ToolPermission {
    pub(crate) fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "allow" | "auto" | "on" => Self::Allow,
            "off" | "deny" | "disabled" => Self::Off,
            _ => Self::Ask,
        }
    }
}

/// One-use permission for one exact tool call.
#[derive(Debug)]
pub(crate) struct ToolExecutionPermit {
    scope: String,
    tool: String,
    args_digest: String,
    revision: u64,
    claimed: AtomicBool,
}

/// Canonical digest of tool arguments (sorted-key JSON, `blake3`).
pub(crate) fn args_digest(args: &Value) -> String {
    blake3::hash(args.to_string().as_bytes())
        .to_hex()
        .as_str()
        .to_owned()
}

/// Issues and verifies permits; owns the policy revision counter.
#[derive(Debug, Default)]
pub(crate) struct ToolApprovalBroker {
    revision: AtomicU64,
}

impl ToolApprovalBroker {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Issues a permit for an approved (or auto-approved Tier 0) call.
    pub(crate) fn issue(&self, scope: &str, tool: &str, args: &Value) -> ToolExecutionPermit {
        ToolExecutionPermit {
            scope: scope.to_owned(),
            tool: tool.to_owned(),
            args_digest: args_digest(args),
            revision: self.revision.load(Ordering::Acquire),
            claimed: AtomicBool::new(false),
        }
    }

    /// Claims `permit` for exactly this call. Fails if the call differs in any way, the policy
    /// changed since issue, or the permit was already used.
    pub(crate) fn claim(
        &self,
        permit: &ToolExecutionPermit,
        scope: &str,
        tool: &str,
        args: &Value,
    ) -> BistreResult<()> {
        let mismatch = permit.scope != scope
            || permit.tool != tool
            || permit.args_digest != args_digest(args)
            || permit.revision != self.revision.load(Ordering::Acquire);
        if mismatch
            || permit
                .claimed
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolApprovalRequired,
                "permit_invalid",
            ));
        }
        Ok(())
    }

    /// Synchronously revokes every outstanding permit (permission, mode, or workspace change).
    pub(crate) fn invalidate(&self) {
        self.revision.fetch_add(1, Ordering::AcqRel);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn permits_are_exact_one_use_and_revoked_synchronously() {
        let broker = ToolApprovalBroker::new();
        let args = json!({"command": "cargo test"});
        let permit = broker.issue("thread-1", "shell", &args);
        assert!(
            broker
                .claim(
                    &permit,
                    "thread-1",
                    "shell",
                    &json!({"command": "rm -rf /"})
                )
                .is_err()
        );
        assert!(broker.claim(&permit, "thread-2", "shell", &args).is_err());
        assert!(broker.claim(&permit, "thread-1", "shell", &args).is_ok());
        assert!(
            broker.claim(&permit, "thread-1", "shell", &args).is_err(),
            "second claim must fail"
        );

        let revokable = broker.issue("thread-1", "shell", &args);
        broker.invalidate();
        assert!(
            broker
                .claim(&revokable, "thread-1", "shell", &args)
                .is_err(),
            "invalidate must revoke outstanding permits immediately"
        );
    }
}
