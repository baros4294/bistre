//! Minimal, purely descriptive built-in agent harness prompt (Spec 04).
//!
//! Describes only runtime environment and mechanics (no prescribed workflows, tool-priority
//! cages, or mandatory checklist rituals) so frontier models choose strategy, execution
//! granularity, and context pruning freely.

use std::path::PathBuf;

use bistre_protocol::ThreadMode;
use bistre_storage::StorageHandle;

use crate::process_util::ShellKind;

/// `kv_meta` key storing the active harness profile (`standard` or `minimal_shell`).
pub(crate) const HARNESS_PROFILE_KV_KEY: &str = "agent.harness_profile";

/// Controls how many workspace tools the harness exposes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum HarnessProfile {
    /// Compact 6-tool workspace core (`read`, `edit`, `write`, `grep`, `glob`, `shell`) +
    /// strictly conditional turn tools. Safe across desktop, Android, and all model tiers.
    #[default]
    Standard,
    /// Desktop frontier profile: exposes only `shell` (plus conditional turn tools) with a
    /// minimal descriptive runtime prompt.
    MinimalShell,
}

impl HarnessProfile {
    #[must_use]
    pub(crate) fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "minimal_shell" | "minimal" | "freehand" | "shell_only" => Self::MinimalShell,
            _ => Self::Standard,
        }
    }

    /// Loads the configured profile from `kv_meta`, defaulting to [`Self::Standard`].
    #[must_use]
    pub(crate) fn load(storage: &StorageHandle) -> Self {
        match storage.get_kv_meta(HARNESS_PROFILE_KV_KEY) {
            Ok(Some(raw)) => Self::parse(&raw),
            Ok(None) => Self::Standard,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "harness profile unreadable; using standard profile"
                );
                Self::Standard
            }
        }
    }
}

/// Builds the concise, purely descriptive built-in harness runtime description injected when
/// workspace tools are active.
#[must_use]
pub(crate) fn build_harness_prompt(
    mode: ThreadMode,
    workspace_roots: &[PathBuf],
    shell: ShellKind,
    profile: HarnessProfile,
) -> String {
    let mut out = String::with_capacity(512);
    out.push_str("[Runtime]\n- OS: ");
    out.push_str(std::env::consts::OS);
    out.push_str(" | Shell: ");
    out.push_str(shell.display_name());
    out.push_str(" | Mode: ");
    out.push_str(mode.as_str());
    out.push('\n');
    if !workspace_roots.is_empty() {
        let joined = workspace_roots
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        out.push_str("- Workspace: ");
        out.push_str(&joined);
        out.push('\n');
    }
    if profile == HarnessProfile::MinimalShell && !cfg!(target_os = "android") {
        out.push_str(
            "- Execution: `shell` runs in the workspace; set `timeout_secs` (1-3600) per command or `background: true` for async wakeup without polling.\n",
        );
    } else {
        out.push_str(
            "- Execution: file edits save rewind checkpoints and reject stale reads; long `shell` commands wake automatically on exit without polling.\n",
        );
    }
    out.push_str(
        "- Telemetry: tool batches end with `[meter: turn | ctx | tokens | cost | elapsed]`; large outputs spill to `blob:<name>` readable via `read`.\n",
    );
    if mode == ThreadMode::Plan {
        out.push_str("- Plan mode: read-only inspection; write tools are disabled.\n");
    }
    out.trim_end().to_owned()
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use bistre_protocol::{ThreadMode, TrustPreset};
    use bistre_storage::StorageHandle;

    use super::{HarnessProfile, build_harness_prompt};
    use crate::agent_context::append_agent_prompt_context;
    use crate::process_util::ShellKind;

    #[test]
    fn harness_prompt_is_purely_descriptive_and_under_token_budget() {
        let roots = vec![PathBuf::from("C:/work/repo")];
        let prompt = build_harness_prompt(
            ThreadMode::Code,
            &roots,
            ShellKind::Pwsh,
            HarnessProfile::Standard,
        );
        assert!(prompt.contains(std::env::consts::OS), "{prompt}");
        assert!(prompt.contains("Shell: pwsh"), "{prompt}");
        assert!(prompt.contains("Mode: code"), "{prompt}");
        assert!(prompt.contains("C:/work/repo"), "{prompt}");
        assert!(!prompt.contains("todo_write"), "{prompt}");
        assert!(!prompt.contains("instead of `shell`"), "{prompt}");
        assert!(!prompt.contains("Plan mode:"), "{prompt}");
        let tokens = crate::tokenizer::count_tokens(&prompt);
        assert!(tokens <= 160, "harness prompt too large: {tokens} tokens");

        let plan = build_harness_prompt(
            ThreadMode::Plan,
            &roots,
            ShellKind::Sh,
            HarnessProfile::Standard,
        );
        assert!(plan.contains("Shell: sh"), "{plan}");
        assert!(plan.contains("Plan mode:"), "{plan}");
    }

    #[test]
    fn append_agent_prompt_context_injects_runtime_only_when_tools_active()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("harness.sqlite"))?;
        let thread = storage.create_thread(None, "code", ThreadMode::Code, None, None)?;

        let mut settings = storage.load_settings()?;
        settings.trust_preset = TrustPreset::Strict;
        storage.save_settings(settings)?;

        let mut no_ws_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut no_ws_prompt);
        assert_eq!(no_ws_prompt, "User prompt.");

        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            dir.path().display().to_string(),
        )?;

        let mut code_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut code_prompt);
        assert!(code_prompt.contains("[Runtime]"), "{code_prompt}");

        let mut write_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Write, &mut write_prompt);
        assert_eq!(write_prompt, "User prompt.");

        let mut off_settings = storage.load_settings()?;
        off_settings.trust_preset = TrustPreset::Off;
        storage.save_settings(off_settings)?;
        let mut off_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut off_prompt);
        assert!(!off_prompt.contains("[Runtime]"), "{off_prompt}");
        Ok(())
    }
}
